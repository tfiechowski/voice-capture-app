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
        let row = library.row(captureID)
        VStack(spacing: 0) {
            HeaderBar(title: row.map { $0.capture.kind == .voice ? "Voice note" : "Text note" }) {
                Button { dismiss() } label: { IconButtonLabel(systemImage: "chevron.left") }
                    .buttonStyle(PressableButtonStyle()).accessibilityLabel("Back")
            } trailing: {
                if let row { shareButton(row.capture) }
            }
            if let row { content(row) }
            else {
                Spacer()
                Text("Capture not found").font(Theme.text(.body)).foregroundStyle(Theme.muted)
                Spacer()
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onDisappear { playback.stop() }
    }

    @ViewBuilder private func shareButton(_ capture: CaptureSnapshot) -> some View {
        Group {
            if let url = shareURL(capture) { ShareLink(item: url) { IconButtonLabel(systemImage: "square.and.arrow.up") } }
            else if let text = capture.text { ShareLink(item: text) { IconButtonLabel(systemImage: "square.and.arrow.up") } }
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Share")
    }

    @ViewBuilder private func content(_ row: LibraryModel.Row) -> some View {
        let capture = row.capture
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if capture.kind == .voice { voiceCard(capture) } else { textCard(capture) }
                delivery(row)
                let keys = row.deliveries.filter { $0.config.kind == .webhook }
                if !keys.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(keys) { d in
                            Text("Idempotency-Key \(d.idempotencyKey)").lineLimit(1).truncationMode(.tail)
                                .accessibilityLabel("Idempotency key for \(d.destinationName): \(d.idempotencyKey)")
                        }
                    }
                    .font(Theme.mono(.caption2)).foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }
            }
            .padding(.horizontal, Theme.screenPadding).padding(.top, 8).padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
        Button("Delete from this iPhone") { confirmDelete = true }
            .buttonStyle(OutlineButtonStyle(foreground: Theme.accent, height: 48))
            .padding(.horizontal, Theme.screenPadding).padding(.bottom, 8)
            .confirmationDialog("Delete this capture from this iPhone?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { Task { await deps.captureService.deleteCapture(capture.id); dismiss() } }
            } message: {
                Text(row.summary.needsAttention || row.deliveries.contains { $0.status.isInFlightOrQueued }
                     ? "It has not been delivered everywhere yet. Undelivered copies will be lost." : "Copies already delivered to destinations are not affected.")
            }
    }

    // MARK: Cards

    private func panel<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 14) { content() }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line))
    }

    private func metaLine(_ leading: String, _ trailing: String) -> some View {
        HStack { Text(leading); Spacer(); Text(trailing) }
            .font(Theme.mono(.caption)).foregroundStyle(Theme.muted)
            .accessibilityElement(children: .combine)
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day()) + ", " + date.formatted(.dateTime.hour().minute().second())
    }

    @ViewBuilder private func voiceCard(_ c: CaptureSnapshot) -> some View {
        panel {
            if let url = shareURL(c), c.state != .damaged {
                let active = playback.playingURL == url
                let playing = active && playback.isPlaying
                HStack(spacing: 14) {
                    Button { playback.toggle(url) } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 18))
                            .foregroundStyle(Theme.bg)
                            .frame(width: 52, height: 52).background(Theme.ink, in: Circle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(playing ? "Pause" : "Play recording")
                    BarsView(values: Self.waveform(seed: c.id), barWidth: 4, spacing: 2, color: Theme.muted,
                             progress: active ? playback.progress : nil, playedColor: Theme.ink)
                        .frame(height: 36).accessibilityHidden(true)
                }
            } else {
                Label(c.state == .damaged ? "This recording could not be finalized after an interruption. The raw file is kept; use Share to export it."
                                          : "The audio file is missing.", systemImage: "exclamationmark.triangle")
                    .font(Theme.text(.footnote)).foregroundStyle(Theme.accent)
            }
            let s = Int(c.durationSeconds.rounded())
            metaLine(timestamp(c.createdAt),
                     String(format: "%02d:%02d", s / 60, s % 60) + " · " + c.audioByteCount.formatted(.byteCount(style: .file)))
        }
    }

    private func textCard(_ c: CaptureSnapshot) -> some View {
        panel {
            Text(c.text ?? "").font(Theme.text(.title3)).lineSpacing(4).foregroundStyle(Theme.ink).textSelection(.enabled)
            metaLine(timestamp(c.createdAt), "\(c.text?.count ?? 0) chars")
        }
    }

    /// A decorative, stable waveform derived from the capture ID. Real peaks are not stored.
    private static func waveform(seed: UUID, count: Int = 64) -> [CGFloat] {
        var x = withUnsafeBytes(of: seed.uuid) { $0.loadUnaligned(as: UInt64.self) } | 1   // xorshift state
        return (0..<count).map { i in
            x ^= x << 13; x ^= x >> 7; x ^= x << 17
            let envelope = 0.55 + 0.45 * sin(Double(i) / Double(count) * .pi * 3)
            return CGFloat(0.15 + 0.85 * Double(x % 1000) / 1000 * envelope)
        }
    }

    // MARK: Delivery timeline

    @ViewBuilder private func delivery(_ row: LibraryModel.Row) -> some View {
        let capture = row.capture
        VStack(alignment: .leading, spacing: 14) {
            SectionLabel("Delivery")
            VStack(alignment: .leading, spacing: 0) {
                TimelineItem(title: "This iPhone", status: "saved", detail: "Written before any network call",
                             filled: true, isLast: row.deliveries.isEmpty)
                ForEach(Array(row.deliveries.enumerated()), id: \.element.id) { index, d in
                    DeliveryRowView(delivery: d, captureKind: capture.kind, isLast: index == row.deliveries.count - 1)
                }
            }
            if row.deliveries.isEmpty {
                Text("Not sent to any destination.").font(Theme.text(.footnote)).foregroundStyle(Theme.muted)
                if capture.state.isDeliverable {
                    Button("Deliver to enabled destinations") { Task { await deps.captureService.deliverNow(captureID: capture.id) } }
                        .buttonStyle(OutlineButtonStyle(height: 44))
                }
            }
        }
    }

    private func shareURL(_ c: CaptureSnapshot) -> URL? {
        guard let path = c.audioRelativePath, deps.files.fileExists(path) else { return nil }
        return deps.files.url(forRelativePath: path)
    }
}

