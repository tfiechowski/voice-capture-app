# Capture

A small, native iOS app for capturing voice notes and written thoughts with minimal friction and delivering them to destinations you configure: HTTP webhooks first, or a folder in Files/iCloud Drive. It is a capture inbox, not a notes app: no accounts, no backend, no analytics, no AI.

> **Read this first: verification status.**
> This code was written in an environment with **no Xcode, no iOS SDK and no simulator**. The delivery, persistence, retry and recovery logic lives in a Swift package (`CaptureKit`) that **builds and is tested on macOS: 79 passing tests**. The iPhone app (SwiftUI screens, microphone, App Intents, background URLSession wiring) has **never been compiled for iOS or run**. It was typechecked against the real `CaptureKit` on macOS with iOS-only symbols stubbed. Expect to fix a few compile errors on first build, and treat every item in [`docs/DEVICE_TEST_CHECKLIST.md`](docs/DEVICE_TEST_CHECKLIST.md) as unverified.

## What it does

- **Record Voice Note**: tap, or run the Shortcut (Action Button, Siri, Back Tap). The app opens on the recording screen and starts recording on its own, from cold launch or warm. AAC/M4A, mono, speech-tuned. Pause/resume, discard-with-confirmation, background/locked recording, call and Bluetooth-disconnect handling.
- **Write Thought**: opens with the keyboard up; autosaved drafts; no title needed.
- **Local first**: every capture is saved to disk before anything touches the network. Audio is a file; metadata is SQLite (Core Data).
- **Delivery**: a persistent outbox with an explicit state machine, background `URLSession` uploads, exponential backoff with jitter, `Retry-After`, stable `Idempotency-Key`, independent per-destination state.
- **Formats**: text → plain / Markdown (+front matter) / JSON. Voice → multipart (default) / raw M4A / JSON+Base64 / M4A + JSON sidecar (folders).
- **History**: view, play, per-destination status, retry, Share Sheet, delete (with confirmation). Nothing is ever auto-deleted.

## Build and run

Requirements: Xcode 16+ (iOS 18 SDK), an iPhone running iOS 18+ (or a simulator, noting the mic and background limits).

```bash
brew install xcodegen      # only if you change project.yml
xcodegen generate          # regenerates Capture.xcodeproj (a generated copy is already included)
open Capture.xcodeproj
```

1. Select the **Capture** target → *Signing & Capabilities* → pick your Team.
2. **Change the bundle identifier** (`app.capture.Capture`) to something unique to you. The background upload session ID and the BGTask ID are derived from it automatically.
3. Choose your iPhone, Run.

Run the core tests without Xcode (macOS):
```bash
swift test        # 79 tests: state machine, retry, formatting, persistence, recovery, real-HTTP delivery
```

### Installing on a device with a free Apple account
Works, with Apple's limits: the app is signed for **7 days** and must be re-installed from Xcode afterwards; at most 3 apps and a small number of App IDs per week. No paid-only capability is required: the app uses **Background Modes (Audio, Background fetch)**, which are Info.plist settings, no special entitlements, no App Group, no iCloud, no Push. The first launch requires trusting your developer profile (Settings → General → VPN & Device Management).

### Permissions and configuration (all set in `project.yml`)
| Item | Why |
|---|---|
| `NSMicrophoneUsageDescription` | Recording. The mic is used only during an explicit recording. |
| `UIBackgroundModes`: `audio` | Keep recording with screen locked/app backgrounded. |
| `UIBackgroundModes`: `fetch` + `BGTaskSchedulerPermittedIdentifiers` | Opportunistic retry task. |
| `NSAllowsLocalNetworking` (ATS) | Plain-HTTP development endpoints on the local network only. ATS is **not** disabled globally. |
| `NSLocalNetworkUsageDescription` | Prompt text for LAN webhooks. |

## Configure a webhook
Settings → Destinations → Add → Webhook: URL (HTTPS; HTTP only for localhost / `.local` / IPs), method, authentication (bearer or basic), custom headers (any value can be flagged secret), content types accepted, text/voice formats. **Test Connection** sends a clearly marked test message and reports the HTTP status without exposing credentials. Tokens, passwords and secret header values go to the **Keychain**, never the database. Payloads, headers and a runnable receiver: [`docs/WEBHOOKS.md`](docs/WEBHOOKS.md).

