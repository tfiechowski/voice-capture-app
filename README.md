# Capture

A small, native iOS app for capturing voice notes and written thoughts with minimal friction and delivering them to destinations you configure: HTTP webhooks first, or a folder in Files/iCloud Drive. It is a capture inbox, not a notes app: no accounts, no backend, no analytics, no AI.

## Why this exists: privacy first
Capture was built out of a privacy concern: I don't want random third-party apps processing my audio and text notes. So the app is designed around one rule: **your content is yours, and it only goes where you send it.**

- **No third-party processing.** There is no Capture server, no cloud service, no account, no analytics, no AI/transcription service. Nothing is sent to the app's author or to anyone else.
- **Your content goes only to your destinations.** The only network traffic is delivery to the destinations you configure yourself: your own webhook (your backend, your automation, your server) or a folder in Files/iCloud Drive.
- **Easy export to your own backend.** Webhooks come first: point the app at an HTTPS endpoint you control and every voice note or thought is delivered there, with a documented payload and a runnable receiver ([`docs/WEBHOOKS.md`](docs/WEBHOOKS.md)).
- **Credentials stay on the device.** Tokens, passwords and secret headers live in the Keychain, never in the database.
- **Apple frameworks only.** No third-party libraries, SDKs, analytics or crash reporters. The only imports are Apple's own frameworks (SwiftUI, AVFoundation, Core Data, Security, Network, ...) plus this repo's `CaptureKit`, so the code in this repository is all the code that handles your content.
- **Enforced, not just promised.** A CI check ([`scripts/check-no-dependencies.sh`](scripts/check-no-dependencies.sh)) fails any change that adds a package dependency, another dependency manager, a bundled binary framework, or an import outside an allowlist of Apple frameworks. Pull requests that add dependencies won't be accepted.
- **Open source, so you can verify it.** The full source is here under the GPLv3. Read it, build it yourself, audit it. (This covers the app's code. iOS itself is Apple's, and its system-level behaviour is outside this repo.)

Captures are kept on your device only until you delete them, so a failed or offline delivery never loses anything. Deleting is always an explicit action (see [How storage and retries work](#how-storage-and-retries-work)).

> **Read this first: verification status.**
> This code was written in an environment with **no Xcode, no iOS SDK and no simulator**. The delivery, persistence, retry and recovery logic lives in a Swift package (`CaptureKit`) that **builds and is tested on macOS: 79 passing tests**. The iPhone app (SwiftUI screens, microphone, App Intents, background URLSession wiring) has **never been compiled for iOS or run**. It was typechecked against the real `CaptureKit` on macOS with iOS-only symbols stubbed. Expect to fix a few compile errors on first build, and treat every item in [`docs/DEVICE_TEST_CHECKLIST.md`](docs/DEVICE_TEST_CHECKLIST.md) as unverified.

## What it does

- **Record Voice Note**: tap, or run the Shortcut (Action Button, Siri, Back Tap). The app opens on the recording screen and starts recording on its own, from cold launch or warm. AAC/M4A, mono, speech-tuned. Pause/resume, discard-with-confirmation, background/locked recording, call and Bluetooth-disconnect handling.
- **Write Thought**: opens with the keyboard up; autosaved drafts; no title needed.
- **Local first**: every capture is saved to disk before anything touches the network. Audio is a file; metadata is SQLite (Core Data).
- **Delivery**: a persistent outbox with an explicit state machine, background `URLSession` uploads, exponential backoff with jitter, `Retry-After`, stable `Idempotency-Key`, independent per-destination state.
- **Formats**: text → plain / Markdown (+front matter) / JSON. Voice → multipart (default) / raw M4A / JSON+Base64 / M4A + JSON sidecar (folders).
- **History**: view, play, per-destination status, retry, Share Sheet, delete (with confirmation). Nothing is ever auto-deleted.

## Build and run (fork it and make it yours)

Requirements: a Mac with Xcode 16+ (iOS 18 SDK), [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an iPhone running iOS 18+ (or a simulator, noting the mic and background limits). A free Apple ID is enough.

The Xcode project is **not committed**: it is generated from `project.yml`, so none of your personal signing details ever end up in the repo.

```bash
# 1. Fork on GitHub, then clone your fork
git clone https://github.com/<you>/voice-capture-app.git
cd voice-capture-app

# 2. Install XcodeGen (once)
brew install xcodegen

# 3. Create your private signing config (git-ignored)
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

4. Edit `Config/Local.xcconfig`:
   - `DEVELOPMENT_TEAM`: your Apple Team ID (Xcode → Settings → Accounts → your team, or developer.apple.com → Membership). Leave it empty to pick the team in Xcode instead.
   - `PRODUCT_BUNDLE_IDENTIFIER`: any reverse-DNS ID unique to you, e.g. `com.yourname.capture`. The background upload session ID and the BGTask ID are derived from it automatically.

```bash
# 5. Generate the Xcode project and open it
xcodegen generate
open Capture.xcodeproj
```

6. Choose your iPhone (or a simulator) and Run. On a real device, trust your developer profile on first launch (Settings → General → VPN & Device Management).

`Config/Local.xcconfig` and `Capture.xcodeproj/` are in `.gitignore`, so `git status` stays clean and you can't commit your Team ID by accident. Re-run `xcodegen generate` after pulling changes or editing `project.yml`.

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

## License
Capture is free software, licensed under the [GNU General Public License v3.0](LICENSE). You may use, study, modify and share it; derivative works must stay open under the same license.
