import SwiftUI
import CaptureKit

struct CaptureDetailView: View {
    let captureID: UUID
    @Environment(LibraryModel.self) private var library
    @Environment(PlaybackService.self) private var playback
    @Environment(\.dependencies) private var deps
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false

    var body: some View {
        Group {
            if let row = library.row(captureID) { content(row) } else { ContentUnavailableView("Capture not found", systemImage: "questionmark.folder") }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { playback.stop() }
    }

    @ViewBuilder private func content(_ row: LibraryModel.Row) -> some View {
        let capture = row.capture
        List {
            Section {
                if capture.kind == .voice { voiceControls(capture) }
                else { Text(capture.text ?? "").textSelection(.enabled) }
                LabeledContent("Captured") { Text(capture.createdAt, format: .dateTime.year().month().day().hour().minute().second()) }
                if capture.kind == .voice {
                    LabeledContent("Duration") { Text(Duration.seconds(capture.durationSeconds).formatted(.time(pattern: .minuteSecond))) }
                    LabeledContent("Size") { Text(capture.audioByteCount, format: .byteCount(style: .file)) }
                }
            }
            Section("Delivery") {
                if row.deliveries.isEmpty {
                    Text("Not sent to any destination.").foregroundStyle(.secondary)
                    if capture.state.isDeliverable {
                        Button("Deliver to Enabled Destinations") { Task { await deps.captureService.deliverNow(captureID: capture.id) } }
                    }
                }
                ForEach(row.deliveries) { DeliveryRowView(delivery: $0) }
            }
            Section {
                if let url = shareURL(capture) { ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") } }
                else if let text = capture.text { ShareLink(item: text) { Label("Share…", systemImage: "square.and.arrow.up") } }
                Button("Delete from This iPhone", role: .destructive) { confirmDelete = true }
            }
        }
        .navigationTitle(capture.kind == .voice ? "Voice Note" : capture.displayTitle)
        .confirmationDialog("Delete this capture from this iPhone?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await deps.captureService.deleteCapture(capture.id); dismiss() } }
        } message: {
            Text(row.summary.needsAttention || row.deliveries.contains { $0.status.isInFlightOrQueued }
                 ? "It has not been delivered everywhere yet. Undelivered copies will be lost." : "Copies already delivered to destinations are not affected.")
        }
    }

    private func shareURL(_ c: CaptureSnapshot) -> URL? {
        guard let path = c.audioRelativePath, deps.files.fileExists(path) else { return nil }
        return deps.files.url(forRelativePath: path)
    }

    @ViewBuilder private func voiceControls(_ c: CaptureSnapshot) -> some View {
        if let url = shareURL(c), c.state != .damaged {
            let active = playback.playingURL == url
            HStack(spacing: 16) {
                Button { playback.toggle(url) } label: { Image(systemName: active && playback.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 40)) }
                    .buttonStyle(.plain).accessibilityLabel(active && playback.isPlaying ? "Pause" : "Play recording")
                ProgressView(value: active ? playback.progress : 0).accessibilityHidden(true)
            }
        } else {
            Label(c.state == .damaged ? "This recording could not be finalized after an interruption. The raw file is kept; use Share to export it."
                                      : "The audio file is missing.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }
}

struct DeliveryRowView: View {
    let delivery: DeliverySnapshot
    @Environment(\.dependencies) private var deps

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(delivery.destinationName)
                Spacer()
                Text(statusText).font(.footnote).foregroundStyle(delivery.status == .failed ? Color.orange : .secondary)
            }
            if let error = delivery.lastError, delivery.status != .delivered {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            }
            if delivery.status == .retryScheduled, let next = delivery.nextAttemptAt {
                Text("Next attempt \(next, format: .relative(presentation: .named))").font(.footnote).foregroundStyle(.secondary)
            }
            if delivery.status == .failed {
                Button("Retry") { Task { await deps.deliveryCoordinator.retryDelivery(delivery.id) } }.font(.footnote)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        switch delivery.status {
        case .pending: "Waiting"
        case .preparing: "Preparing"
        case .uploading: "Sending"
        case .retryScheduled: "Retrying (attempt \(delivery.attemptCount))"
        case .delivered: "Delivered"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }
}
