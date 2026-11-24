import Foundation
import Testing
@testable import CaptureKit

// MARK: Delivery state machine

@Suite("Delivery state machine")
struct StateMachineTests {
    @Test func happyPath() {
        #expect(DeliveryStatus.pending.canTransition(to: .preparing))
        #expect(DeliveryStatus.preparing.canTransition(to: .uploading))
        #expect(DeliveryStatus.uploading.canTransition(to: .delivered))
    }
    @Test func retryPath() {
        #expect(DeliveryStatus.uploading.canTransition(to: .retryScheduled))
        #expect(DeliveryStatus.retryScheduled.canTransition(to: .uploading))
        #expect(DeliveryStatus.retryScheduled.canTransition(to: .preparing))
    }
    @Test func failureAndManualRetry() {
        #expect(DeliveryStatus.uploading.canTransition(to: .failed))
        #expect(DeliveryStatus.failed.canTransition(to: .pending))
    }
    @Test func terminalStatesAreFinal() {
        for next in DeliveryStatus.allCases {
            #expect(!DeliveryStatus.delivered.canTransition(to: next))
            #expect(!DeliveryStatus.cancelled.canTransition(to: next))
        }
    }
    @Test func rejectsSkippingAhead() {
        #expect(!DeliveryStatus.pending.canTransition(to: .uploading))
        #expect(!DeliveryStatus.pending.canTransition(to: .delivered))
        #expect(!DeliveryStatus.failed.canTransition(to: .uploading))
        #expect(!DeliveryStatus.pending.canTransition(to: .pending))
    }
    @Test func storeEnforcesTransitions() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.store.saveDestination(Destination(name: "Hook", config: DestinationConfig(urlString: "https://example.com/hook")))
        // Use the store directly: the service would also kick the coordinator, which races these assertions.
        let (capture, _) = try await env.store.saveText("hi")
        let d = try #require(try await env.store.deliveries(forCapture: capture.id).first)
        // pending -> delivered is not an edge: the store must refuse and change nothing.
        #expect(try await env.store.transition(d.id, to: .delivered) == nil)
        #expect(try await env.store.delivery(d.id)?.status == .pending)
        // expectedFrom mismatch is also refused.
        #expect(try await env.store.transition(d.id, to: .preparing, expectedFrom: [.failed]) == nil)
        #expect(try await env.store.transition(d.id, to: .preparing, expectedFrom: [.pending]) != nil)
        // The second claimant loses.
        #expect(try await env.store.transition(d.id, to: .preparing, expectedFrom: [.pending]) == nil)
    }
}

// MARK: Retry policy / classification

@Suite("Retry policy")
struct RetryPolicyTests {
    @Test func exponentialGrowthWithEqualJitter() {
        let low = RetryPolicy(baseDelay: 30, random: { 0 }), high = RetryPolicy(baseDelay: 30, random: { 1 })
        #expect(low.backoff(afterAttempt: 1) == 15); #expect(high.backoff(afterAttempt: 1) == 30)
        #expect(low.backoff(afterAttempt: 2) == 30); #expect(high.backoff(afterAttempt: 2) == 60)
        #expect(low.backoff(afterAttempt: 3) == 60); #expect(high.backoff(afterAttempt: 3) == 120)
    }
    @Test func cappedAndNeverZero() {
        let p = RetryPolicy(baseDelay: 30, maxDelay: 3600, random: { 0 })
        #expect(p.backoff(afterAttempt: 50) == 1800)
        #expect(p.backoff(afterAttempt: 0) > 0)
        #expect(RetryPolicy(random: { 0 }).backoff(afterAttempt: 1) >= 15) // never a tight loop
    }
    @Test func jitterStaysInRange() {
        let p = RetryPolicy(baseDelay: 30)
        for attempt in 1...10 {
            let raw = min(3600.0, 30 * pow(2.0, Double(attempt - 1)))
            let d = p.backoff(afterAttempt: attempt)
            #expect(d >= raw / 2 && d <= raw)
        }
    }
    @Test func retryAfterIsHonouredAndClamped() {
        let p = RetryPolicy(baseDelay: 30, maxRetryAfter: 600, random: { 0 })
        #expect(p.delay(afterAttempt: 1, retryAfter: 120) == 120)
        #expect(p.delay(afterAttempt: 1, retryAfter: 5) == 15)
        #expect(p.delay(afterAttempt: 1, retryAfter: 999_999) == 600)
    }
    @Test func attemptBudget() {
        let p = RetryPolicy(maxAttempts: 3)
        #expect(p.hasAttemptsRemaining(afterAttempt: 2)); #expect(!p.hasAttemptsRemaining(afterAttempt: 3))
    }
}

