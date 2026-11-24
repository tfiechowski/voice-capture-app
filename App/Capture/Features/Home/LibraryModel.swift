import Foundation
import Observation
import CaptureKit

enum DeliverySummary: Equatable {
    case storedLocally            // no destinations received it
    case waiting(Int)             // pending / uploading / retry scheduled
    case failed(Int)
    case delivered(Int)
    case unusable(String)         // damaged / file missing

    var label: String {
        switch self {
        case .storedLocally: "Stored on this iPhone"
        case let .waiting(n): n == 1 ? "Waiting to deliver" : "Waiting (\(n))"
        case let .failed(n): n == 1 ? "Delivery failed" : "\(n) deliveries failed"
        case let .delivered(n): n == 1 ? "Delivered" : "Delivered to \(n)"
        case let .unusable(reason): reason
        }
    }
    var symbol: String {
        switch self {
        case .storedLocally: "internaldrive"
        case .waiting: "clock"
        case .failed, .unusable: "exclamationmark.triangle.fill"
        case .delivered: "checkmark.circle"
        }
    }
    var needsAttention: Bool { if case .failed = self { true } else if case .unusable = self { true } else { false } }
}

/// Read-only view model: snapshots of the database for SwiftUI. It never mutates anything.
@MainActor
@Observable
final class LibraryModel {
    struct Row: Identifiable, Equatable {
        let capture: CaptureSnapshot
        let deliveries: [DeliverySnapshot]
        var id: UUID { capture.id }
        var summary: DeliverySummary {
            switch capture.state {
            case .damaged: return .unusable("Recording damaged. File kept.")
            case .fileMissing: return .unusable("Audio file missing")
            default: break
            }
            let live = deliveries.filter { $0.status != .cancelled }
            if live.isEmpty { return .storedLocally }
            let failed = live.filter { $0.status == .failed }.count
            if failed > 0 { return .failed(failed) }
            let waiting = live.filter { $0.status.isInFlightOrQueued }.count
            if waiting > 0 { return .waiting(waiting) }
            return .delivered(live.count)
        }
    }

    private(set) var rows: [Row] = []
    private(set) var counts = DeliveryCounts()
    private(set) var destinations: [Destination] = []
    private(set) var audioBytes: Int64 = 0
    private let store: CaptureStore
    private let files: FileStore

    init(store: CaptureStore, files: FileStore) { self.store = store; self.files = files }

    func reload() async {
        guard let captures = try? await store.recentCaptures(limit: 500),
              let all = try? await store.allDeliveries() else { return }
        let byCapture = Dictionary(grouping: all, by: \.captureID)
        rows = captures.map { Row(capture: $0, deliveries: byCapture[$0.id] ?? []) }
        counts = (try? await store.counts()) ?? counts
        destinations = (try? await store.destinations()) ?? destinations
        audioBytes = files.totalAudioBytes()
    }

    /// Keeps the snapshots fresh. Notifications only trigger a refresh; nothing is routed through them.
    func observeChanges() async {
        await reload()
        for await _ in NotificationCenter.default.notifications(named: .captureStoreDidChange) {
            await reload()
        }
    }

    func row(_ id: UUID) -> Row? { rows.first { $0.id == id } }
}
