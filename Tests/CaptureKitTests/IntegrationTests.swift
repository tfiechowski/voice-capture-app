import Foundation
import Testing
@testable import CaptureKit

private func deliveries(_ env: TestEnv, _ capture: UUID) async -> [DeliverySnapshot] {
    (try? await env.store.deliveries(forCapture: capture)) ?? []
}
private func waitForUploads(_ env: TestEnv, _ n: Int) async -> Bool { await waitUntil { env.mock.started.count >= n } }
private func waitForStatus(_ env: TestEnv, _ id: UUID, _ s: DeliveryStatus) async -> Bool {
    await waitUntil { (try? await env.store.delivery(id))?.status == s }
}

@Suite("Delivery integration (mock transport)")
struct DeliveryIntegrationTests {

    // Scenario A: capture -> queue -> webhook receives audio + metadata.
    @Test func voiceNoteIsUploadedAsMultipartWithAuthAndIdempotencyKey() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook(configure: { $0.auth = .bearer }, secrets: DestinationSecrets(bearerToken: "tok123"))
        let voice = try await env.makeVoice(seconds: 1)
        #expect(voice.state == .saved)
        #expect(await waitForUploads(env, 1))

        let upload = try #require(env.mock.started.first)
        let d = try #require(await deliveries(env, voice.id).first)
        #expect(upload.request.httpMethod == "POST")
        #expect(upload.request.value(forHTTPHeaderField: "Authorization") == "Bearer tok123")
        #expect(upload.request.value(forHTTPHeaderField: "Idempotency-Key") == d.id.uuidString.lowercased())
        #expect(upload.request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        #expect(upload.request.httpBody == nil)                        // body is uploaded from a file
        let body = try Data(contentsOf: upload.bodyFile)
        let audio = try Data(contentsOf: env.files.url(forRelativePath: try #require(voice.audioRelativePath)))
        #expect(body.range(of: audio) != nil)
        let head = String(decoding: body.prefix(600), as: UTF8.self)
        #expect(head.contains("name=\"metadata\"")); #expect(head.contains("name=\"file\"; filename=\""))
        #expect(head.contains("\"type\":\"voice\""))

        // Not delivered until the transport reports a 2xx.
        #expect(try await env.store.delivery(d.id)?.status == .uploading)
        env.mock.complete(d.id, TransportResult(statusCode: 200))
        #expect(await waitForStatus(env, d.id, .delivered))
        let done = try #require(try await env.store.delivery(d.id))
        #expect(done.deliveredAt != nil); #expect(done.lastHTTPStatus == 200)
        #expect(!FileManager.default.fileExists(atPath: env.files.outboxDirectory(for: d.id).path))   // temp payload cleaned
        #expect(try await env.store.capture(voice.id) != nil)                                           // never auto-deleted
        #expect(env.files.fileExists(try #require(voice.audioRelativePath)))
    }

    // Scenario C: temporary error -> capture safe -> retry with the SAME idempotency key -> delivered.
    @Test func temporaryFailureRetriesWithSameIdempotencyKey() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let note = try await env.service.saveText("retry me")
        #expect(await waitForUploads(env, 1))
        let d = try #require(await deliveries(env, note.id).first)

        env.mock.complete(d.id, TransportResult(statusCode: 503, retryAfterHeader: "120"))
        #expect(await waitForStatus(env, d.id, .retryScheduled))
        let scheduled = try #require(try await env.store.delivery(d.id))
        #expect(scheduled.lastHTTPStatus == 503); #expect(scheduled.attemptCount == 1)
        #expect(scheduled.nextAttemptAt! >= env.clock.now.addingTimeInterval(120))   // Retry-After honoured
        #expect(try await env.store.capture(note.id)?.text == "retry me")             // content safe

        // Not due yet: no tight loop.
        #expect(await env.coordinator.processDue() == 0)
        env.clock.advance(60)
        #expect(await env.coordinator.processDue() == 0)
        #expect(env.mock.started.count == 1)

        env.clock.advance(61)
        #expect(await env.coordinator.processDue() == 1)
        #expect(env.mock.started.count == 2)
        let keys = env.mock.started.map { $0.request.value(forHTTPHeaderField: "Idempotency-Key") }
        #expect(keys[0] == keys[1]); #expect(keys[0] == d.idempotencyKey)
        env.mock.complete(d.id, TransportResult(statusCode: 201))
        #expect(await waitForStatus(env, d.id, .delivered))
        #expect(try await env.store.delivery(d.id)?.attemptCount == 2)
    }