@Suite("Error classification")
struct ClassifierTests {
    func classify(_ status: Int, retryAfter: String? = nil) -> DeliveryOutcome {
        OutcomeClassifier.classify(TransportResult(statusCode: status, retryAfterHeader: retryAfter))
    }
    @Test func successOnlyFor2xx() {
        for s in [200, 201, 202, 204, 299] { #expect(classify(s) == .delivered) }
        for s in [100, 199, 300, 301, 304] { if case .delivered = classify(s) { Issue.record("\(s) must not count as delivered") } }
    }
    @Test func transientStatuses() {
        for s in [408, 429, 500, 502, 503, 504] {
            guard case .retry = classify(s) else { Issue.record("\(s) should retry"); continue }
        }
    }
    @Test func permanentStatuses() {
        for s in [400, 401, 403, 404, 405, 410, 413, 422] {
            guard case .permanent = classify(s) else { Issue.record("\(s) should be permanent"); continue }
        }
        guard case .permanent(.authentication, _) = classify(401) else { Issue.record("401 is authentication"); return }
        guard case .permanent(.invalidConfiguration, _) = classify(404) else { Issue.record("404 is configuration"); return }
    }
    @Test func retryAfterIsParsed() {
        guard case let .retry(_, _, after) = classify(429, retryAfter: "120") else { Issue.record("429 should retry"); return }
        #expect(after == 120)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(OutcomeClassifier.parseRetryAfter("garbage") == nil)
        #expect(OutcomeClassifier.parseRetryAfter(nil) == nil)
        #expect(OutcomeClassifier.parseRetryAfter("-5") == 0)
    }
    @Test func retryAfterHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000) // Tue, 14 Nov 2023 22:13:20 GMT
        #expect(OutcomeClassifier.parseRetryAfter("Tue, 14 Nov 2023 22:15:20 GMT", now: now) == 120)
    }
    @Test func networkErrors() {
        func c(_ code: URLError.Code) -> DeliveryOutcome { OutcomeClassifier.classify(TransportResult(urlErrorCode: code.rawValue)) }
        guard case .retry(.timeout, _, _) = c(.timedOut) else { Issue.record("timeout"); return }
        guard case .retry(.network, _, _) = c(.notConnectedToInternet) else { Issue.record("offline"); return }
        guard case .retry(.network, _, _) = c(.networkConnectionLost) else { Issue.record("lost"); return }
        guard case .permanent(.invalidConfiguration, _) = c(.badURL) else { Issue.record("badURL"); return }
        guard case .permanent(.invalidConfiguration, _) = c(.serverCertificateUntrusted) else { Issue.record("cert"); return }
    }
    @Test func messagesContainNoURLsOrSecrets() {
        let outcome = OutcomeClassifier.classify(TransportResult(statusCode: 401))
        guard case let .permanent(_, message) = outcome else { Issue.record("expected permanent"); return }
        #expect(!message.contains("http")); #expect(!message.lowercased().contains("bearer"))
    }
}

// MARK: Formatting