## Assign Record Voice Note to the Action Button
**iPhone 15 Pro or later:** Settings → Action Button → **Shortcut** → *Choose a Shortcut* → **Capture → Record Voice Note**. Press and hold the button: the app opens recording. (Other options: say "Record a voice note in Capture" to Siri; Settings → Accessibility → Touch → Back Tap → pick the shortcut; add it to the Home Screen from the Shortcuts app.) On a locked iPhone iOS may require unlocking first; this cannot be bypassed.

## How storage and retries work
- Layout, protection and backup behaviour: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md#storage-protection-and-backup). Audio and the database are in the app container and **are included in device backups**; upload payload copies are not.
- A capture creates one delivery per enabled, matching destination, atomically with saving it. Statuses: *pending → preparing → uploading → delivered*; on a transient failure *retryScheduled*; on a permanent one *failed* (fix the destination, tap Retry).
- Delivery counts only on a 2xx response. Semantics are **at-least-once**: a retry can repeat something a server already accepted, so de-duplicate on `Idempotency-Key`. Exactly-once processing is the receiver's job.
- Captures are never deleted after delivery. Deleting is always an explicit action.

## Known iOS limitations
- Background execution is best-effort. `BGAppRefreshTask` runs when iOS decides (maybe hours later, maybe never). The reliable mechanism is the background `URLSession`, which the system runs after the app is suspended.
- **Force-quitting stops background transfers** and prevents relaunch-on-completion until you open the app again; on next launch the queue is reconciled and unfinished uploads are retried.
- Recording requires the app to start in the foreground; it can then continue locked/backgrounded. The mic can't be started silently from the background or while the device is locked.
- An M4A recording killed mid-write (force-quit, crash, battery) often can't be decoded; the file is kept and exportable but flagged *damaged*. See "Next steps".
- Folder writes depend on the Files provider; some don't allow unattended writes. Failures are surfaced and recoverable, never silent.
- Free-account builds expire after 7 days.

## Add a new destination type
See [`docs/ARCHITECTURE.md#adding-a-destination-type`](docs/ARCHITECTURE.md#adding-a-destination-type). Recording, editing and the delivery state machine are unaffected.

## Repository map
```
Package.swift            CaptureKit package (builds on iOS 18 and macOS 15)
Sources/CaptureKit/      Models · Persistence (Core Data store, FileStore) · Security (Keychain)
                         Delivery (state machine, coordinator, uploader, retry) · Formatting · Services
Tests/CaptureKitTests/   Swift Testing suites (+ scripted transport and a local HTTP server)
App/Capture/             iOS app: App · Services (recording/playback) · Features · Intents · Info.plist
project.yml              XcodeGen spec → Capture.xcodeproj
docs/                    ARCHITECTURE · WEBHOOKS (+examples/receiver.py) · DEVICE_TEST_CHECKLIST
PLAN.md                  Plan and honest status
```

## Test status
| Area | Status |
|---|---|
| State transitions, retry/backoff, error classification, idempotency, JSON/Markdown/multipart/Base64, filenames, destination filtering/validation, persistence, drafts | ✅ automated (macOS) |
| Capture → queue; webhook success; 503 retry with same key; auth failure; two destinations; relaunch; reconciliation of tasks/state; missing files; destination changes; folder delivery | ✅ automated (mock transport + real localhost HTTP) |
| Interrupted-recording recovery logic (real M4A files generated in tests) | ✅ automated |
| iOS compile, UI, microphone, App Intents, Action Button, background URLSession, BGTask, Keychain on device, file providers, accessibility | ⬜ **not verified**: see checklist |

## Next steps
1. Build in Xcode, fix any compile errors, walk the device checklist.
2. Make interrupted recordings fully recoverable: record to CAF (crash-tolerant) and convert to M4A on finalize.
3. Network-reachability hint to wake retries sooner; per-destination send history.
4. Optional WidgetKit control for one-tap recording (iOS 18 Control Center control).