    @Test func networkOfflineIsTransientAndBackoffGrows() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let note = try await env.service.saveText("offline")
        #expect(await waitForUploads(env, 1))
        let d = try #require(await deliveries(env, note.id).first)
        var previous: TimeInterval = 0
        for attempt in 1...3 {
            env.mock.complete(d.id, TransportResult(urlErrorCode: URLError.notConnectedToInternet.rawValue))
            #expect(await waitUntil {
                guard let cur = try? await env.store.delivery(d.id) else { return false }
                return cur.attemptCount == attempt && cur.status == .retryScheduled
            })
            let wait = try #require(try await env.store.delivery(d.id)?.nextAttemptAt).timeIntervalSince(env.clock.now)
            #expect(wait > previous); previous = wait
            env.clock.advance(wait + 1)
            #expect(await env.coordinator.processDue() == 1)
        }
    }

    @Test func permanentFailureIsNotRetriedAutomaticallyButCanBeFixedAndRetried() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        var dest = try await env.addWebhook(url: "https://example.com/wrong")
        let note = try await env.service.saveText("auth")
        #expect(await waitForUploads(env, 1))
        let d = try #require(await deliveries(env, note.id).first)
        env.mock.complete(d.id, TransportResult(statusCode: 401))
        #expect(await waitForStatus(env, d.id, .failed))
        #expect(try await env.store.delivery(d.id)?.lastError?.contains("authentication") == true)

        env.clock.advance(86_400)
        #expect(await env.coordinator.processDue() == 0)           // never retried automatically
        #expect(env.mock.started.count == 1)

        // User fixes the URL and token, then retries manually.
        dest.config.urlString = "https://example.com/right"; dest.config.auth = .bearer
        try await env.service.saveDestination(dest, secrets: DestinationSecrets(bearerToken: "fixed"))
        #expect(await env.coordinator.retryDelivery(d.id) == .queued)
        #expect(await waitForUploads(env, 2))
        let retry = env.mock.started[1]
        #expect(retry.request.url?.absoluteString == "https://example.com/right")
        #expect(retry.request.value(forHTTPHeaderField: "Authorization") == "Bearer fixed")
        #expect(retry.request.value(forHTTPHeaderField: "Idempotency-Key") == d.idempotencyKey)   // same logical delivery
        #expect(try await env.store.delivery(d.id)?.manualRetryCount == 1)
    }

    @Test func givesUpAfterMaxAttemptsButKeepsTheCapture() async throws {
        let env = try TestEnv(retry: RetryPolicy(maxAttempts: 2, random: { 0 })); defer { env.cleanup() }
        try await env.addWebhook()
        let note = try await env.service.saveText("stubborn")
        #expect(await waitForUploads(env, 1))
        let d = try #require(await deliveries(env, note.id).first)
        env.mock.complete(d.id, TransportResult(statusCode: 500))
        #expect(await waitForStatus(env, d.id, .retryScheduled))
        env.clock.advance(3600); _ = await env.coordinator.processDue()
        #expect(await waitForUploads(env, 2))
        env.mock.complete(d.id, TransportResult(statusCode: 500))
        #expect(await waitForStatus(env, d.id, .failed))
        #expect(try await env.store.delivery(d.id)?.lastError?.hasPrefix("Gave up after 2 attempts") == true)
        #expect(try await env.store.capture(note.id)?.text == "stubborn")
    }

    // Scenario D: two destinations, independent states, only the failed one retried.
    @Test func multipleDestinationsAreIndependent() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let a = try await env.addWebhook("A", url: "https://a.example.com/in")
        let b = try await env.addWebhook("B", url: "https://b.example.com/in")
        let note = try await env.service.saveText("both")
        #expect(await waitForUploads(env, 2))
        let ds = await deliveries(env, note.id)
        #expect(ds.count == 2); #expect(Set(ds.map(\.id)).count == 2)
        let da = try #require(ds.first { $0.destinationID == a.id }), db = try #require(ds.first { $0.destinationID == b.id })
        #expect(da.idempotencyKey != db.idempotencyKey)

        env.mock.complete(da.id, TransportResult(statusCode: 200))
        env.mock.complete(db.id, TransportResult(statusCode: 502))
        #expect(await waitForStatus(env, da.id, .delivered)); #expect(await waitForStatus(env, db.id, .retryScheduled))

        env.clock.advance(3600)
        _ = await env.coordinator.processDue()
        #expect(await waitForUploads(env, 3))
        try await Task.sleep(for: .milliseconds(100))
        #expect(env.mock.startedCount(for: da.id) == 1)      // delivered one is never resent
        #expect(env.mock.startedCount(for: db.id) == 2)
        env.mock.complete(db.id, TransportResult(statusCode: 200))
        #expect(await waitForStatus(env, db.id, .delivered))
    }

    @Test func concurrentProcessingNeverDuplicatesAnUpload() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://example.com/h")))
        let (note, _) = try await env.store.saveText("once")      // no kick
        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<10 { group.addTask { await env.coordinator.processDue() } }
            for await _ in group {}
        }
        let d = try #require(await deliveries(env, note.id).first)
        #expect(env.mock.startedCount(for: d.id) == 1)
        #expect(try await env.store.delivery(d.id)?.attemptCount == 1)
    }

    @Test func duplicateAndLateEventsAreHarmless() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let note = try await env.service.saveText("dupe")
        #expect(await waitForUploads(env, 1))
        let d = try #require(await deliveries(env, note.id).first)
        env.mock.complete(d.id, TransportResult(statusCode: 200))
        #expect(await waitForStatus(env, d.id, .delivered))
        env.mock.complete(d.id, TransportResult(statusCode: 500))        // stale failure must not demote
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await env.store.delivery(d.id)?.status == .delivered)
    }

    @Test func nonSuccessStatusIsNeverDelivered() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let note = try await env.service.saveText("redirect")
        #expect(await waitForUploads(env, 1))
        let d = try #require(await deliveries(env, note.id).first)
        env.mock.complete(d.id, TransportResult(statusCode: 302))
        #expect(await waitForStatus(env, d.id, .failed))
    }

    // Destination lifecycle.
    @Test func disablingPausesAndEnablingResumes() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let dest = try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://example.com/h")))
        let (note, _) = try await env.store.saveText("paused")
        try await env.store.setDestinationEnabled(dest.id, false)
        #expect(await env.coordinator.processDue() == 0)
        let d = try #require(await deliveries(env, note.id).first)
        #expect(d.status == .pending)                              // kept, not discarded
        try await env.store.setDestinationEnabled(dest.id, true)
        #expect(await env.coordinator.processDue() == 1)
    }

    @Test func editingADestinationDoesNotRedirectPendingDeliveries() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        var dest = try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://old.example.com/h")))
        let (note, _) = try await env.store.saveText("stay")
        dest.config.urlString = "https://new.example.com/h"
        dest = try await env.store.saveDestination(dest)
        #expect(dest.revision == 2)
        _ = await env.coordinator.processDue()
        let d = try #require(await deliveries(env, note.id).first)
        #expect(d.destinationRevision == 1)
        #expect(env.mock.started.first?.request.url?.host == "old.example.com")
    }

    @Test func removingADestinationCancelsItsDeliveriesButKeepsCaptures() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let dest = try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://example.com/h")))
        let (note, _) = try await env.store.saveText("keep me")
        await env.service.removeDestination(dest.id)
        let d = try #require(await deliveries(env, note.id).first)
        #expect(d.status == .cancelled); #expect(d.lastError == "Destination was removed")
        #expect(await env.coordinator.processDue() == 0)
        #expect(try await env.store.capture(note.id)?.text == "keep me")
    }

    @Test func deletingACaptureMidUploadCancelsTheUpload() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.addWebhook()
        let voice = try await env.makeVoice()
        #expect(await waitForUploads(env, 1))
        let d = try #require(await deliveries(env, voice.id).first)
        await env.service.deleteCapture(voice.id)
        #expect(env.mock.cancelledTasks.count == 1)
        env.mock.complete(d.id, TransportResult(statusCode: 200))        // late completion for a deleted capture
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await env.store.capture(voice.id) == nil)
        #expect(try await env.store.delivery(d.id) == nil)
    }

    @Test func missingAudioFileFailsClearlyWithoutCrashing() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://example.com/h")))
        let voice = try await env.makeVoice()                       // kicks; wait for it to settle first
        _ = await waitForUploads(env, 1)
        let d = try #require(await deliveries(env, voice.id).first)
        env.mock.complete(d.id, TransportResult(statusCode: 500))
        #expect(await waitForStatus(env, d.id, .retryScheduled))
        env.files.deleteAudio(try #require(voice.audioRelativePath))   // file disappears before the retry
        env.clock.advance(3600); _ = await env.coordinator.processDue()
        #expect(await waitForStatus(env, d.id, .failed))
        #expect(try await env.store.delivery(d.id)?.lastError == "The local audio file is missing.")
        #expect(try await env.store.capture(voice.id)?.state == .fileMissing)
    }

    @Test func manualDeliverQueuesForDestinationsThatMissedTheCapture() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let note = try await env.service.saveText("before any destination")
        #expect(try await env.store.deliveries(forCapture: note.id).isEmpty)
        try await env.addWebhook()
        #expect(await env.service.deliverNow(captureID: note.id) == 1)
        #expect(await env.service.deliverNow(captureID: note.id) == 0)    // not twice
    }

    @Test func automaticDeliveryOffStillQueuesAndManualSyncStillWorks() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        await env.coordinator.setAutomaticProcessing(false)
        try await env.addWebhook()
        let note = try await env.service.saveText("manual only")
        try await Task.sleep(for: .milliseconds(150))
        #expect(env.mock.started.isEmpty)                                   // nothing sent automatically
        #expect(try await env.store.deliveries(forCapture: note.id).first?.status == .pending)
        #expect(await env.service.syncPending().started == 1)               // explicit sync works
    }

    @Test func syncReportsStartedNotDelivered() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://example.com/h")))
        _ = try await env.store.saveText("a"); _ = try await env.store.saveText("b")
        let r = await env.service.syncPending()
        #expect(r.pendingBefore == 2); #expect(r.started == 2)
        #expect(try await env.store.counts().delivered == 0)             // started != delivered
    }

    @Test func testConnectionPayloadIsLabelledAndLeaksNothing() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let server = try LocalServer(script: [(401, [:])]); try await server.start(); defer { server.stop() }
        let dest = Destination(name: "T", config: DestinationConfig(urlString: server.url, auth: .bearer))
        let result = await WebhookTester.run(destination: dest, secrets: DestinationSecrets(bearerToken: "TOP-SECRET"), files: env.files)
        #expect(!result.succeeded); #expect(result.summary.contains("401"))
        #expect(!result.summary.contains("TOP-SECRET")); #expect(!result.summary.contains("127.0.0.1"))
        let req = try #require(server.requests.first)
        #expect(req.headers["x-capture-test"] == "true"); #expect(req.headers["authorization"] == "Bearer TOP-SECRET")
    }
}

