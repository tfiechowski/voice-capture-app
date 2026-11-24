import Foundation

/// Production transport: a background `URLSession` with a stable identifier and file-based upload tasks,
/// so transfers continue while the app is suspended and can relaunch it on completion.
///
/// Not a view concern: it is created once by the app's dependency container and owned by `DeliveryCoordinator`.
public final class BackgroundUploader: NSObject, UploadTransport, URLSessionDataDelegate, @unchecked Sendable {
    public static let defaultIdentifier = "app.capture.uploads"

    public let events: AsyncStream<UploadEvent>
    private let continuation: AsyncStream<UploadEvent>.Continuation
    private var session: URLSession!
    private let lock = NSLock()
    private var systemCompletionHandler: (() -> Void)?

    public init(identifier: String = BackgroundUploader.defaultIdentifier) {
        (events, continuation) = AsyncStream.makeStream(of: UploadEvent.self, bufferingPolicy: .unbounded)
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true     // relaunch the app when transfers complete
        config.isDiscretionary = false             // captures are user-initiated; do not defer them
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 7 * 24 * 3600
        // Recreating the session with the same identifier after relaunch reattaches existing tasks
        // and replays their delegate callbacks into `events`.
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    /// Called by the app delegate from `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    public func setSystemCompletionHandler(_ handler: @escaping () -> Void) {
        lock.withLock { systemCompletionHandler = handler }
    }

    public func startUpload(deliveryID: UUID, request: URLRequest, bodyFile: URL) async throws -> Int {
        let existing = await session.allTasks.first { $0.taskDescription == deliveryID.uuidString && $0.state == .running }
        if let existing { return existing.taskIdentifier }
        let task = session.uploadTask(with: request, fromFile: bodyFile)
        task.taskDescription = deliveryID.uuidString   // survives relaunch: our correlation key
        task.resume()
        return task.taskIdentifier
    }

    public func cancelUpload(deliveryID: UUID) async {
        for task in await session.allTasks where task.taskDescription == deliveryID.uuidString { task.cancel() }
    }

    public func cancelUpload(taskIdentifier: Int) async {
        for task in await session.allTasks where task.taskIdentifier == taskIdentifier { task.cancel() }
    }

    public func activeUploads() async -> [ActiveUpload] {
        await session.allTasks
            .filter { $0.state == .running || $0.state == .suspended }
            .map { ActiveUpload(deliveryID: $0.taskDescription.flatMap(UUID.init(uuidString:)), taskIdentifier: $0.taskIdentifier) }
    }

    // MARK: URLSessionTaskDelegate

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let http = task.response as? HTTPURLResponse
        var result = TransportResult(statusCode: http?.statusCode,
                                     retryAfterHeader: http?.value(forHTTPHeaderField: "Retry-After"))
        if http == nil {
            if let urlError = error as? URLError { result.urlErrorCode = urlError.code.rawValue }
            else if let error { result.otherError = "Transfer failed (\((error as NSError).domain) \((error as NSError).code))" }
            else { result.otherError = "No response received" }
        }
        // Never log the request, headers or body. Only identifiers and status codes.
        continuation.yield(UploadEvent(deliveryID: task.taskDescription.flatMap(UUID.init(uuidString:)),
                                       taskIdentifier: task.taskIdentifier, result: result))
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // All queued completion events have been yielded; tell the system we are done so it can snapshot and suspend.
        let handler = lock.withLock { () -> (() -> Void)? in
            defer { systemCompletionHandler = nil }
            return systemCompletionHandler
        }
        if let handler { DispatchQueue.main.async { handler() } }
    }
}
