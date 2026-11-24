# Architecture

## Ownership: who owns which long-lived process

| Concern | Owner | Notes |
|---|---|---|
| Microphone, `AVAudioSession`, recorder | `RecordingService` (`@MainActor @Observable`) | One recording at a time; `start()` is idempotent. Views call it and observe it. |
| Playback | `PlaybackService` | One player. |
| Database writes | `CaptureStore` | Single serialized Core Data context; returns `Sendable` snapshots. |
| Files (audio, outbox) | `FileStore` | Layout and file protection in one place. |
| Delivery lifecycle | `DeliveryCoordinator` (actor) | Starts uploads, interprets results, schedules retries, reconciles. |
| System uploads | `BackgroundUploader` | Background `URLSession`; implements `UploadTransport`. |
| Credentials | `KeychainCredentialStore` | One Keychain item per destination. |
| Navigation requests | `AppCoordinator` | State, not events. |
| Composition | `AppDependencies.shared` | Created once; reachable from intents and the app delegate. |

SwiftUI views own **none** of these. They hold `@State` for transient UI only.

```
 Views ──commands──▶ CaptureService / RecordingService / AppCoordinator
   ▲                         │
   └── LibraryModel ◀── store change notification (refresh only)
                             ▼
                       CaptureStore ◀──── DeliveryCoordinator ◀──events── UploadTransport
                             │                    │                         (BackgroundUploader)
                          FileStore         WebhookPayloadBuilder / FolderDelivery
```

## Capture lifecycle and crash safety

File creation and a database write cannot be one transaction, so the order is chosen so every crash point is recoverable:

1. **Start recording**: insert `Capture(state: .recording)` *first*, then create the audio file. A crash leaves a row pointing at a (possibly partial) file.
2. **Stop**: finalize the file, probe duration, then in **one transaction** set `state = .saved` *and* create one `Delivery` per eligible destination.
3. **Launch** (`DeliveryCoordinator.reconcile`):
   - `recording` rows: file empty → nothing to recover, row removed. File readable → `recovered` + queued. File unreadable → `damaged`, **file kept**, visible and shareable, never auto-sent.
   - audio files with no row → imported (`recovered`/`damaged`).
   - voice captures whose file is gone → `fileMissing`; their open deliveries → `failed` with a clear reason.
   - saved captures with no deliveries recorded (`deliveriesEnqueuedAt == nil`) → queued.
   - `preparing` → `pending`; `uploading` with no live system task → `retryScheduled` (+20 s grace so a buffered completion wins); live task → reattached.
   - system tasks with no matching in-flight delivery → cancelled.
   - outbox payloads with no active upload → deleted (they are regenerable). **Audio and captures are never deleted by reconciliation.**

> Limitation: an M4A that was never finalized (crash/kill mid-recording) usually lacks its `moov` atom and cannot be decoded. It is kept and exportable, but not playable or auto-delivered. Fully recoverable recording would need a crash-tolerant container (e.g. record to CAF and convert); see "Next steps" in the README.

## Delivery state machine

```
pending ─▶ preparing ─▶ uploading ─▶ delivered
              │            │  ▲
              │            ▼  │
              └──────▶ retryScheduled ──▶ (preparing | uploading)
 uploading / preparing ─▶ failed ─▶ (manual retry) ─▶ pending
 any non-terminal ─▶ cancelled        delivered, cancelled: terminal
```

- Every transition goes through `CaptureStore.transition(_:to:expectedFrom:patch:)`, which validates the edge. A `nil` result means "someone else already handled it", which is what makes duplicate/late/concurrent events harmless.
- `pending → preparing` with `expectedFrom: [.pending, .retryScheduled]` is the cross-caller lock: ten concurrent `processDue()` calls start exactly one upload (tested).
- Extra edges beyond the brief's sketch: `preparing/uploading → pending` (crash recovery), `retryScheduled → delivered` (late success from a task we had given up on), and `cancelled` (capture deleted / destination removed).

## Retries

- Success = HTTP 2xx only. 3xx/1xx are failures (redirects are followed by URLSession first).
- Transient (retry with backoff): network errors, timeouts, 408, 429, 5xx. `Retry-After` (seconds or HTTP date) is honoured and clamped to 24 h.
- Permanent (stop, show reason, allow manual retry): 401/403 (credentials), 404/410 and TLS/URL errors (configuration), other 4xx.
- Backoff: `min(3600, 30·2^(n-1))`, "equal jitter" (half fixed, half random), 10 attempts, then `failed` ("Gave up…"). Never zero, never a tight loop.
- The delivery ID is the `Idempotency-Key`; it never changes across automatic or manual retries. Multipart boundaries are derived from the delivery ID so a retried body is byte-identical.
- Semantics are **at-least-once**. Exactly-once *processing* needs the receiver to de-duplicate on `Idempotency-Key`.

## Destination configuration changes

| Action | Effect on unfinished deliveries |
|---|---|
| Edit | Unchanged: they keep the config snapshot taken at queue time (never silently redirected). Failed ones use the new config when the user taps Retry. |
| Disable | Paused (stay `pending`/`retryScheduled`, not sent); resume on re-enable. |
| Remove | Cancelled with reason "Destination was removed"; credentials deleted; captures untouched. |

## Storage, protection and backup

| Data | Location | Protection | Backed up |
|---|---|---|---|
| Audio | `Application Support/Capture/Audio/<uuid>.m4a` | Complete-until-first-unlock | Yes (iCloud/iTunes backup) |
| Metadata, text, deliveries | `Capture.sqlite` | Complete-until-first-unlock | Yes |
| Upload payloads | `Outbox/<delivery-uuid>/` | Complete-until-first-unlock | No (excluded) |
| Credentials | Keychain, `AfterFirstUnlockThisDeviceOnly` | n/a | Not migrated to other devices |

"Until first unlock" is deliberate: `.complete` would stop recording started on a locked device and background uploads that run while locked.

## Intent routing

`AppCoordinator.submit(_:)` stores a `pending` request and calls `drain()`. `drain()` acts only when the scene is active (`scenePhase`, observed with `initial: true`) and consumes the request exactly once.

- *Cold launch from a Shortcut*: intent's `perform()` runs → request stored → scene becomes active → recording screen presented and `start()` called.
- *Already running/foreground*: same path, immediate.
- *Already recording*: `start()` is a no-op; the recording screen is shown.
- *Write Thought during a recording*: shows the recording instead; never abandons a live recording.
- *Mic permission not granted*: `start()` awaits the permission prompt, then starts automatically.
- *Locked device*: iOS decides; `openAppWhenRun` intents ask the user to unlock first.

## Adding a destination type

1. `DestinationKind`: add a case; add its settings to `DestinationConfig` (non-secret) and `DestinationSecrets` (secret).
2. `DestinationValidator.issues(for:)`: validation.
3. Executor: add a `beginX` next to `beginWebhook`/`beginFolder` in `DeliveryCoordinator`: produce a `DeliveryOutcome` (reuse `OutcomeClassifier` for HTTP-like results).
4. `DestinationEditorView`: a form section.
5. Tests: add to `IntegrationTests` using the mock transport. Recording, editing and the state machine do not change.
