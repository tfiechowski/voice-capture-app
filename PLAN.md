# Capture: implementation plan and status

Status legend: ✅ done and verified here · 🟡 written, **not verifiable in this environment** · ⬜ not done

## Environment findings (shape of the plan)

| Finding | Consequence |
|---|---|
| Only Command Line Tools: **no Xcode, no iOS SDK, no simulator, no `xcodebuild`** (Swift 6.0.3, macOS 15.2 SDK) | The iOS app target cannot be built or run here. |
| `@Model` / SwiftData macro plugin ships only with Xcode | Persistence uses **programmatic Core Data** instead (the brief allows "another justified native mechanism"). Same SQLite engine, and it can be tested headlessly. |
| XCTest is absent; Swift Testing is present | Tests use Swift Testing (`swift test`). |

**Resulting split.** Everything reliability-critical lives in a Swift package, `CaptureKit`, which builds and is tested on macOS. The iOS app (`App/Capture`) is a thin SwiftUI/AVFoundation/App Intents layer over it. The Xcode project is generated from `project.yml` with XcodeGen.

## Decisions

- **Persistence**: Core Data (programmatic model) in one serialized context; callers only see `Sendable` snapshots. Audio is always a file.
- **Transport seam**: `UploadTransport` protocol (production: `BackgroundUploader`; tests: scripted mock and a foreground URLSession against a real local HTTP server). This is the one abstraction added purely for testability.
- **State machine**: `DeliveryStatus.canTransition`, enforced inside `CaptureStore.transition` with an `expectedFrom` guard; that guarded `pending → preparing` transition is the dedup lock.
- **Routing**: `AppCoordinator` stores a pending request and consumes it once the scene is active. No delays, no NotificationCenter routing.
- **Destination edits**: queued deliveries keep a frozen config snapshot; disabling pauses; removing cancels; manual retry re-snapshots the current config.
- **Crash-safety**: capture row is written *before* the first audio byte; "saved + deliveries" is one transaction; startup reconciliation repairs everything else.

## Phases

### Phase 1: Local capture
- ✅ Models, store, file layout, drafts, history snapshots (`CaptureKit`)
- 🟡 `RecordingService` (AVAudioRecorder, interruptions, route changes, metering), `PlaybackService`
- 🟡 Home, recording screen, text editor with autosaved drafts, history/detail

### Phase 2: System integration
- 🟡 App Intents: Record Voice Note, Write Thought, Save Text Note, Sync Pending Notes; `AppShortcutsProvider`
- 🟡 `AppCoordinator` routing; cold/warm launch handling via `scenePhase` `initial: true`

### Phase 3: Delivery
- ✅ Webhook payload builder (text: plain/markdown/JSON; voice: multipart/raw/JSON-Base64), streaming multipart
- ✅ Retry policy, outcome classifier, idempotency keys, coordinator, reconciliation
- ✅ `WebhookTester` (Test Connection)
- 🟡 `BackgroundUploader` (background `URLSession`): compiles, but real background behaviour needs a device
- 🟡 `BGAppRefreshTask` retry hook

### Phase 4: Export and usability
- ✅ Folder destination (`FolderDelivery`, bookmarks, coordinated writes, sidecar JSON)
- 🟡 Share sheet, diagnostics, settings, destination editor, accessibility labels

### Phase 5: Verification
- ✅ 79 automated tests (unit + integration + recovery + real-HTTP); stable over repeated runs
- ✅ Sample receiver verified against Swift-built multipart payloads (independent MIME parser)
- ✅ App sources typechecked on macOS against the real `CaptureKit` (iOS-only symbols shimmed); only iOS-only availability errors remain
- ⬜ iOS build, simulator run, device testing: see `docs/DEVICE_TEST_CHECKLIST.md`

## Out of scope (not built)
Transcription, summarization, chat, search, tags/folders, accounts, payments, sync, watch/macOS apps, S3/WebDAV/GitHub, widgets.
(WidgetKit is listed as *optional* in the brief; deliberately skipped to keep the MVP small.)
