import CoreData

public extension Notification.Name {
    /// Posted after any successful save. UI models use it only to refresh read-only snapshots.
    static let captureStoreDidChange = Notification.Name("app.capture.storeDidChange")
}

/// Fields a delivery transition may change alongside its status.
public struct DeliveryPatch: Sendable {
    public var incrementAttempt = false
    public var incrementManualRetry = false
    public var lastAttemptAt: Date?
    public var nextAttemptAt: Date?
    public var httpStatus: Int?
    public var error: String?
    public var clearError = false
    public var deliveredAt: Date?
    public var taskIdentifier: Int?
    public var config: DestinationConfig?
    public var destinationRevision: Int?
    public init() {}
}

public struct DeliveryCounts: Sendable, Equatable {
    public var pending = 0   // pending, preparing, uploading, retryScheduled
    public var failed = 0
    public var delivered = 0
    public init(pending: Int = 0, failed: Int = 0, delivered: Int = 0) {
        self.pending = pending; self.failed = failed; self.delivered = delivered
    }
}

/// The single writer for capture, destination and delivery state.
/// All work happens on one private-queue context, so mutations are serialized and
/// every status change is validated against `DeliveryStatus.canTransition`.
public final class CaptureStore: @unchecked Sendable {
    private let container: NSPersistentContainer
    private let context: NSManagedObjectContext

