import Foundation

public enum CaptureError: Error, LocalizedError, Equatable {
    case lowDiskSpace
    case emptyText
    case recordingNotFound

    public var errorDescription: String? {
        switch self {
        case .lowDiskSpace: "There is not enough free storage to record. Free up space and try again."
        case .emptyText: "There is nothing to save."
        case .recordingNotFound: "The recording could not be found."
        }
    }
}

/// Application-level commands over capture, destinations and delivery. UI and App Intents talk to this,
/// never to the store, the transport or the file system directly.
public final class CaptureService: Sendable {
    public let store: CaptureStore
    public let files: FileStore
    public let coordinator: DeliveryCoordinator
    public let credentials: CredentialStoring
    public static let minimumFreeBytes: Int64 = 50 * 1024 * 1024

    public init(store: CaptureStore, files: FileStore, coordinator: DeliveryCoordinator, credentials: CredentialStoring) {
        self.store = store; self.files = files; self.coordinator = coordinator; self.credentials = credentials
    }

    // MARK: Voice

    /// Reserves identity and a file path, and persists the capture row *before* any audio exists.
    public func beginRecording() async throws -> (id: UUID, url: URL) {
        if let free = files.availableCapacityBytes(), free < Self.minimumFreeBytes { throw CaptureError.lowDiskSpace }
        let id = UUID()
        let path = files.relativeAudioPath(for: id)
        _ = try await store.beginRecording(id: id, relativePath: path)
        return (id, files.url(forRelativePath: path))
    }

    /// Finalizes the file's metadata, flips the capture to `saved` and queues deliveries in one transaction.
    public func finishRecording(id: UUID, fallbackDuration: Double) async throws -> CaptureSnapshot {
        guard let capture = try await store.capture(id), let path = capture.audioRelativePath else { throw CaptureError.recordingNotFound }
        let size = files.fileSize(path)
        let probed = await AudioProbe.duration(of: files.url(forRelativePath: path))
        let duration = probed ?? fallbackDuration
        // Unreadable but non-empty: keep it (state .damaged) rather than risk losing it.
        let state: CaptureState = (size > 0 && duration > 0) ? .saved : .damaged
        let (saved, _) = try await store.finalizeRecording(id: id, duration: duration, byteCount: size, state: state)
        coordinator.kick()
        return saved
    }

    /// Explicit user discard of an in-progress recording.
    public func discardRecording(id: UUID) async {
        if let c = try? await store.capture(id), let path = c.audioRelativePath { files.deleteAudio(path) }
        try? await store.deleteCapture(id)
    }

    // MARK: Text

    @discardableResult
    public func saveText(_ text: String, draftID: UUID? = nil) async throws -> CaptureSnapshot {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptureError.emptyText }
        let (saved, _) = try await store.saveText(text, draftID: draftID)
        coordinator.kick()
        return saved
    }

    public func loadDraft() async -> CaptureSnapshot? { (try? await store.draft()) ?? nil }

    @discardableResult
    public func autosaveDraft(_ text: String, id: UUID?) async -> UUID? { (try? await store.saveDraft(text, id: id)) ?? id }

    public func discardDraft(id: UUID) async { try? await store.discardDraft(id) }

    // MARK: Captures

    public func deleteCapture(_ id: UUID) async {
        await coordinator.cancelDeliveries(forCapture: id)
        let capture = (try? await store.capture(id)) ?? nil
        try? await store.deleteCapture(id)
        if let path = capture?.audioRelativePath { files.deleteAudio(path) }
    }

    /// Auto-cleanup: deletes captures older than `days` that were delivered successfully to at least one destination.
    /// Returns how many were deleted. Undelivered captures are never touched.
    @discardableResult
    public func deleteDeliveredCaptures(olderThanDays days: Int, now: Date = Date()) async -> Int {
        guard days > 0, let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now),
              let ids = try? await store.captureIDsDeliveredBefore(cutoff) else { return 0 }
        for id in ids { await deleteCapture(id) }
        return ids.count
    }

    /// Queue a capture for every enabled destination that has not received it yet.
    @discardableResult
    public func deliverNow(captureID: UUID) async -> Int {
        let created = (try? await store.enqueueDeliveries(for: captureID, manual: true))?.count ?? 0
        await coordinator.processDue(userInitiated: true)
        return created
    }

    /// Ask for pending deliveries to be processed. Returns how many were handed to the transport.
    /// "Started" is not "delivered": completion is reported later by the transport.
    public func syncPending() async -> (started: Int, pendingBefore: Int) {
        let pending = ((try? await store.counts())?.pending) ?? 0
        let started = await coordinator.processDue(userInitiated: true)
        return (started, pending)
    }

    // MARK: Destinations

    /// Secrets are written to the Keychain first; the database only ever sees the non-secret configuration.
    @discardableResult
    public func saveDestination(_ destination: Destination, secrets: DestinationSecrets) async throws -> Destination {
        try credentials.save(secrets, for: destination.id)
        var d = destination
        d.config.headers = d.config.headers.map { var h = $0; if h.isSecret { h.value = "" }; return h }
        let saved = try await store.saveDestination(d)
        coordinator.kick()
        return saved
    }

    public func setDestinationEnabled(_ id: UUID, _ enabled: Bool) async {
        try? await store.setDestinationEnabled(id, enabled)
        if enabled { coordinator.kick() }
    }

    /// Removing a destination cancels its unfinished deliveries and forgets its credentials. Captures are untouched.
    public func removeDestination(_ id: UUID) async {
        let cancelled = (try? await store.removeDestination(id)) ?? []
        await coordinator.stopTransfers(cancelled)
        try? credentials.delete(destinationID: id)
    }
}
