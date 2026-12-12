import SwiftUI
import CaptureKit

struct RecordingView: View {
    @Environment(RecordingService.self) private var recorder
    @Environment(AppCoordinator.self) private var router
    @State private var confirmDiscard = false
    @ScaledMetric(relativeTo: .largeTitle) private var timerSize: CGFloat = 68

    var body: some View {
        VStack(spacing: 0) {
            Text("● On device".uppercased())
                .font(Theme.mono(.caption2, .medium)).tracking(0.8).foregroundStyle(Theme.muted)
                .padding(.top, 20)
                .accessibilityLabel("Recording is stored on this device")
            Spacer()
            VStack(spacing: 36) {
                statusLabel
                if showsTimer {
                    Text(timeString(recorder.elapsed))
                        .font(.system(size: timerSize, weight: .regular, design: .monospaced)).tracking(-2)
                        .foregroundStyle(Theme.ink).monospacedDigit()
                        .accessibilityLabel("Elapsed time").accessibilityValue(spoken(recorder.elapsed))
                    BarsView(values: recorder.levels.map { CGFloat($0) }, color: isLive ? Theme.accent : Theme.muted)
                        .frame(height: 72).padding(.horizontal, 24).accessibilityHidden(true)
                    Text(recorder.notice ?? "Keeps recording with the screen locked")
                        .font(Theme.text(.footnote)).foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                }
            }
            Spacer()
            controls.padding(.horizontal, 40).padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(recorder.isActive)
        .confirmationDialog("Discard this recording?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Recording", role: .destructive) { Task { await recorder.discard(); router.dismiss() } }
            Button("Keep Recording", role: .cancel) {}
        } message: { Text("The audio recorded so far will be deleted.") }
    }

    private var isLive: Bool { recorder.state == .recording }
    private var showsTimer: Bool {
        switch recorder.state { case .permissionDenied, .failed: false; default: true }
    }

    @ViewBuilder private var statusLabel: some View {
        switch recorder.state {
        case .recording: dotLabel("Recording", color: Theme.accent)
        case .paused: dotLabel("Paused", color: Theme.muted)
        case .requestingPermission, .idle: dotLabel("Starting…", color: Theme.muted)
        case .finishing: dotLabel("Saving…", color: Theme.muted)
        case .permissionDenied:
            message(title: "Microphone access is off", body: "Allow microphone access in Settings to record voice notes.", symbol: "mic.slash") {
                Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                    .buttonStyle(OutlineButtonStyle(foreground: Theme.ink, border: Theme.ink))
            }
        case let .failed(text):
            message(title: "Couldn't record", body: text, symbol: "exclamationmark.triangle") { EmptyView() }
        }
    }

    private func dotLabel(_ text: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(Theme.text(.title3, .medium))
        }
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func message<Action: View>(title: String, body: String, symbol: String, @ViewBuilder action: () -> Action) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            Text(title).font(Theme.text(.title3, .medium)).foregroundStyle(Theme.ink)
            Text(body).font(Theme.text(.body)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            action().padding(.top, 8)
        }
        .padding(.horizontal, 32)
    }

    @ViewBuilder private var controls: some View {
        switch recorder.state {
        case .recording, .paused:
            HStack {
                Button { confirmDiscard = true } label: { roundButton("trash") }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Discard recording")
                Spacer()
                Button { Task { await recorder.stopAndSave(); router.dismiss() } } label: {
                    Circle().strokeBorder(Theme.accent, lineWidth: 3).frame(width: 96, height: 96)
                        .overlay {
                            Circle().fill(Theme.rec).frame(width: 76, height: 76)
                                .overlay { RoundedRectangle(cornerRadius: 6).fill(.white).frame(width: 26, height: 26) }
                        }
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Stop and save recording")
                Spacer()
                Button { recorder.state == .paused ? recorder.resume() : recorder.pause() } label: {
                    roundButton(recorder.state == .paused ? "mic" : "pause")
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(recorder.state == .paused ? "Resume recording" : "Pause recording")
            }
        case .permissionDenied, .failed:
            Button("Close") { recorder.acknowledgeError(); router.dismiss() }
                .buttonStyle(OutlineButtonStyle())
        default:
            Color.clear.frame(height: 96)
        }
    }

    private func roundButton(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(Theme.ink)
            .frame(width: 64, height: 64)
            .background(Theme.panel, in: Circle())
            .overlay(Circle().strokeBorder(Theme.line))
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = Int(t); return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
    private func spoken(_ t: TimeInterval) -> String { Duration.seconds(Int(t)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)) }
}
