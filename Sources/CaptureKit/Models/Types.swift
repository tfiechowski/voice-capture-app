import Foundation

public enum CaptureKind: String, Codable, Sendable, CaseIterable {
    case voice, text
}

/// Persistence state of a capture. Explicit intermediate states exist because the audio file
/// and the database row can never be written atomically together.
public enum CaptureState: String, Codable, Sendable {
    /// Recording in progress (or interrupted). The row exists *before* the first audio byte.
    case recording
    /// Text draft being edited. Never delivered.
    case draft
    /// Durably stored and eligible for delivery.
    case saved
    /// Rebuilt by startup reconciliation from an interrupted recording or orphaned file.
    case recovered
    /// File exists but cannot be decoded (typically an interrupted M4A). Kept, never deleted.
    case damaged
    /// Row exists but its audio file is gone.
    case fileMissing

    public var isDeliverable: Bool { self == .saved || self == .recovered }
}

public enum DestinationKind: String, Codable, Sendable, CaseIterable {
    case webhook, folder
}

public enum HTTPMethod: String, Codable, Sendable, CaseIterable {
    case post = "POST", put = "PUT"
}

public enum AuthMethod: String, Codable, Sendable, CaseIterable {
    case none, bearer, basic
}

public enum TextFormat: String, Codable, Sendable, CaseIterable {
    case plain, markdown, json

    public var fileExtension: String {
        switch self { case .plain: "txt"; case .markdown: "md"; case .json: "json" }
    }
    public var contentType: String {
        switch self {
        case .plain: "text/plain; charset=utf-8"
        case .markdown: "text/markdown; charset=utf-8"
        case .json: "application/json"
        }
    }
}

public enum VoiceFormat: String, Codable, Sendable, CaseIterable {
    case multipart, rawM4A, jsonBase64
    /// File destinations only: `<name>.m4a` plus `<name>.json`.
    case m4aWithSidecar
}

public enum DeliveryStatus: String, Codable, Sendable, CaseIterable {
    case pending, preparing, uploading, retryScheduled, delivered, failed, cancelled

    public var isTerminal: Bool { self == .delivered || self == .cancelled }
    /// Still expected to make progress without user action.
    public var isInFlightOrQueued: Bool {
        switch self {
        case .pending, .preparing, .uploading, .retryScheduled: true
        case .failed, .delivered, .cancelled: false
        }
    }

    /// The explicit delivery state machine. Every status change in the store goes through this.
    ///
    ///     pending -> preparing -> uploading -> delivered
    ///     uploading -> retryScheduled -> preparing/uploading
    ///     uploading -> failed -> (manual retry) pending
    ///
    /// Extra edges exist for crash recovery (`preparing/uploading -> pending`) and for late
    /// success reports from a background task that outlived its bookkeeping
    /// (`retryScheduled -> delivered`).
    public func canTransition(to next: DeliveryStatus) -> Bool {
        switch self {
        case .pending: [.preparing, .failed, .cancelled].contains(next)
        case .preparing: [.uploading, .pending, .retryScheduled, .failed, .cancelled, .delivered].contains(next)
        case .uploading: [.delivered, .retryScheduled, .failed, .cancelled, .pending].contains(next)
        case .retryScheduled: [.preparing, .uploading, .pending, .delivered, .failed, .cancelled].contains(next)
        case .failed: [.pending, .cancelled].contains(next)
        case .delivered, .cancelled: false
        }
    }
}

public struct HeaderEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    /// Empty when `isSecret`; the real value lives in the Keychain under this entry's `id`.
    public var value: String
    public var isSecret: Bool

    public init(id: UUID = UUID(), name: String = "", value: String = "", isSecret: Bool = false) {
        self.id = id; self.name = name; self.value = value; self.isSecret = isSecret
    }
}

