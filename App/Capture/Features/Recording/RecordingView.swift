import SwiftUI
import CaptureKit

struct RecordingView: View {
    @Environment(RecordingService.self) private var recorder
    @Environment(AppCoordinator.self) private var router
    @State private var confirmDiscard = false
    @ScaledMetric private var timerSize: CGFloat = 64

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            statusLabel
            Text(timeString(recorder.elapsed))
                .font(.system(size: timerSize, weight: .light, design: .rounded)).monospacedDigit()
                .accessibilityLabel("Elapsed time").accessibilityValue(spoken(recorder.elapsed))
            LevelsView(levels: recorder.levels, active: recorder.state == .recording)
                .frame(height: 64).padding(.horizontal).accessibilityHidden(true)
            if let notice = recorder.notice {
                Text(notice).font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal)
            }
            Spacer()
            controls
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .interactiveDismissDisabled(recorder.isActive)
        .confirmationDialog("Discard this recording?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Recording", role: .destructive) { Task { await recorder.discard(); router.dismiss() } }
            Button("Keep Recording", role: .cancel) {}
        } message: { Text("The audio recorded so far will be deleted.") }
    }

    @ViewBuilder private var statusLabel: some View {
        switch recorder.state {
        case .recording: Label("Recording", systemImage: "circle.fill").foregroundStyle(.red).font(.headline)
        case .paused: Label("Paused", systemImage: "pause.circle").foregroundStyle(.secondary).font(.headline)
        case .requestingPermission, .idle: Text("Starting…").foregroundStyle(.secondary).font(.headline)
        case .finishing: Text("Saving…").foregroundStyle(.secondary).font(.headline)
        case .permissionDenied:
            VStack(spacing: 12) {
                Label("Microphone access is off", systemImage: "mic.slash").font(.headline)
                Text("Allow microphone access in Settings to record voice notes.").multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                    .buttonStyle(.borderedProminent)
            }
        case let .failed(message):
            VStack(spacing: 12) {
                Label("Couldn't record", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.headline)
                Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var controls: some View {
        switch recorder.state {
        case .recording, .paused:
            HStack(spacing: 40) {
                Button { confirmDiscard = true } label: { circle("trash", .secondary) }
                    .accessibilityLabel("Discard recording")
                Button { Task { await recorder.stopAndSave(); router.dismiss() } } label: {
                    ZStack {
                        Circle().stroke(Color.red, lineWidth: 4).frame(width: 88, height: 88)
                        RoundedRectangle(cornerRadius: 8).fill(Color.red).frame(width: 34, height: 34)
                    }
                }
                .accessibilityLabel("Stop and save recording")
                Button { recorder.state == .paused ? recorder.resume() : recorder.pause() } label: {
                    circle(recorder.state == .paused ? "mic.fill" : "pause.fill", .primary)
                }
                .accessibilityLabel(recorder.state == .paused ? "Resume recording" : "Pause recording")
            }
        case .permissionDenied, .failed:
            Button("Close") { recorder.acknowledgeError(); router.dismiss() }.buttonStyle(.bordered).controlSize(.large)
        default:
            EmptyView()
        }
    }

    private func circle(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol).font(.title2).foregroundStyle(color)
            .frame(width: 60, height: 60).background(Circle().fill(Color(.secondarySystemBackground)))
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = Int(t); return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
    private func spoken(_ t: TimeInterval) -> String { Duration.seconds(Int(t)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)) }
}

/// A lightweight rolling level meter (not a full waveform): cheap to draw and cheap to update.
struct LevelsView: View {
    let levels: [Float]
    let active: Bool
    var body: some View {
        Canvas { context, size in
            let count = levels.count, barWidth = size.width / CGFloat(count)
            for (i, level) in levels.enumerated() {
                let h = max(3, CGFloat(level) * size.height)
                let rect = CGRect(x: CGFloat(i) * barWidth + barWidth * 0.2, y: (size.height - h) / 2, width: barWidth * 0.6, height: h)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth * 0.3), with: .color(active ? .red : .secondary))
            }
        }
    }
}
