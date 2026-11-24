import Foundation

/// Owns the on-disk layout. Audio lives in files, never in the database.
///
///     <root>/Audio/<capture-uuid>.m4a     user content: protected until first unlock, included in backups
///     <root>/Outbox/<delivery-uuid>/...   regenerable upload payloads: excluded from backups
///     <root>/Capture.sqlite               metadata
public struct FileStore: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public static func defaultRoot() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Capture", isDirectory: true)
    }

    public var audioDirectory: URL { root.appendingPathComponent("Audio", isDirectory: true) }
    public var outboxDirectory: URL { root.appendingPathComponent("Outbox", isDirectory: true) }
    public var databaseURL: URL { root.appendingPathComponent("Capture.sqlite") }

    public func prepare() throws {
        let fm = FileManager.default
        for dir in [root, audioDirectory, outboxDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: Self.protection)
        }
        var outbox = outboxDirectory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? outbox.setResourceValues(values)
    }

    /// `completeUntilFirstUserAuthentication`: files are readable after the first unlock following boot.
    /// This is deliberate: recording may start from a locked device and background uploads must be able
    /// to read their payload while the device is locked. `.complete` would break both.
    static var protection: [FileAttributeKey: Any] {
        #if os(iOS)
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        [:]
        #endif
    }

    public func relativeAudioPath(for captureID: UUID) -> String { "Audio/\(captureID.uuidString.lowercased()).m4a" }

    public func url(forRelativePath path: String) -> URL { root.appendingPathComponent(path) }

    public func outboxDirectory(for deliveryID: UUID) -> URL {
        outboxDirectory.appendingPathComponent(deliveryID.uuidString.lowercased(), isDirectory: true)
    }

    public func makeOutboxDirectory(for deliveryID: UUID) throws -> URL {
        let dir = outboxDirectory(for: deliveryID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: Self.protection)
        return dir
    }

    public func removeOutbox(for deliveryID: UUID) {
        try? FileManager.default.removeItem(at: outboxDirectory(for: deliveryID))
    }

    public func outboxDeliveryIDs() -> [UUID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: outboxDirectory.path)) ?? []
        return names.compactMap { UUID(uuidString: $0) }
    }

    public func audioFileCaptureIDs() -> [UUID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: audioDirectory.path)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".m4a") else { return nil }
            return UUID(uuidString: String(name.dropLast(4)))
        }
    }

    public func fileExists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: url(forRelativePath: relativePath).path)
    }

    public func fileSize(_ relativePath: String) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url(forRelativePath: relativePath).path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func deleteAudio(_ relativePath: String) {
        try? FileManager.default.removeItem(at: url(forRelativePath: relativePath))
    }

    public func totalAudioBytes() -> Int64 {
        let urls = (try? FileManager.default.contentsOfDirectory(at: audioDirectory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return urls.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    public func availableCapacityBytes() -> Int64? {
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