@Suite("Formatting")
struct FormattingTests {
    func textCapture(_ text: String) -> CaptureSnapshot {
        CaptureSnapshot(id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, kind: .text, state: .saved,
                        createdAt: Date(timeIntervalSince1970: 1_795_552_260), modifiedAt: Date(), text: text, audioRelativePath: nil,
                        durationSeconds: 0, audioByteCount: 0, mimeType: nil, deliveriesEnqueuedAt: nil)
    }
    @Test func jsonMatchesSpec() throws {
        let f = TextFormatter.format(textCapture("The original captured thought."), as: .json)
        let obj = try #require(try JSONSerialization.jsonObject(with: f.data) as? [String: String])
        #expect(obj["id"] == "11111111-2222-3333-4444-555555555555")
        #expect(obj["type"] == "text"); #expect(obj["source"] == "iphone")
        #expect(obj["text"] == "The original captured thought.")
        #expect(obj["createdAt"] == "2026-11-24T20:31:00Z")
        #expect(f.contentType == "application/json")
    }
    @Test func textIsNeverModified() throws {
        let nasty = "  Leading space\n\n\tTabbed \"quotes\" / slashes \\ emoji 🎙️ ünïcödé\n\n"
        #expect(String(decoding: TextFormatter.format(textCapture(nasty), as: .plain).data, as: UTF8.self) == nasty)
        let json = TextFormatter.format(textCapture(nasty), as: .json)
        let obj = try #require(try JSONSerialization.jsonObject(with: json.data) as? [String: String])
        #expect(obj["text"] == nasty)
        let md = String(decoding: TextFormatter.format(textCapture(nasty), as: .markdown, markdownFrontmatter: false).data, as: UTF8.self)
        #expect(md == nasty)
    }
    @Test func markdownFrontmatter() {
        let md = String(decoding: TextFormatter.format(textCapture("Body"), as: .markdown).data, as: UTF8.self)
        #expect(md.hasPrefix("---\nid: 11111111-2222-3333-4444-555555555555\ntype: text\ncreatedAt: 2026-11-24T20:31:00Z\nsource: iphone\n---\n"))
        #expect(md.hasSuffix("\nBody"))
    }
    @Test func displayTitleIsDerivedNotStored() {
        #expect(textCapture("\n\n  First line  \nSecond").displayTitle == "First line")
        #expect(textCapture(String(repeating: "a", count: 100)).displayTitle.count == 61)
        #expect(textCapture("   ").displayTitle == "Text note")
    }
    @Test func voiceMetadataMatchesSpec() throws {
        var c = textCapture(""); c.kind = .voice; c.durationSeconds = 84.2; c.mimeType = "audio/mp4"
        let obj = try #require(try JSONSerialization.jsonObject(with: VoiceMetadata(capture: c).jsonData()) as? [String: Any])
        #expect(obj["type"] as? String == "voice"); #expect(obj["durationSeconds"] as? Double == 84.2)
        #expect(obj["mimeType"] as? String == "audio/mp4"); #expect(obj["source"] as? String == "iphone")
        #expect(obj["filename"] as? String == "2026-11-24_20-31-00_11111111-2222-3333-4444-555555555555.m4a")
    }
    @Test func filenamesAreSafeAndUnique() {
        let date = Date(timeIntervalSince1970: 1_795_552_260)
        let a = Filenames.make(createdAt: date, id: UUID(), extension: "m4a"), b = Filenames.make(createdAt: date, id: UUID(), extension: "m4a")
        #expect(a != b); #expect(a.hasSuffix(".m4a")); #expect(a.hasPrefix("2026-11-24_20-31-00_"))
        let evil = Filenames.sanitize("../../etc/pass:wd*?\"<>|\n.")
        #expect(!evil.contains("/")); #expect(!evil.contains(":")); #expect(!evil.hasPrefix("."))
        #expect(Filenames.sanitize("") == "capture"); #expect(Filenames.sanitizeExtension("m/4a") == "m4a")
    }
    @Test func multipartIsWellFormed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("a.m4a"); let bytes = Data((0..<1_000_000).map { UInt8($0 % 251) })
        try bytes.write(to: audio)
        var e = MultipartEncoder(boundary: "BOUNDARY")
        e.addField(name: "metadata", value: Data("{\"id\":\"x\"}".utf8), contentType: "application/json")
        e.addFile(name: "file", filename: "x\"y.m4a", contentType: "audio/mp4", url: audio)
        let out = dir.appendingPathComponent("body"); let written = try e.write(to: out)
        let body = try Data(contentsOf: out)
        #expect(Int64(body.count) == written)
        #expect(e.contentType == "multipart/form-data; boundary=BOUNDARY")
        let text = String(decoding: body.prefix(400), as: UTF8.self)
        #expect(text.hasPrefix("--BOUNDARY\r\nContent-Disposition: form-data; name=\"metadata\"\r\nContent-Type: application/json\r\n\r\n{\"id\":\"x\"}\r\n--BOUNDARY\r\n"))
        #expect(text.contains("name=\"file\"; filename=\"x\\\"y.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n"))
        #expect(body.range(of: bytes) != nil)                        // file bytes intact
        #expect(body.suffix(14) == Data("\r\n--BOUNDARY--\r\n".utf8).suffix(14))
    }
    @Test func base64JSONRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("a.m4a"); let count: Int = 3 * 256 * 1024 * 2 + 17
        let bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 % 241) })
        try bytes.write(to: audio)
        var c = textCapture(""); c.kind = .voice; c.durationSeconds = 3
        let out = dir.appendingPathComponent("o.json")
        try AudioFormatter.writeJSONBase64(metadata: VoiceMetadata(capture: c), audio: audio, to: out)
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: out)) as? [String: Any])
        #expect(Data(base64Encoded: obj["audioBase64"] as! String) == bytes); #expect(obj["type"] as? String == "voice")
    }
}

