import Foundation

public struct ReconcileReport: Sendable, Equatable {
    public var recoveredRecordings = 0
    public var damagedRecordings = 0
    public var discardedEmptyRecordings = 0
    public var importedOrphanFiles = 0
    public var capturesMarkedMissingFile = 0
    public var deliveriesEnqueuedForUnqueuedCaptures = 0
    public var preparingReset = 0
    public var lostUploadsRequeued = 0
    public var liveUploadsReattached = 0
    public var orphanTasksCancelled = 0
    public var staleOutboxesRemoved = 0
    public init() {}
}

public enum RetryResult: Sendable, Equatable { case queued, destinationMissing, notRetryable }

/// Owns the delivery lifecycle: turns persisted delivery records into uploads, interprets results,
/// schedules retries, and reconciles persisted state with the system's actual upload tasks.
///
/// Views never call the transport. They call `CaptureService` / this coordinator and observe snapshots.
public actor DeliveryCoordinator {
    private let store: CaptureStore
    private let files: FileStore
    private let credentials: CredentialStoring
    private let transport: UploadTransport
    private let folderAccess: FolderAccessing
    private let retry: RetryPolicy
    private let clock: @Sendable () -> Date

    /// Deliveries currently between "claimed" and "handed to the transport". In-memory dedup;
    /// the authoritative dedup is the validated `pending -> preparing` transition in the store.
    private var inFlight = Set<UUID>()
    private var eventTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var nextAttemptObserver: (@Sendable (Date?) -> Void)?
    private var automaticProcessingEnabled = true

    public init(store: CaptureStore, files: FileStore, credentials: CredentialStoring, transport: UploadTransport,
                folderAccess: FolderAccessing = SecurityScopedFolderAccess(), retry: RetryPolicy = RetryPolicy(),
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store; self.files = files; self.credentials = credentials; self.transport = transport
        self.folderAccess = folderAccess; self.retry = retry; self.clock = clock
    }

    /// The app uses this to submit an opportunistic `BGAppRefreshTask` for the next retry time.
    public func setNextAttemptObserver(_ observer: @escaping @Sendable (Date?) -> Void) { nextAttemptObserver = observer }

    /// The "Automatic delivery" setting. When off, only user-initiated actions (Sync, Retry, Deliver) send anything;
    /// captures are still stored and queued.
    public func setAutomaticProcessing(_ enabled: Bool) {
        automaticProcessingEnabled = enabled
        if enabled { kick() }
    }

    // MARK: Lifecycle

    /// Call once at launch. Starts consuming transport events *before* reconciling, so completions that
    /// happened while the app was not running are applied first.
    public func start(activeRecordingIDs: Set<UUID> = []) async {
        startEventLoopIfNeeded()
        _ = await reconcile(activeRecordingIDs: activeRecordingIDs)
        await processDue()
    }

    /// Idempotent. Also invoked by `processDue()`, so completions can never go unobserved.
    private func startEventLoopIfNeeded() {
        guard eventTask == nil else { return }
        let events = transport.events
        eventTask = Task { [weak self] in
            for await event in events { await self?.handle(event) }
        }
    }

    /// Fire-and-forget entry point for callers that are not async (foreground transitions, intents).
    public nonisolated func kick() { Task { await self.processDue() } }

    // MARK: Processing

    /// Starts every delivery that is due. Safe to call at any time and from anywhere: it is idempotent.
    /// Returns the number of deliveries handed to a transport.
    @discardableResult
    public func processDue(userInitiated: Bool = false) async -> Int {
        startEventLoopIfNeeded()
        guard automaticProcessingEnabled || userInitiated else { return 0 }
        let due = (try? await store.eligibleDeliveries(now: clock())) ?? []
        var started = 0
        for delivery in due where await begin(delivery) { started += 1 }
        await refreshWake()
        return started
    }

    private func begin(_ candidate: DeliverySnapshot) async -> Bool {
        guard inFlight.insert(candidate.id).inserted else { return false }
        defer { inFlight.remove(candidate.id) }
        do {
            // The validated transition is the real lock: only one caller can move pending/retryScheduled -> preparing.
            guard let d = try await store.transition(candidate.id, to: .preparing, expectedFrom: [.pending, .retryScheduled]) else { return false }
            guard let capture = try await store.capture(d.captureID) else {
                await finish(d.id, .permanent(.localFile, message: "The capture no longer exists"), httpStatus: nil, taskIdentifier: nil)
                return false
            }
            guard capture.state.isDeliverable else {
                let message = capture.state == .fileMissing ? "The local audio file is missing" : "The capture is not ready for delivery"
                await finish(d.id, .permanent(.localFile, message: message), httpStatus: nil, taskIdentifier: nil)
                return false
            }
            switch d.config.kind {
            case .webhook: return await beginWebhook(d, capture)
            case .folder: return await beginFolder(d, capture)
            }
        } catch {
            Log.delivery.error("Could not begin delivery \(candidate.id.uuidString, privacy: .public): store error")
            _ = try? await store.transition(candidate.id, to: .pending, expectedFrom: [.preparing])
            return false
        }
    }

    private func beginWebhook(_ d: DeliverySnapshot, _ capture: CaptureSnapshot) async -> Bool {
        let secrets = (try? credentials.secrets(for: d.destinationID)) ?? DestinationSecrets()
        let files = self.files
        let prepared: PreparedUpload
        do {
            prepared = try await Task.detached { try WebhookPayloadBuilder.build(delivery: d, capture: capture, secrets: secrets, files: files) }.value
        } catch let error as PayloadError {
            switch error {
            case .missingAudio:
                try? await store.setCaptureState(capture.id, .fileMissing)
                await finish(d.id, .permanent(.localFile, message: error.localizedDescription), httpStatus: nil, taskIdentifier: nil)
            case .missingCredentials:
                await finish(d.id, .permanent(.authentication, message: error.localizedDescription), httpStatus: nil, taskIdentifier: nil)
            case .invalidConfiguration:
                await finish(d.id, .permanent(.invalidConfiguration, message: error.localizedDescription), httpStatus: nil, taskIdentifier: nil)
            case .missingText:
                await finish(d.id, .permanent(.localFile, message: error.localizedDescription), httpStatus: nil, taskIdentifier: nil)
            }
            return false
        } catch {
            await finish(d.id, .retry(.localFile, message: "Could not prepare the upload payload", retryAfter: nil), httpStatus: nil, taskIdentifier: nil)
            return false
        }

        var patch = DeliveryPatch()
        patch.incrementAttempt = true; patch.lastAttemptAt = clock()
        guard (try? await store.transition(d.id, to: .uploading, expectedFrom: [.preparing], patch: patch)) != nil else {
            // Cancelled or otherwise changed while the payload was being built.
            if prepared.ownsBodyFile { files.removeOutbox(for: d.id) }
            return false
        }
        do {
            let taskID = try await transport.startUpload(deliveryID: d.id, request: prepared.request, bodyFile: prepared.bodyFile)
            var p = DeliveryPatch(); p.taskIdentifier = taskID
            _ = try? await store.patchDelivery(d.id, requiredStatus: .uploading, patch: p)
            return true
        } catch {
            await finish(d.id, .retry(.network, message: "Could not start the upload", retryAfter: nil), httpStatus: nil, taskIdentifier: nil)
            return false
        }
    }

    private func beginFolder(_ d: DeliverySnapshot, _ capture: CaptureSnapshot) async -> Bool {
        var patch = DeliveryPatch()
        patch.incrementAttempt = true; patch.lastAttemptAt = clock()
        guard (try? await store.transition(d.id, to: .uploading, expectedFrom: [.preparing], patch: patch)) != nil else { return false }
        let files = self.files, access = folderAccess
        let outcome: DeliveryOutcome = await Task.detached {
            do {
                try FolderDelivery.deliver(capture: capture, config: d.config, files: files, access: access)
                return .delivered
            } catch let e as FolderError {
                switch e {
                case .unavailable: return .permanent(.folderUnavailable, message: e.localizedDescription)
                case .writeFailed: return .retry(.localFile, message: e.localizedDescription, retryAfter: nil)
                }
            } catch let e as PayloadError {
                return .permanent(.localFile, message: e.localizedDescription)
            } catch {
                return .retry(.localFile, message: "Could not write to the destination folder", retryAfter: nil)
            }
        }.value
        await finish(d.id, outcome, httpStatus: nil, taskIdentifier: nil)
        if case .delivered = outcome { return true }
        return false
    }

    // MARK: Results

    private func handle(_ event: UploadEvent) async {
        guard let id = event.deliveryID else {
            await transport.cancelUpload(taskIdentifier: event.taskIdentifier)   // orphan task
            return
        }
        let outcome = OutcomeClassifier.classify(event.result, now: clock())
        await finish(id, outcome, httpStatus: event.result.statusCode, taskIdentifier: event.taskIdentifier)
    }

    /// Applies an outcome to a delivery. Tolerates duplicates, stale events and deleted deliveries.
    func finish(_ id: UUID, _ outcome: DeliveryOutcome, httpStatus: Int?, taskIdentifier: Int?) async {
        guard let d = (try? await store.delivery(id)) ?? nil else { return }
        guard !d.status.isTerminal else { return }
        let live: Set<DeliveryStatus> = [.preparing, .uploading, .retryScheduled]
        guard live.contains(d.status) else { return }
        // A report from a task we have since replaced must not demote a newer attempt (success is still honoured).
        if case .delivered = outcome {} else if d.status == .uploading, let current = d.taskIdentifier,
                                               let reported = taskIdentifier, current != reported { return }

        var patch = DeliveryPatch()
        patch.httpStatus = httpStatus
        switch outcome {
        case .delivered:
            patch.deliveredAt = clock(); patch.clearError = true
            if (try? await store.transition(id, to: .delivered, expectedFrom: live, patch: patch)) != nil {
                files.removeOutbox(for: id)
                if d.status != .uploading { await transport.cancelUpload(deliveryID: id) }  // superseded duplicate task
                Log.delivery.info("Delivery \(id.uuidString, privacy: .public) delivered")
            }
        case let .retry(_, message, retryAfter):
            patch.incrementAttempt = d.status == .preparing   // attempts that failed before upload still count
            let attempts = d.attemptCount + (patch.incrementAttempt ? 1 : 0)
            if retry.hasAttemptsRemaining(afterAttempt: attempts) {
                patch.nextAttemptAt = clock().addingTimeInterval(retry.delay(afterAttempt: attempts, retryAfter: retryAfter))
                patch.error = message
                _ = try? await store.transition(id, to: .retryScheduled, expectedFrom: live, patch: patch)
            } else {
                patch.error = "Gave up after \(attempts) attempts. \(message)"
                _ = try? await store.transition(id, to: .failed, expectedFrom: live, patch: patch)
            }
            files.removeOutbox(for: id)
            Log.delivery.info("Delivery \(id.uuidString, privacy: .public) will retry or failed (attempt \(attempts, privacy: .public))")
        case let .permanent(_, message):
            patch.error = message
            _ = try? await store.transition(id, to: .failed, expectedFrom: live, patch: patch)
            files.removeOutbox(for: id)
            Log.delivery.info("Delivery \(id.uuidString, privacy: .public) failed permanently")
        }
        await refreshWake()
    }

    // MARK: Scheduling

    private func refreshWake() async {
        let next = (try? await store.nextScheduledAttempt()) ?? nil
        wakeTask?.cancel(); wakeTask = nil
        nextAttemptObserver?(next)
        guard let next else { return }
        let delay = max(next.timeIntervalSince(clock()), 0.5)
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.processDue()
        }
    }

    // MARK: Commands

    /// Manual retry of a failed delivery. Re-snapshots the *current* destination configuration, so the
    /// user can fix a URL or token and retry. The idempotency key (the delivery ID) is unchanged.
    @discardableResult
    public func retryDelivery(_ id: UUID) async -> RetryResult {
        guard let d = (try? await store.delivery(id)) ?? nil, d.status == .failed else { return .notRetryable }
        guard let destination = (try? await store.destination(d.destinationID)) ?? nil else { return .destinationMissing }
        var patch = DeliveryPatch()
        patch.incrementManualRetry = true; patch.clearError = true
        patch.config = destination.config; patch.destinationRevision = destination.revision
        guard (try? await store.transition(id, to: .pending, expectedFrom: [.failed], patch: patch)) != nil else { return .notRetryable }
        await processDue(userInitiated: true)
        return .queued
    }

    public func retryAllFailed() async -> Int {
        let failed = (try? await store.allDeliveries(in: [.failed])) ?? []
        var queued = 0
        for d in failed where await retryDelivery(d.id) == .queued { queued += 1 }
        return queued
    }

    /// Cancels unfinished deliveries of a capture (used before deleting it). Stops transfers and removes payloads.
    public func cancelDeliveries(forCapture captureID: UUID) async {
        let deliveries = (try? await store.deliveries(forCapture: captureID)) ?? []
        for d in deliveries where !d.status.isTerminal {
            var patch = DeliveryPatch(); patch.error = "The capture was deleted"
            _ = try? await store.transition(d.id, to: .cancelled, patch: patch)
            await transport.cancelUpload(deliveryID: d.id)
            files.removeOutbox(for: d.id)
        }
    }

    public func stopTransfers(_ deliveryIDs: [UUID]) async {
        for id in deliveryIDs {
            await transport.cancelUpload(deliveryID: id)
            files.removeOutbox(for: id)
        }
    }

    // MARK: Reconciliation

    /// Brings persisted state, files and system upload tasks back into agreement. Never deletes user content:
    /// audio files and captures are only ever re-labelled or imported; only regenerable outbox payloads are removed.
    @discardableResult
    public func reconcile(activeRecordingIDs: Set<UUID> = []) async -> ReconcileReport {
        var report = ReconcileReport()
        do {
            // A. Interrupted recordings.
            for c in try await store.captures(in: .recording) where !activeRecordingIDs.contains(c.id) {
                guard let path = c.audioRelativePath, files.fileSize(path) > 0 else {
                    // Nothing was ever written: there is no content to recover.
                    if let path = c.audioRelativePath { files.deleteAudio(path) }
                    try await store.deleteCapture(c.id)
                    report.discardedEmptyRecordings += 1
                    continue
                }
                let size = files.fileSize(path)
                if let duration = await AudioProbe.duration(of: files.url(forRelativePath: path)) {
                    _ = try await store.finalizeRecording(id: c.id, duration: duration, byteCount: size, state: .recovered)
                    report.recoveredRecordings += 1
                } else {
                    _ = try await store.finalizeRecording(id: c.id, duration: 0, byteCount: size, state: .damaged)
                    report.damagedRecordings += 1
                }
            }

            // B. Audio files without a capture row: import them.
            let known = Set(try await store.allCaptures().map(\.id))
            for id in files.audioFileCaptureIDs() where !known.contains(id) {
                let path = files.relativeAudioPath(for: id)
                let url = files.url(forRelativePath: path)
                let size = files.fileSize(path)
                guard size > 0 else { continue }
                let created = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date) ?? clock()
                let duration = await AudioProbe.duration(of: url)
                let state: CaptureState = duration == nil ? .damaged : .recovered
                _ = try await store.insertRecoveredVoice(id: id, relativePath: path, createdAt: created, duration: duration ?? 0, byteCount: size, state: state)
                if state.isDeliverable { try await store.enqueueDeliveries(for: id, manual: false) }
                report.importedOrphanFiles += 1
            }

            // C. Voice captures whose file vanished; D. captures that were saved but never queued.
            for c in try await store.allCaptures() where c.state.isDeliverable {
                if c.kind == .voice, !(c.audioRelativePath.map { files.fileExists($0) } ?? false) {
                    try await store.setCaptureState(c.id, .fileMissing)
                    report.capturesMarkedMissingFile += 1
                    for d in try await store.deliveries(forCapture: c.id) where !d.status.isTerminal && d.status != .failed {
                        var p = DeliveryPatch(); p.error = "The local audio file is missing"
                        _ = try await store.transition(d.id, to: .failed, patch: p)
                    }
                } else if c.deliveriesEnqueuedAt == nil {
                    report.deliveriesEnqueuedForUnqueuedCaptures += try await store.enqueueDeliveries(for: c.id, manual: false).count
                }
            }

            // E/F/G. Delivery records versus real transfers.
            let live = await transport.activeUploads()
            let liveByDelivery = Dictionary(live.compactMap { u in u.deliveryID.map { ($0, u) } }, uniquingKeysWith: { a, _ in a })
            for d in try await store.allDeliveries(in: [.preparing, .uploading]) {
                if d.status == .preparing {
                    if (try await store.transition(d.id, to: .pending, expectedFrom: [.preparing])) != nil { report.preparingReset += 1 }
                } else if let task = liveByDelivery[d.id] {
                    var p = DeliveryPatch(); p.taskIdentifier = task.taskIdentifier
                    _ = try await store.patchDelivery(d.id, requiredStatus: .uploading, patch: p)
                    report.liveUploadsReattached += 1
                } else {
                    // The task is gone (force quit, reset, lost). A short delay lets any buffered completion event win first.
                    var p = DeliveryPatch()
                    p.nextAttemptAt = clock().addingTimeInterval(20); p.error = "The upload was interrupted. Retrying."
                    if (try await store.transition(d.id, to: .retryScheduled, expectedFrom: [.uploading], patch: p)) != nil { report.lostUploadsRequeued += 1 }
                }
            }
            let uploadingIDs = Set(try await store.allDeliveries(in: [.uploading]).map(\.id))
            for task in live where task.deliveryID == nil || !uploadingIDs.contains(task.deliveryID!) {
                // A task with no matching in-flight delivery would deliver a duplicate or a deleted capture.
                if let id = task.deliveryID, (try await store.delivery(id))?.status == .retryScheduled { continue }
                await transport.cancelUpload(taskIdentifier: task.taskIdentifier)
                report.orphanTasksCancelled += 1
            }

            // H. Payloads in the outbox are regenerable; remove those no active delivery needs.
            for id in files.outboxDeliveryIDs() where !uploadingIDs.contains(id) {
                files.removeOutbox(for: id)
                report.staleOutboxesRemoved += 1
            }
        } catch {
            Log.recovery.error("Reconciliation aborted by a store error")
        }
        Log.recovery.info("Reconciled: recovered \(report.recoveredRecordings, privacy: .public), damaged \(report.damagedRecordings, privacy: .public), orphans \(report.importedOrphanFiles, privacy: .public)")
        return report
    }
}
