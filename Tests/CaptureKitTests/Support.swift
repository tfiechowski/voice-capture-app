import Foundation
import AVFoundation
import Network
@testable import CaptureKit

final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = date }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Scripted transport: records every upload, never touches the network.
final class MockTransport: UploadTransport, @unchecked Sendable {
    struct Started { let deliveryID: UUID; let request: URLRequest; let bodyFile: URL; let taskIdentifier: Int }
    let events: AsyncStream<UploadEvent>
    private let continuation: AsyncStream<UploadEvent>.Continuation
    private let lock = NSLock()
    private var _started: [Started] = []
    private var _live: [ActiveUpload] = []
    private var _cancelled: [Int] = []
    private var nextTask = 100

    init() { (events, continuation) = AsyncStream.makeStream(of: UploadEvent.self, bufferingPolicy: .unbounded) }

    var started: [Started] { lock.withLock { _started } }
    var cancelledTasks: [Int] { lock.withLock { _cancelled } }
    func startedCount(for id: UUID) -> Int { started.filter { $0.deliveryID == id }.count }

    func startUpload(deliveryID: UUID, request: URLRequest, bodyFile: URL) async throws -> Int {
        // Simulate a slow transport so concurrent callers actually overlap.
        try await Task.sleep(for: .milliseconds(20))
        return lock.withLock {
            if let existing = _live.first(where: { $0.deliveryID == deliveryID }) { return existing.taskIdentifier }
            nextTask += 1
            _started.append(Started(deliveryID: deliveryID, request: request, bodyFile: bodyFile, taskIdentifier: nextTask))
            _live.append(ActiveUpload(deliveryID: deliveryID, taskIdentifier: nextTask))
            return nextTask
        }
    }
    func cancelUpload(deliveryID: UUID) async { lock.withLock { remove { $0.deliveryID == deliveryID } } }
    func cancelUpload(taskIdentifier: Int) async { lock.withLock { remove { $0.taskIdentifier == taskIdentifier } } }
    private func remove(where match: (ActiveUpload) -> Bool) {
        for u in _live where match(u) { _cancelled.append(u.taskIdentifier) }
        _live.removeAll(where: match)
    }
    func activeUploads() async -> [ActiveUpload] { lock.withLock { _live } }

    /// Pretend a task is still alive from a previous launch.
    func seedLive(_ upload: ActiveUpload) { lock.withLock { _live.append(upload) } }

    func complete(_ deliveryID: UUID, _ result: TransportResult) {
        let task = lock.withLock { () -> Int in
            let t = _live.first { $0.deliveryID == deliveryID }?.taskIdentifier ?? 0
            _live.removeAll { $0.deliveryID == deliveryID }
            return t
        }
        continuation.yield(UploadEvent(deliveryID: deliveryID, taskIdentifier: task, result: result))
    }
}

struct TestEnv {
    let root: URL
    let files: FileStore
    let store: CaptureStore
    let credentials = InMemoryCredentialStore()
    let transport: UploadTransport
    var mock: MockTransport { transport as! MockTransport }
    let clock = ClockBox()
    let coordinator: DeliveryCoordinator
    let service: CaptureService
    let folderRoot: URL

    init(transport: UploadTransport = MockTransport(), retry: RetryPolicy = RetryPolicy(random: { 0 }),
         folderAccess: FolderAccessing? = nil, storeURL: URL? = nil, root: URL? = nil) throws {
        self.root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("capture-tests-\(UUID().uuidString)")
        files = FileStore(root: self.root)
        try files.prepare()
        folderRoot = self.root.appendingPathComponent("FolderTarget")
        try FileManager.default.createDirectory(at: folderRoot, withIntermediateDirectories: true)
        store = try CaptureStore(url: storeURL)
        self.transport = transport
        let clock = self.clock
        coordinator = DeliveryCoordinator(store: store, files: files, credentials: credentials, transport: transport,
                                          folderAccess: folderAccess ?? DirectFolderAccess(folderRoot), retry: retry, clock: { clock.now })
        service = CaptureService(store: store, files: files, coordinator: coordinator, credentials: credentials)
    }

    @discardableResult
    func addWebhook(_ name: String = "Hook", url: String = "https://example.com/hook", enabled: Bool = true,
                    configure: (inout DestinationConfig) -> Void = { _ in }, secrets: DestinationSecrets = .init()) async throws -> Destination {
        var config = DestinationConfig(kind: .webhook, urlString: url)
        configure(&config)
        return try await service.saveDestination(Destination(name: name, isEnabled: enabled, config: config), secrets: secrets)
    }