@Suite("End to end over real HTTP (localhost)")
struct LocalServerTests {
    @Test func multipartVoiceNoteRetriesAgainstRealServerWithIdenticalBody() async throws {
        let server = try LocalServer(script: [(503, ["Retry-After": "1"]), (200, [:])])
        try await server.start(); defer { server.stop() }
        let env = try TestEnv(transport: ForegroundTransport()); defer { env.cleanup() }
        try await env.addWebhook(url: server.url, configure: { $0.auth = .basic; $0.basicUsername = "me"; $0.headers = [HeaderEntry(name: "X-Tenant", value: "acme")] },
                                 secrets: DestinationSecrets(basicPassword: "pw"))
        let voice = try await env.makeVoice(seconds: 2)
        let audio = try Data(contentsOf: env.files.url(forRelativePath: try #require(voice.audioRelativePath)))

        #expect(await waitUntil { server.requests.count == 1 })
        let d = try #require(await deliveries(env, voice.id).first)
        #expect(await waitForStatus(env, d.id, .retryScheduled))
        env.clock.advance(3600); _ = await env.coordinator.processDue()
        #expect(await waitForStatus(env, d.id, .delivered))

        #expect(server.requests.count == 2)
        let (r1, r2) = (server.requests[0], server.requests[1])
        #expect(r1.method == "POST")
        #expect(r1.headers["idempotency-key"] == d.idempotencyKey); #expect(r1.headers["idempotency-key"] == r2.headers["idempotency-key"])
        #expect(r1.headers["authorization"] == "Basic " + Data("me:pw".utf8).base64EncodedString())
        #expect(r1.headers["x-tenant"] == "acme")
        #expect(r1.headers["content-type"]?.hasPrefix("multipart/form-data") == true)
        #expect(r1.body.range(of: audio) != nil)
        #expect(r1.body == r2.body)                                     // identical payload on retry
    }

    @Test func rawAndBase64Formats() async throws {
        let server = try LocalServer(); try await server.start(); defer { server.stop() }
        let env = try TestEnv(transport: ForegroundTransport()); defer { env.cleanup() }
        try await env.addWebhook("raw", url: server.url, configure: { $0.voiceFormat = .rawM4A; $0.method = .put })
        let voice = try await env.makeVoice()
        let audio = try Data(contentsOf: env.files.url(forRelativePath: try #require(voice.audioRelativePath)))
        #expect(await waitUntil { server.requests.count == 1 })
        let r = server.requests[0]
        #expect(r.method == "PUT"); #expect(r.body == audio); #expect(r.headers["content-type"] == "audio/mp4")
        #expect(r.headers["x-capture-id"] == voice.id.uuidString.lowercased())
    }

    @Test func textNoteInEachFormat() async throws {
        for (format, type) in [(TextFormat.json, "application/json"), (.markdown, "text/markdown; charset=utf-8"), (.plain, "text/plain; charset=utf-8")] {
            let server = try LocalServer(); try await server.start()
            let env = try TestEnv(transport: ForegroundTransport())
            try await env.addWebhook(url: server.url, configure: { $0.textFormat = format })
            let note = try await env.service.saveText("Thought – ✓")
            #expect(await waitUntil { server.requests.count == 1 })
            #expect(server.requests[0].headers["content-type"] == type)
            #expect(String(decoding: server.requests[0].body, as: UTF8.self).contains("Thought – ✓"))
            let d = try #require(await deliveries(env, note.id).first)
            #expect(await waitForStatus(env, d.id, .delivered))
            server.stop(); env.cleanup()
        }
    }
}

@Suite("Folder destinations")
struct FolderTests {
    func folderDestination(_ env: TestEnv) async throws -> Destination {
        try await env.service.saveDestination(Destination(name: "Folder", config: DestinationConfig(kind: .folder, textFormat: .markdown, folderBookmark: Data([1]), folderName: "Inbox")), secrets: .init())
    }
    @Test func writesAudioWithSidecarAndText() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await folderDestination(env)
        let voice = try await env.makeVoice()
        let note = try await env.service.saveText("to a folder")
        let v = try #require(await deliveries(env, voice.id).first), n = try #require(await deliveries(env, note.id).first)
        #expect(await waitForStatus(env, v.id, .delivered)); #expect(await waitForStatus(env, n.id, .delivered))
        let names = try FileManager.default.contentsOfDirectory(atPath: env.folderRoot.path).sorted()
        #expect(names.filter { $0.hasSuffix(".m4a") }.count == 1); #expect(names.filter { $0.hasSuffix(".json") }.count == 1); #expect(names.filter { $0.hasSuffix(".md") }.count == 1)
        let sidecar = try #require(names.first { $0.hasSuffix(".json") })
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: env.folderRoot.appendingPathComponent(sidecar))) as? [String: Any]
        #expect(meta?["filename"] as? String == sidecar.replacingOccurrences(of: ".json", with: ".m4a"))
    }
    @Test func revokedFolderKeepsCaptureAndFailsRecoverably() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await folderDestination(env)
        try FileManager.default.removeItem(at: env.folderRoot)         // access revoked / provider gone
        let note = try await env.service.saveText("still safe")
        let n = try #require(await deliveries(env, note.id).first)
        #expect(await waitForStatus(env, n.id, .failed))
        #expect(try await env.store.delivery(n.id)?.lastError?.contains("unavailable") == true)
        #expect(try await env.store.capture(note.id)?.text == "still safe")
        try FileManager.default.createDirectory(at: env.folderRoot, withIntermediateDirectories: true)   // user restores access
        #expect(await env.coordinator.retryDelivery(n.id) == .queued)
        #expect(await waitForStatus(env, n.id, .delivered))
    }
    @Test func redeliveryOverwritesInsteadOfDuplicating() throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let c = CaptureSnapshot(id: UUID(), kind: .text, state: .saved, createdAt: Date(), modifiedAt: Date(), text: "x", audioRelativePath: nil,
                                durationSeconds: 0, audioByteCount: 0, mimeType: nil, deliveriesEnqueuedAt: nil)
        let config = DestinationConfig(kind: .folder, folderBookmark: Data([1]))
        for _ in 0..<3 { try FolderDelivery.deliver(capture: c, config: config, files: env.files, access: DirectFolderAccess(env.folderRoot)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.folderRoot.path).count == 1)
    }
}