/// Everything about a destination that is safe to store outside the Keychain.
/// A frozen copy of this is attached to every delivery so retries are predictable.
public struct DestinationConfig: Codable, Sendable, Equatable {
    public var kind: DestinationKind
    public var urlString: String
    public var method: HTTPMethod
    public var auth: AuthMethod
    public var basicUsername: String
    public var headers: [HeaderEntry]
    public var textFormat: TextFormat
    public var voiceFormat: VoiceFormat
    public var markdownFrontmatter: Bool
    public var multipartFileField: String
    public var multipartMetadataField: String
    public var folderBookmark: Data?
    public var folderName: String
    public var acceptsText: Bool
    public var acceptsVoice: Bool
    public var autoDeliver: Bool

    public init(kind: DestinationKind = .webhook, urlString: String = "", method: HTTPMethod = .post,
                auth: AuthMethod = .none, basicUsername: String = "", headers: [HeaderEntry] = [],
                textFormat: TextFormat = .json, voiceFormat: VoiceFormat? = nil,
                markdownFrontmatter: Bool = true, multipartFileField: String = "file",
                multipartMetadataField: String = "metadata", folderBookmark: Data? = nil,
                folderName: String = "", acceptsText: Bool = true, acceptsVoice: Bool = true,
                autoDeliver: Bool = true) {
        self.kind = kind; self.urlString = urlString; self.method = method; self.auth = auth
        self.basicUsername = basicUsername; self.headers = headers; self.textFormat = textFormat
        self.voiceFormat = voiceFormat ?? (kind == .folder ? .m4aWithSidecar : .multipart)
        self.markdownFrontmatter = markdownFrontmatter
        self.multipartFileField = multipartFileField; self.multipartMetadataField = multipartMetadataField
        self.folderBookmark = folderBookmark; self.folderName = folderName
        self.acceptsText = acceptsText; self.acceptsVoice = acceptsVoice; self.autoDeliver = autoDeliver
    }

    public func accepts(_ kind: CaptureKind) -> Bool {
        kind == .text ? acceptsText : acceptsVoice
    }
}

public struct Destination: Sendable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    /// Incremented whenever `config` changes. Deliveries remember the revision they were created under.
    public var revision: Int
    public var createdAt: Date
    public var config: DestinationConfig

    public init(id: UUID = UUID(), name: String, isEnabled: Bool = true, revision: Int = 1,
                createdAt: Date = Date(), config: DestinationConfig) {
        self.id = id; self.name = name; self.isEnabled = isEnabled; self.revision = revision
        self.createdAt = createdAt; self.config = config
    }
}

public struct CaptureSnapshot: Sendable, Identifiable, Equatable {
    public var id: UUID
    public var kind: CaptureKind
    public var state: CaptureState
    public var createdAt: Date
    public var modifiedAt: Date
    public var text: String?
    public var audioRelativePath: String?
    public var durationSeconds: Double
    public var audioByteCount: Int64
    public var mimeType: String?
    public var deliveriesEnqueuedAt: Date?

    /// First line of the text, trimmed; used as a display title only. The stored text is never modified.
    public var displayTitle: String {
        switch kind {
        case .voice: return "Voice note"
        case .text:
            let line = (text ?? "").split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
            if line.isEmpty { return "Text note" }
            return line.count > 60 ? String(line.prefix(60)) + "…" : line
        }
    }
}

public struct DeliverySnapshot: Sendable, Identifiable, Equatable {
    public var id: UUID
    public var captureID: UUID
    public var destinationID: UUID
    public var destinationName: String
    public var destinationRevision: Int
    public var status: DeliveryStatus
    public var attemptCount: Int
    public var manualRetryCount: Int
    public var createdAt: Date
    public var lastAttemptAt: Date?
    public var nextAttemptAt: Date?
    public var lastHTTPStatus: Int?
    public var lastError: String?
    public var deliveredAt: Date?
    public var taskIdentifier: Int?
    /// Frozen destination configuration used for automatic retries.
    public var config: DestinationConfig

    /// Stable for the lifetime of the logical delivery; reused on every retry.
    public var idempotencyKey: String { id.uuidString.lowercased() }
}