    /// Creates a voice capture the way the recorder does, with a real (or fake) file on disk.
    func makeVoice(seconds: Double = 1, valid: Bool = true) async throws -> CaptureSnapshot {
        let (id, url) = try await service.beginRecording()
        if valid { try writeSilentM4A(to: url, seconds: seconds) } else { try Data(repeating: 0xAB, count: 4096).write(to: url) }
        return try await service.finishRecording(id: id, fallbackDuration: seconds)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

func writeSilentM4A(to url: URL, seconds: Double) throws {
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let format = file.processingFormat
    let frames = AVAudioFrameCount(seconds * format.sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    try file.write(from: buffer)
}

func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

// MARK: Local HTTP server

struct RecordedRequest: @unchecked Sendable {
    var method = "", path = ""
    var headers: [String: String] = [:]
    var body = Data()
}

/// Minimal HTTP/1.1 server on localhost that replays scripted status codes.
final class LocalServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var _requests: [RecordedRequest] = []
    private var script: [(Int, [String: String])]
    private(set) var port: UInt16 = 0

    init(script: [(Int, [String: String])] = [(200, [:])]) throws {
        self.script = script
        listener = try NWListener(using: .tcp, on: .any)
    }

    var requests: [RecordedRequest] { lock.withLock { _requests } }
    var url: String { "http://127.0.0.1:\(port)/hook" }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !resumed else { return }
                switch state {
                case .ready: resumed = true; self.port = self.listener.port!.rawValue; c.resume()
                case let .failed(error): resumed = true; c.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
    }
    func stop() { listener.cancel() }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global())
        var buffer = Data()
        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data { buffer.append(data) }
                if let request = Self.parse(buffer) {
                    let (status, headers) = self.lock.withLock { () -> (Int, [String: String]) in
                        self._requests.append(request)
                        return self.script.count > 1 ? self.script.removeFirst() : (self.script.first ?? (200, [:]))
                    }
                    var response = "HTTP/1.1 \(status) X\r\nContent-Length: 2\r\nConnection: close\r\n"
                    for (k, v) in headers { response += "\(k): \(v)\r\n" }
                    response += "\r\nok"
                    conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
                } else if !done && error == nil { receive() } else { conn.cancel() }
            }
        }
        receive()
    }

    static func parse(_ data: Data) -> RecordedRequest? {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        var request = RecordedRequest()
        request.method = String(first.first ?? ""); request.path = first.count > 1 ? String(first[1]) : ""
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            request.headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[range.upperBound...]
        let length = Int(request.headers["content-length"] ?? "0") ?? 0
        guard body.count >= length else { return nil }
        request.body = Data(body.prefix(length))
        return request
    }
}

/// Real HTTP over a foreground session, adapting `URLSession` to the `UploadTransport` seam.
final class ForegroundTransport: UploadTransport, @unchecked Sendable {
    let events: AsyncStream<UploadEvent>
    private let continuation: AsyncStream<UploadEvent>.Continuation
    private let lock = NSLock()
    private var tasks: [UUID: (Int, Task<Void, Never>)] = [:]
    private var counter = 0
    private let session = URLSession(configuration: .ephemeral)

    init() { (events, continuation) = AsyncStream.makeStream(of: UploadEvent.self, bufferingPolicy: .unbounded) }

    func startUpload(deliveryID: UUID, request: URLRequest, bodyFile: URL) async throws -> Int {
        let id = lock.withLock { counter += 1; return counter }
        let task = Task { [session, continuation] in
            var result = TransportResult()
            do {
                let (_, response) = try await session.upload(for: request, fromFile: bodyFile)
                let http = response as? HTTPURLResponse
                result = TransportResult(statusCode: http?.statusCode, retryAfterHeader: http?.value(forHTTPHeaderField: "Retry-After"))
            } catch let e as URLError { result = TransportResult(urlErrorCode: e.code.rawValue) }
            catch { result = TransportResult(otherError: "failed") }
            continuation.yield(UploadEvent(deliveryID: deliveryID, taskIdentifier: id, result: result))
        }
        lock.withLock { tasks[deliveryID] = (id, task) }
        return id
    }
    func cancelUpload(deliveryID: UUID) async { lock.withLock { tasks[deliveryID]?.1.cancel() } }
    func cancelUpload(taskIdentifier: Int) async {}
    func activeUploads() async -> [ActiveUpload] { [] }
}