@Suite("Auto-cleanup of delivered captures")
struct AutoCleanupTests {
    private let day: TimeInterval = 86_400

    @Test func deletesOldCapturesDeliveredToAtLeastOneDestinationAndKeepsTheRest() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let a = try await env.addWebhook("A", url: "https://example.com/a")
        let b = try await env.addWebhook("B", url: "https://example.com/b")

        // Delivered to A, failed on B: qualifies (one success is enough).
        let partial = try await env.service.saveText("delivered to one")
        // Delivered nowhere (failed on both): must be kept.
        let undelivered = try await env.service.saveText("never delivered")
        #expect(await waitForUploads(env, 4))

        func delivery(_ capture: UUID, _ dest: Destination) async throws -> DeliverySnapshot {
            try #require(await deliveries(env, capture).first { $0.destinationID == dest.id })
        }
        env.mock.complete(try await delivery(partial.id, a).id, TransportResult(statusCode: 200))
        env.mock.complete(try await delivery(partial.id, b).id, TransportResult(statusCode: 400))
        env.mock.complete(try await delivery(undelivered.id, a).id, TransportResult(statusCode: 400))
        env.mock.complete(try await delivery(undelivered.id, b).id, TransportResult(statusCode: 400))
        #expect(await waitForStatus(env, try await delivery(partial.id, a).id, .delivered))
        #expect(await waitForStatus(env, try await delivery(undelivered.id, b).id, .failed))

