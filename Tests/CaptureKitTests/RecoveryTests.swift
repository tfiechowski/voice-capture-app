import Foundation
import Testing
@testable import CaptureKit

@Suite("Startup reconciliation and crash recovery")
struct RecoveryTests {
    func hook(_ env: TestEnv) async throws -> Destination {
        try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://example.com/h")))
    }

    // Scenario F: the app dies mid-recording; the audio is readable.
    @Test func interruptedReadableRecordingIsRecoveredAndQueued() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let (id, url) = try await env.service.beginRecording()       // row exists before any audio
        try writeSilentM4A(to: url, seconds: 1.5)                    // …process is killed here: no finishRecording
        let report = await env.coordinator.reconcile()
        #expect(report.recoveredRecordings == 1)
        let c = try #require(try await env.store.capture(id))
        #expect(c.state == .recovered); #expect(c.durationSeconds > 1); #expect(c.audioByteCount > 0)
        #expect(try await env.store.deliveries(forCapture: id).count == 1)
        #expect(await env.coordinator.reconcile().recoveredRecordings == 0)   // idempotent
        #expect(try await env.store.deliveries(forCapture: id).count == 1)    // no duplicate deliveries
    }

    @Test func interruptedUnreadableRecordingIsKeptNotDeleted() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let (id, url) = try await env.service.beginRecording()
        try Data(repeating: 7, count: 8192).write(to: url)           // an M4A whose moov atom was never written
        let report = await env.coordinator.reconcile()
        #expect(report.damagedRecordings == 1)
        #expect(try await env.store.capture(id)?.state == .damaged)
        #expect(FileManager.default.fileExists(atPath: url.path))     // user content is preserved
        #expect(try await env.store.deliveries(forCapture: id).isEmpty)  // but never sent as if it were fine
        #expect(try await env.store.recentCaptures().contains { $0.id == id })   // and visible, so it can be exported
    }

    @Test func emptyRecordingRowIsDiscardedBecauseNothingWasCaptured() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let (id, _) = try await env.service.beginRecording()
        #expect(await env.coordinator.reconcile().discardedEmptyRecordings == 1)
        #expect(try await env.store.capture(id) == nil)
    }

    @Test func activeRecordingIsNotTouched() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let (id, url) = try await env.service.beginRecording()
        try Data(repeating: 1, count: 100).write(to: url)
        let report = await env.coordinator.reconcile(activeRecordingIDs: [id])
        #expect(report == ReconcileReport())
        #expect(try await env.store.capture(id)?.state == .recording)
    }

    @Test func orphanAudioFileWithoutARowIsImported() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let id = UUID()
        try writeSilentM4A(to: env.files.url(forRelativePath: env.files.relativeAudioPath(for: id)), seconds: 1)
        let report = await env.coordinator.reconcile()
        #expect(report.importedOrphanFiles == 1)
        #expect(try await env.store.capture(id)?.state == .recovered)
        #expect(try await env.store.deliveries(forCapture: id).count == 1)
    }

    @Test func captureWhoseAudioFileVanishedIsFlaggedAndItsDeliveriesFail() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let (voice, _) = try await env.store.finalizeRecording(id: try await { () async throws -> UUID in
            let (id, url) = try await env.service.beginRecording(); try writeSilentM4A(to: url, seconds: 1); return id }(),
                                                               duration: 1, byteCount: 10)
        let path = try #require(voice.audioRelativePath)
        _ = try await env.store.enqueueDeliveries(for: voice.id, manual: false)
        env.files.deleteAudio(path)
        let report = await env.coordinator.reconcile()
        #expect(report.capturesMarkedMissingFile == 1)
        #expect(try await env.store.capture(voice.id)?.state == .fileMissing)
        let d = try #require(try await env.store.deliveries(forCapture: voice.id).first)
        #expect(d.status == .failed); #expect(d.lastError == "The local audio file is missing")
    }

    @Test func capturedButNeverQueuedIsQueuedOnRelaunch() async throws {
        // Crash window between "capture row written" and "deliveries created".
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let id = UUID()
        let path = env.files.relativeAudioPath(for: id)
        try writeSilentM4A(to: env.files.url(forRelativePath: path), seconds: 1)
        _ = try await env.store.insertRecoveredVoice(id: id, relativePath: path, createdAt: Date(), duration: 1, byteCount: 100, state: .saved)
        #expect(try await env.store.capture(id)?.deliveriesEnqueuedAt == nil)
        #expect(await env.coordinator.reconcile().deliveriesEnqueuedForUnqueuedCaptures == 1)
        #expect(await env.coordinator.reconcile().deliveriesEnqueuedForUnqueuedCaptures == 0)
        #expect(try await env.store.deliveries(forCapture: id).count == 1)
    }

    @Test func deliveryStuckInPreparingIsResetToPending() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let (note, ds) = try await env.store.saveText("x")
        _ = try await env.store.transition(ds[0].id, to: .preparing)
        #expect(await env.coordinator.reconcile().preparingReset == 1)
        #expect(try await env.store.delivery(ds[0].id)?.status == .pending)
        _ = note
    }

    @Test func uploadWithNoSystemTaskIsRequeuedWithoutLosingAnything() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let (_, ds) = try await env.store.saveText("x")
        _ = try await env.store.transition(ds[0].id, to: .preparing)
        _ = try await env.store.transition(ds[0].id, to: .uploading, patch: { var p = DeliveryPatch(); p.incrementAttempt = true; p.taskIdentifier = 42; return p }())
        let report = await env.coordinator.reconcile()                // transport reports no live tasks
        #expect(report.lostUploadsRequeued == 1)
        let d = try #require(try await env.store.delivery(ds[0].id))
        #expect(d.status == .retryScheduled); #expect(d.attemptCount == 1); #expect(d.taskIdentifier == nil)
        #expect(d.nextAttemptAt! > env.clock.now)
    }

    @Test func completionThatArrivesAfterRequeueStillWinsAndNoResendOccurs() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let (_, ds) = try await env.store.saveText("x")
        _ = try await env.store.transition(ds[0].id, to: .preparing)
        _ = try await env.store.transition(ds[0].id, to: .uploading)
        env.mock.complete(ds[0].id, TransportResult(statusCode: 200)) // completion buffered while the app was not running
        await env.coordinator.start()                                 // relaunch: events are consumed, then state is reconciled
        #expect(await waitUntil { (try? await env.store.delivery(ds[0].id))?.status == .delivered })
        env.clock.advance(60)
        #expect(await env.coordinator.processDue() == 0)
        #expect(env.mock.started.isEmpty)
    }

    @Test func liveBackgroundUploadIsReattachedNotRestarted() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        _ = try await hook(env)
        let (_, ds) = try await env.store.saveText("x")
        _ = try await env.store.transition(ds[0].id, to: .preparing)
        _ = try await env.store.transition(ds[0].id, to: .uploading)
        env.mock.seedLive(ActiveUpload(deliveryID: ds[0].id, taskIdentifier: 77))
        let report = await env.coordinator.reconcile()
        #expect(report.liveUploadsReattached == 1)
        let d = try #require(try await env.store.delivery(ds[0].id))
        #expect(d.status == .uploading); #expect(d.taskIdentifier == 77)
        env.clock.advance(3600)
        #expect(await env.coordinator.processDue() == 0)
        #expect(env.mock.started.isEmpty)
    }

    @Test func systemTasksWithoutMatchingDeliveriesAreCancelled() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        env.mock.seedLive(ActiveUpload(deliveryID: UUID(), taskIdentifier: 901))   // delivery row never existed / was deleted
        env.mock.seedLive(ActiveUpload(deliveryID: nil, taskIdentifier: 902))
        #expect(await env.coordinator.reconcile().orphanTasksCancelled == 2)
        #expect(Set(env.mock.cancelledTasks) == [901, 902])
    }

    @Test func staleOutboxPayloadsAreRemovedButAudioNeverIs() async throws {
        let env = try TestEnv(); defer { env.cleanup() }
        let stale = try env.files.makeOutboxDirectory(for: UUID())
        try Data([1]).write(to: stale.appendingPathComponent("payload.multipart"))
        let (_, url) = try await env.service.beginRecording(); try writeSilentM4A(to: url, seconds: 1)
        let report = await env.coordinator.reconcile()
        #expect(report.staleOutboxesRemoved == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func fullRelaunchResumesPendingWorkFromDisk() async throws {
        // Scenario B: captured offline, app closed, reopened later.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("capture-b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = FileStore(root: root).databaseURL
        var voiceID: UUID!, textID: UUID!
        do {
            let env = try TestEnv(storeURL: dbURL, root: root)
            _ = try await env.store.saveDestination(Destination(name: "H", config: DestinationConfig(urlString: "https://example.com/h")))
            voiceID = try await env.makeVoice().id
            textID = (try await env.store.saveText("offline note")).0.id
            try await Task.sleep(for: .milliseconds(200))
        }
        let env2 = try TestEnv(storeURL: dbURL, root: root)
        await env2.coordinator.start()
        #expect(try await env2.store.capture(voiceID)?.state == .saved)
        #expect(try await env2.store.capture(textID)?.text == "offline note")
        // The first process had already started these uploads; their tasks are gone, so they were requeued with a short grace delay.
        env2.clock.advance(30)
        _ = await env2.coordinator.processDue()
        #expect(await waitUntil { env2.mock.started.count == 2 })
        #expect(Set(env2.mock.started.map(\.deliveryID)).count == 2)
        try await Task.sleep(for: .milliseconds(100))
    }
}

@Suite("Credentials")
struct CredentialTests {
    @Test func inMemoryRoundTrip() throws {
        let store = InMemoryCredentialStore(); let id = UUID()
        try store.save(DestinationSecrets(bearerToken: "t", headerValues: [UUID(): "v"]), for: id)
        #expect(try store.secrets(for: id).bearerToken == "t")
        try store.delete(destinationID: id)
        #expect(try store.secrets(for: id) == DestinationSecrets())
    }
    @Test func keychainRoundTrip() throws {
        let store = KeychainCredentialStore(service: "app.capture.tests.\(UUID().uuidString)"); let id = UUID()
        do { try store.save(DestinationSecrets(bearerToken: "kc"), for: id) }
        catch { Issue.record("Keychain unavailable in this test host (\(error)); verify on device."); return }
        #expect(try store.secrets(for: id).bearerToken == "kc")
        try store.delete(destinationID: id)
        #expect(try store.secrets(for: id).bearerToken == nil)
    }
}
