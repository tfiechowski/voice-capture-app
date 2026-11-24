import Foundation

public enum FolderError: Error, LocalizedError, Equatable {
    case unavailable
    case writeFailed
    public var errorDescription: String? {
        switch self {
        case .unavailable: "The destination folder is unavailable. Re-select it in destination settings."
        case .writeFailed: "Could not write to the destination folder."
        }
    }
}

/// Resolves a persisted bookmark and runs `body` with security-scoped access to the folder.
public protocol FolderAccessing: Sendable {
    func withAccess(bookmark: Data, _ body: (URL) throws -> Void) throws
}

public struct SecurityScopedFolderAccess: FolderAccessing {
    public init() {}

    public static func makeBookmark(for url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        return try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    public func withAccess(bookmark: Data, _ body: (URL) throws -> Void) throws {
        var stale = false
        let url: URL
        do {
            #if os(macOS)
            url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            #else
            url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            #endif
        } catch { throw FolderError.unavailable }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { throw FolderError.unavailable }
        try body(url)
    }
}

/// Test/diagnostic access to a plain directory.
public struct DirectFolderAccess: FolderAccessing {
    let url: URL
    public init(_ url: URL) { self.url = url }
    public func withAccess(bookmark: Data, _ body: (URL) throws -> Void) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw FolderError.unavailable }
        try body(url)
    }
}

public enum FolderDelivery {
    /// Writes the capture into the folder. Names are deterministic per capture, so a retry overwrites
    /// instead of duplicating. Sidecars are written last, so a sidecar implies a complete audio file.
    public static func deliver(capture: CaptureSnapshot, config: DestinationConfig, files: FileStore,
                               access: FolderAccessing) throws {
        guard let bookmark = config.folderBookmark else { throw FolderError.unavailable }
        try access.withAccess(bookmark: bookmark) { folder in
            do {
                switch capture.kind {
                case .text:
                    let formatted = TextFormatter.format(capture, as: config.textFormat, markdownFrontmatter: config.markdownFrontmatter)
                    let name = Filenames.make(createdAt: capture.createdAt, id: capture.id, extension: formatted.fileExtension)
                    try write(formatted.data, to: folder.appendingPathComponent(name))
                case .voice:
                    guard let path = capture.audioRelativePath, files.fileExists(path) else { throw PayloadError.missingAudio }
                    let meta = VoiceMetadata(capture: capture)
                    try copy(files.url(forRelativePath: path), to: folder.appendingPathComponent(meta.filename))
                    let sidecar = (meta.filename as NSString).deletingPathExtension + ".json"
                    try write(meta.jsonData(pretty: true), to: folder.appendingPathComponent(sidecar))
                }
            } catch let error as PayloadError { throw error } catch { throw FolderError.writeFailed }
        }
    }

    private static func write(_ data: Data, to url: URL) throws {
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do { try data.write(to: target, options: .atomic) } catch { writeError = error }
        }
        if let e = coordinationError ?? writeError.map({ $0 as NSError }) { throw e }
    }

    private static func copy(_ source: URL, to destination: URL) throws {
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: .forReplacing, error: &coordinationError) { target in
            do {
                let part = target.appendingPathExtension("part")
                try? FileManager.default.removeItem(at: part)
                try FileManager.default.copyItem(at: source, to: part)
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                try FileManager.default.moveItem(at: part, to: target)
            } catch { copyError = error }
        }
        if let e = coordinationError ?? copyError.map({ $0 as NSError }) { throw e }
    }
}