/// One stop on the delivery timeline: a dot, a connecting line, a title with a mono status, and detail text.
private struct TimelineItem<Extra: View>: View {
    let title: String
    let status: String
    var statusColor: Color = Theme.muted
    let detail: String?
    let filled: Bool
    let isLast: Bool
    @ViewBuilder var extra: Extra

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 4) {
                Circle().fill(filled ? Theme.accent : .clear)
                    .overlay { Circle().strokeBorder(Theme.accent, lineWidth: 2) }
                    .frame(width: 12, height: 12)
                if !isLast { Rectangle().fill(Theme.line).frame(width: 2).frame(maxHeight: .infinity) }
            }
            .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).font(Theme.text(.body, .medium)).foregroundStyle(Theme.ink)
                    Spacer(minLength: 0)
                    Text(status).font(Theme.mono(.caption)).foregroundStyle(statusColor)
                }
                if let detail { Text(detail).font(Theme.text(.footnote)).foregroundStyle(Theme.muted) }
                extra
            }
            .padding(.bottom, isLast ? 0 : 18)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension TimelineItem where Extra == EmptyView {
    init(title: String, status: String, statusColor: Color = Theme.muted, detail: String?, filled: Bool, isLast: Bool) {
        self.init(title: title, status: status, statusColor: statusColor, detail: detail, filled: filled, isLast: isLast) { EmptyView() }
    }
}

struct DeliveryRowView: View {
    let delivery: DeliverySnapshot
    let captureKind: CaptureKind
    let isLast: Bool
    @Environment(\.dependencies) private var deps

    var body: some View {
        TimelineItem(title: delivery.destinationName, status: statusText, statusColor: attention ? Theme.accent : Theme.muted,
                     detail: detail, filled: delivery.status == .delivered, isLast: isLast) {
            if delivery.status == .failed {
                Button("Retry") { Task { await deps.deliveryCoordinator.retryDelivery(delivery.id) } }
                    .font(Theme.text(.footnote, .medium)).foregroundStyle(Theme.accent)
                    .padding(.top, 4)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var attention: Bool { delivery.status == .failed || delivery.status == .retryScheduled }

    private var statusText: String {
        switch delivery.status {
        case .pending: "waiting"
        case .preparing: "preparing"
        case .uploading: "sending"
        case .retryScheduled: "retry \(delivery.attemptCount)"
        case .delivered: "delivered"
        case .failed: "failed"
        case .cancelled: "cancelled"
        }
    }

    /// Error and next attempt when something is wrong; otherwise what the destination receives.
    private var detail: String {
        if delivery.status != .delivered, let error = delivery.lastError {
            if delivery.status == .retryScheduled, let next = delivery.nextAttemptAt {
                return "\(error) Next attempt \(next.formatted(.relative(presentation: .named)))."
            }
            return error
        }
        let c = delivery.config
        switch c.kind {
        case .folder: return "Folder · " + (captureKind == .voice ? "M4A + JSON sidecar" : formatName(c.textFormat))
        case .webhook: return "Webhook · " + (URL(string: c.urlString)?.host ?? c.urlString)
        }
    }

    private func formatName(_ f: TextFormat) -> String {
        switch f { case .plain: "Plain text"; case .markdown: "Markdown"; case .json: "JSON" }
    }
}
