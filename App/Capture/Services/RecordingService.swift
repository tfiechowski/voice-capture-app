import AVFoundation
import Observation
import UIKit
import CaptureKit

enum RecordingQuality: String, CaseIterable, Identifiable {
    case standard, high
    var id: String { rawValue }
    var title: String { self == .standard ? "Standard (speech, smaller files)" : "High (clearer, larger files)" }
    /// AAC-LC mono. 16 kHz / 32 kbps is transparent for speech (~14 MB/hour); high is 44.1 kHz / 64 kbps (~29 MB/hour).
    var settings: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC,
         AVSampleRateKey: self == .standard ? 16_000 : 44_100,
         AVNumberOfChannelsKey: 1,
         AVEncoderBitRateKey: self == .standard ? 32_000 : 64_000,
         AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
    }
}

/// The only owner of the microphone and of the recording session. Views observe it and send commands.
/// At most one recording can exist: `start()` is a no-op unless the service is idle.
@MainActor
@Observable
final class RecordingService: NSObject, AVAudioRecorderDelegate {
    enum State: Equatable {
        case idle
        case requestingPermission
        case recording
        case paused
        case finishing
        case permissionDenied
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var elapsed: TimeInterval = 0
    private(set) var levels: [Float] = Array(repeating: 0, count: 48)
    /// Human-readable reason shown when the system paused the recording (call, route change).
    private(set) var notice: String?
    private(set) var activeCaptureID: UUID?

    var isActive: Bool {
        switch state {
        case .requestingPermission, .recording, .paused, .finishing: true
        case .idle, .permissionDenied, .failed: false
        }
    }

    private let service: CaptureService
    private var recorder: AVAudioRecorder?
    private var meterTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var startInFlight = false

    init(service: CaptureService) {
        self.service = service
        super.init()
    }

    // MARK: Commands

    /// Idempotent. Starts a recording unless one is already active or starting.
    func start() async {
        guard !isActive, !startInFlight else { return }
        startInFlight = true
        defer { startInFlight = false }
        notice = nil; elapsed = 0; levels = Array(repeating: 0, count: levels.count)

        state = .requestingPermission
        guard await Self.requestPermission() else { state = .permissionDenied; return }

        var captureID: UUID?
        do {
            let (id, url) = try await service.beginRecording()   // disk-space check + durable row BEFORE audio
            captureID = id
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
            try session.setActive(true)

            let quality = RecordingQuality(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.recordingQuality) ?? "") ?? .standard
            let recorder = try AVAudioRecorder(url: url, settings: quality.settings)
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            guard recorder.prepareToRecord(), recorder.record() else { throw RecordingError.couldNotStart }

            self.recorder = recorder
            activeCaptureID = id
            state = .recording
            installObservers()
            startMetering()
            Haptics.impact(.medium)
        } catch {
            if let captureID { await service.discardRecording(id: captureID) }   // nothing was captured
            teardownSession()
            state = .failed((error as? LocalizedError)?.errorDescription ?? "Recording could not start.")
            Haptics.notify(.error)
        }
    }

    func pause() {
        guard state == .recording, let recorder else { return }
        recorder.pause()
        state = .paused
        Haptics.impact(.light)
    }

    func resume() {
        guard state == .paused, let recorder else { return }
        do { try AVAudioSession.sharedInstance().setActive(true) } catch {}
        if recorder.record() { state = .recording; notice = nil; Haptics.impact(.light) }
        else { notice = "Could not resume. Stop to save what was recorded." }
    }

    /// Stops, finalizes the file, persists, queues delivery. Returns the saved capture.
    @discardableResult
    func stopAndSave() async -> CaptureSnapshot? {
        guard let recorder, let id = activeCaptureID, state == .recording || state == .paused else { return nil }
        state = .finishing
        let duration = recorder.currentTime
        recorder.stop()                          // finalizes the M4A (writes the moov atom)
        stopMetering(); removeObservers()
        self.recorder = nil
        defer { activeCaptureID = nil; teardownSession() }
        do {
            let saved = try await service.finishRecording(id: id, fallbackDuration: duration)
            state = .idle
            Haptics.notify(.success)
            return saved
        } catch {
            // The file stays on disk and the row stays in `.recording`; startup reconciliation recovers it.
            state = .failed("Saved audio is kept, but could not be finalized. It will be recovered on next launch.")
            return nil
        }
    }

    /// Explicit discard (the UI asks for confirmation first).
    func discard() async {
        guard let recorder, let id = activeCaptureID else { state = .idle; return }
        recorder.stop(); stopMetering(); removeObservers()
        self.recorder = nil
        await service.discardRecording(id: id)
        activeCaptureID = nil; state = .idle
        teardownSession()
    }

    func acknowledgeError() { if !isActive { state = .idle } }

    // MARK: Permission

    static func requestPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        case .undetermined: return await AVAudioApplication.requestRecordPermission()
        @unknown default: return false
        }
    }

    // MARK: Interruptions and route changes

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init)
            Task { @MainActor in self?.handleInterruption(type, options) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            Task { @MainActor in self?.handleRouteChange(reason) }
        })
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType?, _ options: AVAudioSession.InterruptionOptions?) {
        guard isActive, state != .finishing else { return }
        switch type {
        case .began:
            // The system has already stopped the hardware; the file so far is intact. Keep the recording open.
            recorder?.pause()
            state = .paused
            notice = "Recording was interrupted (for example by a call)."
            Haptics.notify(.warning)
        case .ended:
            if options?.contains(.shouldResume) == true { resume() }
            else { notice = "Interrupted. Tap Resume to continue, or Stop to save." }
        default: break
        }
    }

    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason?) {
        guard state == .recording, reason == .oldDeviceUnavailable else { return }
        // E.g. a Bluetooth microphone disconnected. Pause rather than silently recording the wrong source.
        recorder?.pause()
        state = .paused
        notice = "The microphone was disconnected. Tap Resume to continue on the built-in microphone."
        Haptics.notify(.warning)
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            // Only unexpected stops matter: our own stop() has already cleared `self.recorder`.
            guard !flag, self.recorder === recorder, self.isActive else { return }
            await self.stopAndSave()
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            guard self.recorder === recorder, self.isActive else { return }
            await self.stopAndSave()   // keep whatever was encoded so far
        }
    }

    // MARK: Metering

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let recorder = self.recorder else { return }
                recorder.updateMeters()
                self.elapsed = recorder.currentTime
                if self.state == .recording {
                    let power = recorder.averagePower(forChannel: 0)          // dBFS, -160…0
                    let level = Float(max(0, min(1, pow(10, power / 20) * 1.8)))
                    self.levels.removeFirst(); self.levels.append(level)
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }

    private func stopMetering() { meterTask?.cancel(); meterTask = nil }

    private func teardownSession() {
        stopMetering()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    enum RecordingError: LocalizedError {
        case couldNotStart
        var errorDescription: String? { "The microphone could not be started. Another app may be using it." }
    }
}
