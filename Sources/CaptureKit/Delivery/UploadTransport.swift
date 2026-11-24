import Foundation

public struct UploadEvent: Sendable, Equatable {
    /// Nil when the task carries no (parseable) delivery ID, i.e. an orphan.
    public var deliveryID: UUID?
    public var taskIdentifier: Int
    public var result: TransportResult
    public init(deliveryID: UUID?, taskIdentifier: Int, result: TransportResult) {
        self.deliveryID = deliveryID; self.taskIdentifier = taskIdentifier; self.result = result
    }
}

public struct ActiveUpload: Sendable, Equatable {
    public var deliveryID: UUID?
    public var taskIdentifier: Int
    public init(deliveryID: UUID?, taskIdentifier: Int) { self.deliveryID = deliveryID; self.taskIdentifier = taskIdentifier }
}

/// The seam between the delivery queue and the operating system's upload machinery.
/// Production: `BackgroundUploader`. Tests: a scripted mock or a foreground URLSession against a local server.
public protocol UploadTransport: Sendable {
    /// Completion events. Buffered, so events produced while the app was relaunching are not lost.
    var events: AsyncStream<UploadEvent> { get }
    /// Starts (or, if one already runs for this delivery, returns) an upload. Returns the task identifier.
    func startUpload(deliveryID: UUID, request: URLRequest, bodyFile: URL) async throws -> Int
    func cancelUpload(deliveryID: UUID) async
    func cancelUpload(taskIdentifier: Int) async
    /// Tasks the system currently knows about (running or suspended).
    func activeUploads() async -> [ActiveUpload]
}