        // Nothing is old enough yet.
        #expect(await env.service.deleteDeliveredCaptures(olderThanDays: 30, now: Date().addingTimeInterval(29 * day)) == 0)
        #expect(try await env.store.capture(partial.id) != nil)

        // After 31 days only the delivered one goes.
        #expect(await env.service.deleteDeliveredCaptures(olderThanDays: 30, now: Date().addingTimeInterval(31 * day)) == 1)
        #expect(try await env.store.capture(partial.id) == nil)
        #expect(try await env.store.capture(undelivered.id) != nil)
    }

    @Test func deletesAudioFileAndNeverTouchesDraftsOrUndeliveredVoice() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let hook = try await env.addWebhook()
        let voice = try await env.makeVoice()
        #expect(await waitForUploads(env, 1))
        let path = try #require(voice.audioRelativePath)
        let draftID = try await env.store.saveDraft("unfinished", id: nil)

        env.mock.complete(try #require(await deliveries(env, voice.id).first { $0.destinationID == hook.id }).id, TransportResult(statusCode: 200))
        #expect(await waitUntil { (try? await env.store.counts())?.delivered == 1 })

        #expect(await env.service.deleteDeliveredCaptures(olderThanDays: 30, now: Date().addingTimeInterval(60 * day)) == 1)
        #expect(!env.files.fileExists(path))
        #expect(try await env.store.draft()?.id == draftID)
    }
}
