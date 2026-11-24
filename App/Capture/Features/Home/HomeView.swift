import SwiftUI
import CaptureKit

struct HomeView: View {
    @Environment(AppCoordinator.self) private var router
    @Environment(LibraryModel.self) private var library
    @Environment(\.dependencies) private var deps
    @State private var showSettings = false

    var body: some View {
        @Bindable var router = router
        NavigationStack {
            VStack(spacing: 0) {
                if let error = deps.startupError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.orange).padding()
                }
                captureButtons
                if library.rows.isEmpty {
                    ContentUnavailableView("Nothing captured yet", systemImage: "waveform",
                                           description: Text("Record a voice note or write a thought. Everything is stored on this iPhone first."))
                } else {
                    List(library.rows) { row in
                        NavigationLink(value: row.id) { CaptureRowView(row: row) }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Capture")
            .navigationDestination(for: UUID.self) { CaptureDetailView(captureID: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { deliveryIndicator }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .fullScreenCover(isPresented: Binding(get: { router.presented != nil }, set: { if !$0 { router.dismiss() } })) {
                switch router.presented {
                case .recording: RecordingView()
                case .editor: TextEditorView()
                case nil: EmptyView()
                }
            }
            .task { await library.observeChanges() }
        }
    }

    private var captureButtons: some View {
        VStack(spacing: 12) {
            Button { router.submit(.startRecording) } label: {
                Label("Record Voice Note", systemImage: "mic.fill").frame(maxWidth: .infinity, minHeight: 52).font(.headline)
            }
            .buttonStyle(.borderedProminent).tint(.red)
            Button { router.submit(.writeThought) } label: {
                Label("Write Thought", systemImage: "square.and.pencil").frame(maxWidth: .infinity, minHeight: 52).font(.headline)
            }
            .buttonStyle(.bordered)
        }
        .padding([.horizontal, .top])
        .padding(.bottom, 8)
    }

    @ViewBuilder private var deliveryIndicator: some View {
        let c = library.counts
        if c.failed > 0 {
            Label("\(c.failed) failed", systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.orange)
                .accessibilityLabel("\(c.failed) deliveries failed")
        } else if c.pending > 0 {
            Label("\(c.pending) waiting", systemImage: "clock")
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityLabel("\(c.pending) deliveries waiting")
        }
    }
}

struct CaptureRowView: View {
    let row: LibraryModel.Row

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: row.capture.kind == .voice ? "waveform" : "text.alignleft")
                .frame(width: 28).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.capture.kind == .voice ? "Voice note" : row.capture.displayTitle).lineLimit(1)
                HStack(spacing: 6) {
                    Text(row.capture.createdAt, format: .dateTime.month().day().hour().minute())
                    if row.capture.kind == .voice, row.capture.durationSeconds > 0 {
                        Text("·"); Text(Duration.seconds(row.capture.durationSeconds).formatted(.time(pattern: .minuteSecond)))
                    }
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: row.summary.symbol)
                .foregroundStyle(row.summary.needsAttention ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityHint(row.summary.label)
    }
}