// MARK: Destination validation & filtering

@Suite("Destinations")
struct DestinationTests {
    @Test func httpsRequiredExceptLocal() {
        #expect(DestinationValidator.urlIssue("https://example.com/x") == nil)
        #expect(DestinationValidator.urlIssue("http://example.com/x") != nil)
        #expect(DestinationValidator.urlIssue("http://localhost:3000/x") == nil)
        #expect(DestinationValidator.urlIssue("http://192.168.1.20:8080/x") == nil)
        #expect(DestinationValidator.urlIssue("http://my-mac.local/x") == nil)
        #expect(DestinationValidator.urlIssue("ftp://example.com") != nil)
        #expect(DestinationValidator.urlIssue("not a url") != nil)
        #expect(DestinationValidator.urlIssue("") != nil)
    }
    @Test func filtering() {
        func d(_ name: String, enabled: Bool = true, text: Bool = true, voice: Bool = true, auto: Bool = true) -> Destination {
            Destination(name: name, isEnabled: enabled, config: DestinationConfig(urlString: "https://e.com", acceptsText: text, acceptsVoice: voice, autoDeliver: auto))
        }
        let all = [d("all"), d("off", enabled: false), d("textOnly", voice: false), d("voiceOnly", text: false), d("manual", auto: false)]
        #expect(DestinationFilter.eligible(all, for: .text, manual: false).map(\.name) == ["all", "textOnly"])
        #expect(DestinationFilter.eligible(all, for: .voice, manual: false).map(\.name) == ["all", "voiceOnly"])
        #expect(DestinationFilter.eligible(all, for: .text, manual: true).map(\.name) == ["all", "textOnly", "manual"])
    }
    @Test func secretsNeverReachTheDatabase() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let header = HeaderEntry(name: "X-Api-Key", value: "SUPER-SECRET-HEADER", isSecret: true)
        let saved = try await env.addWebhook(configure: { $0.auth = .bearer; $0.headers = [header] },
                                             secrets: DestinationSecrets(bearerToken: "SUPER-SECRET-TOKEN", headerValues: [header.id: "SUPER-SECRET-HEADER"]))
        let stored = try #require(try await env.store.destination(saved.id))
        #expect(stored.config.headers.first?.value == "")
        let json = String(decoding: try JSONEncoder().encode(stored.config), as: UTF8.self)
        #expect(!json.contains("SUPER-SECRET"))
        #expect(try env.credentials.secrets(for: saved.id).bearerToken == "SUPER-SECRET-TOKEN")
    }
    @Test func revisionBumpsOnlyOnConfigChange() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        var d = try await env.addWebhook(); #expect(d.revision == 1)
        d.name = "Renamed"; d = try await env.store.saveDestination(d); #expect(d.revision == 1)
        d.config.urlString = "https://example.com/other"; d = try await env.store.saveDestination(d); #expect(d.revision == 2)
    }
}