    /// `url == nil` creates an in-memory store (tests).
    public init(url: URL?) throws {
        container = NSPersistentContainer(name: "Capture", managedObjectModel: CaptureSchema.model)
        let description = NSPersistentStoreDescription()
        if let url {
            description.type = NSSQLiteStoreType
            description.url = url
            #if os(iOS)
            description.setOption(FileProtectionType.completeUntilFirstUserAuthentication as NSObject,
                                  forKey: NSPersistentStoreFileProtectionKey)
            #endif
        } else {
            description.type = NSInMemoryStoreType
        }
        description.shouldMigrateStoreAutomatically = true
        description.shouldInferMappingModelAutomatically = true
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        context = container.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    // MARK: Core

    private func perform<T>(_ body: @escaping (NSManagedObjectContext) throws -> T) async throws -> T {
        let ctx = context
        let (result, changed): (T, Bool) = try await ctx.perform {
            do {
                let value = try body(ctx)
                let hadChanges = ctx.hasChanges
                if hadChanges { try ctx.save() }
                return (value, hadChanges)
            } catch {
                ctx.rollback()
                throw error
            }
        }
        if changed { NotificationCenter.default.post(name: .captureStoreDidChange, object: nil) }
        return result
    }

    private func fetch<R: NSManagedObject>(_ type: R.Type, _ entity: String, _ predicate: NSPredicate? = nil,
                                           sort: [NSSortDescriptor] = [], limit: Int = 0,
                                           in ctx: NSManagedObjectContext) throws -> [R] {
        let request = NSFetchRequest<R>(entityName: entity)
        request.predicate = predicate
        request.sortDescriptors = sort
        request.fetchLimit = limit
        return try ctx.fetch(request)
    }

    private func captureRecord(_ id: UUID, _ ctx: NSManagedObjectContext) throws -> CaptureRecord? {
        try fetch(CaptureRecord.self, "CaptureRecord", NSPredicate(format: "id == %@", id as CVarArg), limit: 1, in: ctx).first
    }

    private func deliveryRecord(_ id: UUID, _ ctx: NSManagedObjectContext) throws -> DeliveryRecord? {
        try fetch(DeliveryRecord.self, "DeliveryRecord", NSPredicate(format: "id == %@", id as CVarArg), limit: 1, in: ctx).first
    }

    // MARK: Captures

    public func capture(_ id: UUID) async throws -> CaptureSnapshot? {
        try await perform { try self.captureRecord(id, $0)?.snapshot }
    }

    /// Creates the row *before* the first audio byte is written, so an interrupted recording is always findable.
    public func beginRecording(id: UUID, relativePath: String, now: Date = Date()) async throws -> CaptureSnapshot {
        try await perform { ctx in
            let r = CaptureRecord(context: ctx)
            r.id = id; r.kindRaw = CaptureKind.voice.rawValue; r.stateRaw = CaptureState.recording.rawValue
            r.createdAt = now; r.modifiedAt = now
            r.audioRelativePath = relativePath; r.mimeType = "audio/mp4"
            return r.snapshot
        }
    }

    /// Marks a recording as saved and creates its delivery records in ONE transaction.
    public func finalizeRecording(id: UUID, duration: Double, byteCount: Int64, state: CaptureState = .saved,
                                  now: Date = Date()) async throws -> (CaptureSnapshot, [DeliverySnapshot]) {
        try await perform { ctx in
            guard let r = try self.captureRecord(id, ctx) else { throw StoreError.captureNotFound }
            r.durationSeconds = duration; r.audioByteCount = byteCount
            r.stateRaw = state.rawValue; r.modifiedAt = now
            let deliveries = state.isDeliverable ? try self.enqueue(r, manual: false, now: now, ctx: ctx) : []
            return (r.snapshot, deliveries)
        }
    }

    public func setCaptureState(_ id: UUID, _ state: CaptureState, now: Date = Date()) async throws {
        try await perform { ctx in
            guard let r = try self.captureRecord(id, ctx) else { return }
            r.stateRaw = state.rawValue; r.modifiedAt = now
        }
    }

    /// Saves a text capture and queues its deliveries atomically. Reuses a draft row when `draftID` is given.
    public func saveText(_ text: String, draftID: UUID? = nil, now: Date = Date()) async throws -> (CaptureSnapshot, [DeliverySnapshot]) {
        try await perform { ctx in
            let r: CaptureRecord
            if let draftID, let existing = try self.captureRecord(draftID, ctx) { r = existing }
            else { r = CaptureRecord(context: ctx); r.id = UUID(); r.createdAt = now }
            r.kindRaw = CaptureKind.text.rawValue; r.stateRaw = CaptureState.saved.rawValue
            r.text = text; r.modifiedAt = now
            // The note's identity time is when it is saved, not when the draft was started.
            if draftID != nil { r.createdAt = now }
            let deliveries = try self.enqueue(r, manual: false, now: now, ctx: ctx)
            return (r.snapshot, deliveries)
        }
    }

    public func draft() async throws -> CaptureSnapshot? {
        try await perform {
            try self.fetch(CaptureRecord.self, "CaptureRecord", NSPredicate(format: "stateRaw == %@", CaptureState.draft.rawValue),
                           sort: [NSSortDescriptor(key: "modifiedAt", ascending: false)], limit: 1, in: $0).first?.snapshot
        }
    }

    /// Autosave. Empty text removes the draft row.
    @discardableResult
    public func saveDraft(_ text: String, id: UUID?, now: Date = Date()) async throws -> UUID? {
        try await perform { ctx in
            var record: CaptureRecord? = nil
            if let id { record = try self.captureRecord(id, ctx) }
            // A late autosave must never demote a capture that has already been saved (or delete it).
            if let record, record.stateRaw != CaptureState.draft.rawValue { return nil }
            if text.isEmpty { if let record { ctx.delete(record) }; return nil }
            let r = record ?? CaptureRecord(context: ctx)
            if record == nil { r.id = id ?? UUID(); r.createdAt = now }
            r.kindRaw = CaptureKind.text.rawValue; r.stateRaw = CaptureState.draft.rawValue
            r.text = text; r.modifiedAt = now
            return r.id
        }
    }

    public func discardDraft(_ id: UUID) async throws {
        try await perform { ctx in
            if let r = try self.captureRecord(id, ctx), r.stateRaw == CaptureState.draft.rawValue { ctx.delete(r) }
        }
    }

    /// Captures shown in history: everything except drafts and in-progress recordings.
    public func recentCaptures(limit: Int = 0) async throws -> [CaptureSnapshot] {
        try await perform {
            let hidden = [CaptureState.draft.rawValue, CaptureState.recording.rawValue]
            return try self.fetch(CaptureRecord.self, "CaptureRecord", NSPredicate(format: "NOT (stateRaw IN %@)", hidden),
                                  sort: [NSSortDescriptor(key: "createdAt", ascending: false)], limit: limit, in: $0).map(\.snapshot)
        }
    }

    public func allCaptures() async throws -> [CaptureSnapshot] {
        try await perform {
            try self.fetch(CaptureRecord.self, "CaptureRecord", sort: [NSSortDescriptor(key: "createdAt", ascending: false)], in: $0).map(\.snapshot)
        }
    }

    public func captures(in state: CaptureState) async throws -> [CaptureSnapshot] {
        try await perform {
            try self.fetch(CaptureRecord.self, "CaptureRecord", NSPredicate(format: "stateRaw == %@", state.rawValue), in: $0).map(\.snapshot)
        }
    }

    /// Inserts a capture for an audio file found on disk without a row (startup recovery).
    public func insertRecoveredVoice(id: UUID, relativePath: String, createdAt: Date, duration: Double,
                                     byteCount: Int64, state: CaptureState) async throws -> CaptureSnapshot {
        try await perform { ctx in
            let r = CaptureRecord(context: ctx)
            r.id = id; r.kindRaw = CaptureKind.voice.rawValue; r.stateRaw = state.rawValue
            r.createdAt = createdAt; r.modifiedAt = Date()
            r.audioRelativePath = relativePath; r.mimeType = "audio/mp4"
            r.durationSeconds = duration; r.audioByteCount = byteCount
            return r.snapshot
        }
    }

    public func deleteCapture(_ id: UUID) async throws {
        try await perform { ctx in
            if let r = try self.captureRecord(id, ctx) { ctx.delete(r) }
            for d in try self.fetch(DeliveryRecord.self, "DeliveryRecord", NSPredicate(format: "captureID == %@", id as CVarArg), in: ctx) {
                ctx.delete(d)
            }
        }
    }

    /// Captures created before `cutoff` that were delivered successfully to at least one destination.
    /// Anything never delivered (pending, failed, cancelled only), drafts and in-progress recordings are never returned.
    /// Destinations added later are deliberately ignored: one successful delivery is enough.
    public func captureIDsDeliveredBefore(_ cutoff: Date) async throws -> [UUID] {
        try await perform { ctx in
            let states = [CaptureState.saved.rawValue, CaptureState.recovered.rawValue]
            let old = try self.fetch(CaptureRecord.self, "CaptureRecord",
                                     NSPredicate(format: "createdAt < %@ AND stateRaw IN %@", cutoff as NSDate, states), in: ctx).map(\.id)
            guard !old.isEmpty else { return [] }
            let delivered = try self.fetch(DeliveryRecord.self, "DeliveryRecord",
                                           NSPredicate(format: "statusRaw == %@ AND captureID IN %@", DeliveryStatus.delivered.rawValue, old), in: ctx)
            let ids = Set(delivered.map(\.captureID))
            return old.filter(ids.contains)
        }
    }

    // MARK: Destinations

    public func destinations() async throws -> [Destination] {
        try await perform {
            try self.fetch(DestinationRecord.self, "DestinationRecord",
                           sort: [NSSortDescriptor(key: "sortOrder", ascending: true), NSSortDescriptor(key: "createdAt", ascending: true)],
                           in: $0).map(\.snapshot)
        }
    }

    public func destination(_ id: UUID) async throws -> Destination? {
        try await perform {
            try self.fetch(DestinationRecord.self, "DestinationRecord", NSPredicate(format: "id == %@", id as CVarArg), limit: 1, in: $0).first?.snapshot
        }
    }

    /// Inserts or updates. The revision is bumped when the configuration (not merely the name or enabled flag) changes.
    @discardableResult
    public func saveDestination(_ destination: Destination) async throws -> Destination {
        try await perform { ctx in
            let existing = try self.fetch(DestinationRecord.self, "DestinationRecord",
                                          NSPredicate(format: "id == %@", destination.id as CVarArg), limit: 1, in: ctx).first
            let r = existing ?? DestinationRecord(context: ctx)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let newData = try encoder.encode(destination.config)
            if existing == nil {
                r.id = destination.id; r.createdAt = destination.createdAt; r.revision = 1
                r.sortOrder = Int32(try self.fetch(DestinationRecord.self, "DestinationRecord", in: ctx).count)
            } else if (try? JSONDecoder().decode(DestinationConfig.self, from: r.configData)) != destination.config {
                // Compare decoded values, not bytes: JSON key order is not a stable identity.
                r.revision += 1
            }
            r.name = destination.name; r.isEnabled = destination.isEnabled; r.configData = newData
            return r.snapshot
        }
    }

    public func setDestinationEnabled(_ id: UUID, _ enabled: Bool) async throws {
        try await perform { ctx in
            try self.fetch(DestinationRecord.self, "DestinationRecord", NSPredicate(format: "id == %@", id as CVarArg), limit: 1, in: ctx).first?.isEnabled = enabled
        }
    }

    /// Removes a destination. Its unfinished deliveries are cancelled (kept as history with a clear reason),
    /// never redirected. Returns the cancelled delivery IDs so the caller can stop their transfers.
    public func removeDestination(_ id: UUID, now: Date = Date()) async throws -> [UUID] {
        try await perform { ctx in
            if let r = try self.fetch(DestinationRecord.self, "DestinationRecord", NSPredicate(format: "id == %@", id as CVarArg), limit: 1, in: ctx).first {
                ctx.delete(r)
            }
            var cancelled: [UUID] = []
            let open = try self.fetch(DeliveryRecord.self, "DeliveryRecord", NSPredicate(format: "destinationID == %@", id as CVarArg), in: ctx)
            for d in open {
                guard let s = DeliveryStatus(rawValue: d.statusRaw), s.canTransition(to: .cancelled) else { continue }
                d.statusRaw = DeliveryStatus.cancelled.rawValue
                d.lastError = "Destination was removed"
                d.nextAttemptAt = nil; d.taskIdentifier = 0
                cancelled.append(d.id)
            }
            return cancelled
        }
    }

    // MARK: Deliveries

    /// Creates delivery records for every enabled destination that accepts this capture and has none yet.
    /// `manual == false` additionally requires the destination's automatic-delivery flag.
    @discardableResult
    public func enqueueDeliveries(for captureID: UUID, manual: Bool, now: Date = Date()) async throws -> [DeliverySnapshot] {
        try await perform { ctx in
            guard let r = try self.captureRecord(captureID, ctx), CaptureState(rawValue: r.stateRaw)?.isDeliverable == true else { return [] }
            return try self.enqueue(r, manual: manual, now: now, ctx: ctx)
        }
    }

    private func enqueue(_ capture: CaptureRecord, manual: Bool, now: Date, ctx: NSManagedObjectContext) throws -> [DeliverySnapshot] {
        let kind = CaptureKind(rawValue: capture.kindRaw) ?? .text
        let destinations = try fetch(DestinationRecord.self, "DestinationRecord", NSPredicate(format: "isEnabled == YES"),
                                     sort: [NSSortDescriptor(key: "sortOrder", ascending: true)], in: ctx).map(\.snapshot)
        let existing = Set(try fetch(DeliveryRecord.self, "DeliveryRecord", NSPredicate(format: "captureID == %@", capture.id as CVarArg), in: ctx).map(\.destinationID))
        var created: [DeliverySnapshot] = []
        for d in DestinationFilter.eligible(destinations, for: kind, manual: manual) where !existing.contains(d.id) {
            let r = DeliveryRecord(context: ctx)
            r.id = UUID(); r.captureID = capture.id; r.destinationID = d.id; r.destinationName = d.name
            r.destinationRevision = Int32(d.revision); r.statusRaw = DeliveryStatus.pending.rawValue
            r.createdAt = now; r.configData = try JSONEncoder().encode(d.config)
            created.append(r.snapshot)
        }
        capture.deliveriesEnqueuedAt = now
        return created
    }

    public func delivery(_ id: UUID) async throws -> DeliverySnapshot? {
        try await perform { try self.deliveryRecord(id, $0)?.snapshot }
    }

    public func deliveries(forCapture id: UUID) async throws -> [DeliverySnapshot] {
        try await perform {
            try self.fetch(DeliveryRecord.self, "DeliveryRecord", NSPredicate(format: "captureID == %@", id as CVarArg),
                           sort: [NSSortDescriptor(key: "createdAt", ascending: true)], in: $0).map(\.snapshot)
        }
    }

    public func allDeliveries(in statuses: [DeliveryStatus]? = nil) async throws -> [DeliverySnapshot] {
        try await perform {
            let predicate = statuses.map { NSPredicate(format: "statusRaw IN %@", $0.map(\.rawValue)) }
            return try self.fetch(DeliveryRecord.self, "DeliveryRecord", predicate,
                                  sort: [NSSortDescriptor(key: "createdAt", ascending: true)], in: $0).map(\.snapshot)
        }
    }

    /// Deliveries ready to start now. Deliveries of disabled destinations are paused (left untouched).
    public func eligibleDeliveries(now: Date = Date()) async throws -> [DeliverySnapshot] {
        try await perform { ctx in
            let enabled = Set(try self.fetch(DestinationRecord.self, "DestinationRecord", NSPredicate(format: "isEnabled == YES"), in: ctx).map(\.id))
            let predicate = NSPredicate(format: "statusRaw == %@ OR (statusRaw == %@ AND nextAttemptAt <= %@)",
                                        DeliveryStatus.pending.rawValue, DeliveryStatus.retryScheduled.rawValue, now as NSDate)
            return try self.fetch(DeliveryRecord.self, "DeliveryRecord", predicate,
                                  sort: [NSSortDescriptor(key: "createdAt", ascending: true)], in: ctx)
                .map(\.snapshot).filter { enabled.contains($0.destinationID) }
        }
    }

    public func nextScheduledAttempt() async throws -> Date? {
        try await perform {
            try self.fetch(DeliveryRecord.self, "DeliveryRecord", NSPredicate(format: "statusRaw == %@", DeliveryStatus.retryScheduled.rawValue),
                           sort: [NSSortDescriptor(key: "nextAttemptAt", ascending: true)], limit: 1, in: $0).first?.nextAttemptAt
        }
    }

    public func counts() async throws -> DeliveryCounts {
        try await perform { ctx in
            var c = DeliveryCounts()
            for d in try self.fetch(DeliveryRecord.self, "DeliveryRecord", in: ctx) {
                switch DeliveryStatus(rawValue: d.statusRaw) ?? .failed {
                case .pending, .preparing, .uploading, .retryScheduled: c.pending += 1
                case .failed: c.failed += 1
                case .delivered: c.delivered += 1
                case .cancelled: break
                }
            }
            return c
        }
    }

    /// The only way a delivery changes status. Returns nil (without changing anything) when the delivery is
    /// gone, is not in one of the `expectedFrom` states, or the edge is not in the state machine. Callers treat
    /// nil as "someone else already handled it", which is what makes concurrent/duplicate events harmless.
    @discardableResult
    public func transition(_ id: UUID, to next: DeliveryStatus, expectedFrom: Set<DeliveryStatus>? = nil,
                           patch: DeliveryPatch = DeliveryPatch()) async throws -> DeliverySnapshot? {
        try await perform { ctx in
            guard let r = try self.deliveryRecord(id, ctx), let current = DeliveryStatus(rawValue: r.statusRaw) else { return nil }
            if let expectedFrom, !expectedFrom.contains(current) { return nil }
            guard current.canTransition(to: next) else {
                Log.delivery.error("Rejected transition \(current.rawValue, privacy: .public) -> \(next.rawValue, privacy: .public) for \(id.uuidString, privacy: .public)")
                return nil
            }
            r.statusRaw = next.rawValue
            if next != .retryScheduled { r.nextAttemptAt = nil }
            if next != .uploading { r.taskIdentifier = 0 }
            self.apply(patch, to: r)
            return r.snapshot
        }
    }

    /// Updates bookkeeping fields (e.g. task identifier) without a status change, only while in `requiredStatus`.
    @discardableResult
    public func patchDelivery(_ id: UUID, requiredStatus: DeliveryStatus, patch: DeliveryPatch) async throws -> DeliverySnapshot? {
        try await perform { ctx in
            guard let r = try self.deliveryRecord(id, ctx), r.statusRaw == requiredStatus.rawValue else { return nil }
            self.apply(patch, to: r)
            return r.snapshot
        }
    }

    private func apply(_ p: DeliveryPatch, to r: DeliveryRecord) {
        if p.incrementAttempt { r.attemptCount += 1 }
        if p.incrementManualRetry { r.manualRetryCount += 1; r.attemptCount = 0 }
        if let v = p.lastAttemptAt { r.lastAttemptAt = v }
        if let v = p.nextAttemptAt { r.nextAttemptAt = v }
        if let v = p.httpStatus { r.lastHTTPStatus = Int32(v) }
        if p.clearError { r.lastError = nil }
        if let v = p.error { r.lastError = v }
        if let v = p.deliveredAt { r.deliveredAt = v }
        if let v = p.taskIdentifier { r.taskIdentifier = Int64(v) }
        if let v = p.config, let data = try? JSONEncoder().encode(v) { r.configData = data }
        if let v = p.destinationRevision { r.destinationRevision = Int32(v) }
    }
}

public enum StoreError: Error { case captureNotFound }

public enum DestinationFilter {
    /// Which destinations should receive a capture of `kind`.
    public static func eligible(_ destinations: [Destination], for kind: CaptureKind, manual: Bool) -> [Destination] {
        destinations.filter { $0.isEnabled && $0.config.accepts(kind) && (manual || $0.config.autoDeliver) }
    }
}