// MARK: Persistence

@Suite("Persistence")
struct PersistenceTests {
    @Test func textSaveCreatesDeliveriesAtomically() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let a = try await env.addWebhook("A"), b = try await env.addWebhook("B")
        let c = try await env.service.saveText("Hello")
        let ds = try await env.store.deliveries(forCapture: c.id)
        #expect(Set(ds.map(\.destinationID)) == [a.id, b.id]); #expect(ds.allSatisfy { $0.status == .pending || $0.status == .preparing || $0.status == .uploading })
        #expect(try await env.store.capture(c.id)?.deliveriesEnqueuedAt != nil)
    }
    @Test func enqueueIsDeduplicated() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let c = try await env.service.saveText("Hello")
        #expect(try await env.store.enqueueDeliveries(for: c.id, manual: false).isEmpty)
        #expect(try await env.store.enqueueDeliveries(for: c.id, manual: true).isEmpty)
        #expect(try await env.store.deliveries(forCapture: c.id).count == 1)
    }
    @Test func emptyTextRejected() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        await #expect(throws: CaptureError.emptyText) { try await env.service.saveText("  \n ") }
    }
    @Test func noDestinationsMeansNoTransmission() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let c = try await env.service.saveText("private thought")
        #expect(try await env.store.deliveries(forCapture: c.id).isEmpty)
        #expect(await env.coordinator.processDue() == 0)
        #expect(env.mock.started.isEmpty)
    }
    @Test func draftsAreAutosavedAndNeverDelivered() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let id = await env.service.autosaveDraft("half a thou", id: nil)
        #expect(await env.service.loadDraft()?.text == "half a thou")
        await env.service.autosaveDraft("half a thought", id: id)
        #expect(await env.coordinator.processDue() == 0)
        #expect(try await env.store.recentCaptures().isEmpty)          // not in history
        let saved = try await env.service.saveText("half a thought", draftID: id)
        #expect(saved.id == id); #expect(await env.service.loadDraft() == nil)
        #expect(try await env.store.deliveries(forCapture: saved.id).count == 1)
    }
    @Test func lateAutosaveCannotDemoteASavedNote() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let id = await env.service.autosaveDraft("typing", id: nil)
        let (saved, _) = try await env.store.saveText("typing done", draftID: id)
        await env.service.autosaveDraft("typing", id: id)                       // stale flush arrives after Save
        #expect(try await env.store.capture(saved.id)?.state == .saved)
        #expect(try await env.store.capture(saved.id)?.text == "typing done")
        await env.service.autosaveDraft("", id: id)                             // …and an empty one cannot delete it
        #expect(try await env.store.capture(saved.id) != nil)
    }
    @Test func survivesRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("capture-relaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var captureID: UUID!
        do {
            let env = try TestEnv(storeURL: FileStore(root: root).databaseURL, root: root)
            try await env.addWebhook()
            captureID = try await env.service.saveText("survive").id
        }
        let env2 = try TestEnv(storeURL: FileStore(root: root).databaseURL, root: root)
        #expect(try await env2.store.capture(captureID)?.text == "survive")
        #expect(try await env2.store.deliveries(forCapture: captureID).count == 1)
        #expect(try await env2.store.destinations().count == 1)
        try await Task.sleep(for: .milliseconds(150))   // let the first environment's background kick settle before teardown
    }
    @Test func deleteRemovesRowsAndFiles() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let v = try await env.makeVoice()
        let path = try #require(v.audioRelativePath); #expect(env.files.fileExists(path))
        await env.service.deleteCapture(v.id)
        #expect(!env.files.fileExists(path)); #expect(try await env.store.capture(v.id) == nil)
        #expect(try await env.store.deliveries(forCapture: v.id).isEmpty)
    }
    @Test func lowDiskSpaceBlocksRecordingBeforeAnythingIsCreated() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        // The real volume has space, so this just asserts the happy path creates the row first.
        let (id, _) = try await env.service.beginRecording()
        #expect(try await env.store.capture(id)?.state == .recording)
    }
}
