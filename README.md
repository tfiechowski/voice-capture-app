<div align="center">

<img src="assets/AppIcon-circle.png" width="128" alt="Capture app icon">

# Capture

**Voice notes and thoughts, straight to your own backend. Nobody in between.**

A small, native iOS app that captures a voice note or a written thought in one tap and delivers it to a webhook or folder you control.<br>
No accounts, no cloud, no analytics, no AI, no third-party code.

<sub>Free and open source (GPLv3) · iOS 18+ · Apple frameworks only · build it yourself from source</sub>

</div>

---

## Why

I built Capture because I don't want random third-party apps processing my audio and text notes. Most capture apps want an account, sync your content through their cloud, and send it through someone else's transcription or AI. Capture is built around one rule: **your content is yours, and it only goes where you send it.**

- 🔒 **No one in the middle.** There is no Capture server, cloud service, account, analytics or AI/transcription. Nothing is sent to the app's author or to anyone else.
- 📮 **Delivered to your own backend.** Point it at a webhook (your server, your automation) or a folder in Files/iCloud Drive, with a documented payload and a runnable receiver.
- ⚡ **One tap to capture.** Press the Action Button, ask Siri, or tap the app. It opens on the recording screen and starts recording on its own.
- 🛟 **Never loses a note.** Every capture is saved on your device before anything touches the network. Failed or offline deliveries retry automatically, and nothing is deleted automatically unless you turn on auto-cleanup, which only ever removes captures that were already delivered.
- 🔑 **Credentials stay on the device.** Tokens, passwords and secret headers live in the Keychain, never in the database.
- 🪶 **Bare bones, and checked.** Apple frameworks only. No third-party libraries, SDKs or crash reporters, and a CI check fails any change that adds one.

## What it does

- **Record Voice Note**: tap, or run the Shortcut (Action Button, Siri, Back Tap). AAC/M4A, mono, speech-tuned. Pause/resume, locked-screen and background recording, call and Bluetooth-disconnect handling.
- **Write Thought**: opens with the keyboard up, drafts are autosaved, no title needed.
- **Deliver anywhere you choose**: HTTP webhooks (bearer or basic auth, custom headers, any value can be flagged secret) or a folder. Each destination has its own status and retry.
- **Formats**: text as plain, Markdown (with front matter) or JSON. Voice as multipart (default), raw M4A, JSON + Base64, or M4A + JSON sidecar for folders.
- **History**: view, play, see per-destination status, retry, share, delete (with confirmation).

## Get started

Capture isn't on the App Store, so you build it yourself. That's the point: you can read every line that touches your content before it runs on your phone.

You need a Mac with Xcode 16+ (iOS 18 SDK), [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an iPhone running iOS 18+. A free Apple ID is enough.

```bash
git clone https://github.com/<you>/voice-capture-app.git   # or your fork
cd voice-capture-app
brew install xcodegen                                      # once
cp Config/Local.xcconfig.example Config/Local.xcconfig     # your private signing config (git-ignored)
```

Edit `Config/Local.xcconfig`:
- `DEVELOPMENT_TEAM`: your Apple Team ID (Xcode → Settings → Accounts, or developer.apple.com → Membership). Leave it empty to pick the team in Xcode instead.
- `PRODUCT_BUNDLE_IDENTIFIER`: any reverse-DNS ID unique to you, e.g. `com.yourname.capture`.

```bash
xcodegen generate
open Capture.xcodeproj
```

Choose your iPhone and Run. On first launch, trust your developer profile (Settings → General → VPN & Device Management).

The Xcode project isn't committed: it's generated from `project.yml`, and `Config/Local.xcconfig` is git-ignored, so you can't commit your Team ID by accident. Re-run `xcodegen generate` after pulling changes.

> [!NOTE]
> **Free Apple account:** builds are signed for 7 days and must be re-installed from Xcode afterwards. Apple also limits you to 3 apps and a few App IDs per week. No paid-only capability is required.

## Use it

### Send notes to your webhook
Settings → Destinations → Add → Webhook. Enter the URL (HTTPS; plain HTTP only for localhost, `.local` and IPs), method, authentication, headers and formats. **Test Connection** sends a clearly marked test message and reports the HTTP status without exposing credentials. Payloads, headers and a runnable receiver: [`docs/WEBHOOKS.md`](docs/WEBHOOKS.md).

### Record with the Action Button
**iPhone 15 Pro or later:** Settings → Action Button → **Shortcut** → *Choose a Shortcut* → **Capture → Record Voice Note**. Press and hold to start recording.

Other ways: say "Record a voice note in Capture" to Siri; Settings → Accessibility → Touch → Back Tap → pick the shortcut; or add it to the Home Screen from the Shortcuts app. On a locked iPhone iOS may require unlocking first; this can't be bypassed.

## FAQ

<details>
<summary><b>Where is my data stored?</b></summary>

On your device, and nowhere else, until you deliver it to a destination you configured. Audio is a file; metadata is SQLite (Core Data). Both are in the app container and are included in your device backups. Captures are kept until you delete them, unless you turn on **Auto-Delete Delivered Captures** (Settings → Storage, off by default). That removes captures older than 30 days, and only those that were delivered successfully to at least one destination.
</details>

<details>
<summary><b>Can a delivery arrive twice?</b></summary>

Yes. Delivery is **at-least-once**: it counts only on a 2xx response, so a retry can repeat something your server already accepted. Every request carries a stable `Idempotency-Key`; de-duplicate on it.
</details>

<details>
<summary><b>What happens if I'm offline or my server is down?</b></summary>

The capture is already saved. Delivery retries with exponential backoff and jitter, and respects `Retry-After`. After a permanent failure (for example a bad token) it stops and waits: fix the destination and tap Retry.
</details>

<details>
<summary><b>Why does the app need those permissions?</b></summary>

The microphone is used only while you record. Background audio lets a recording continue with the screen locked. Background fetch backs an opportunistic retry task. Local-network access allows plain-HTTP development endpoints on your LAN only; App Transport Security is **not** disabled globally.
</details>

<details>
<summary><b>Does recording work in the background or when force-quit?</b></summary>

Recording must start with the app in the foreground, then it can continue locked or backgrounded. Force-quitting stops background transfers until you open the app again, then the queue is reconciled and unfinished uploads are retried. See [Known iOS limitations](#known-ios-limitations).
</details>

## Privacy

Capture has no accounts, telemetry, analytics, or backend. The only network traffic is delivery to the destinations you configure. It uses only Apple frameworks, so the code in this repository is all the code that handles your content, and you can verify that: [`scripts/check-no-dependencies.sh`](scripts/check-no-dependencies.sh) runs in CI and fails any change that adds a package dependency, another dependency manager, a bundled binary framework, or an import outside an allowlist of Apple frameworks. Pull requests that add dependencies won't be accepted.

This covers the app's own code. iOS itself is Apple's, and its system-level behaviour is outside this repo.

## License

Capture is free software, licensed under the [GNU General Public License v3.0](LICENSE). You may use, study, modify and share it; derivative works must stay open under the same license.

---

# For developers

## Project status

The app builds and runs on a physical iPhone, installed through a developer profile (not on the App Store). The delivery, persistence, retry and recovery logic lives in a Swift package (`CaptureKit`) that **builds and is tested on macOS**. The device-only behaviours (background `URLSession`, Action Button, locked-screen recording, file providers and so on) still need a systematic pass: [`docs/DEVICE_TEST_CHECKLIST.md`](docs/DEVICE_TEST_CHECKLIST.md) lists them, and until an item is ticked there, treat it as unverified.

| Area | Status |
|---|---|
| State transitions, retry/backoff, error classification, idempotency, JSON/Markdown/multipart/Base64, filenames, destination filtering/validation, persistence, drafts | ✅ automated (macOS) |
| Capture → queue; webhook success; 503 retry with same key; auth failure; two destinations; relaunch; reconciliation of tasks/state; missing files; destination changes; folder delivery | ✅ automated (mock transport + real localhost HTTP) |
| Interrupted-recording recovery logic (real M4A files generated in tests) | ✅ automated |
| Builds and runs on a physical iPhone | ✅ manually verified |
| UI, microphone, App Intents, Action Button, background URLSession, BGTask, Keychain on device, file providers, accessibility | ⬜ **not systematically verified**: see checklist |

Run the core tests without Xcode (macOS):
```bash
swift test        # 79 tests: state machine, retry, formatting, persistence, recovery, real-HTTP delivery
```

## How storage and retries work
- Layout, protection and backup behaviour: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md#storage-protection-and-backup). Audio and the database are in the app container and **are included in device backups**; upload payload copies are not.
- A capture creates one delivery per enabled, matching destination, atomically with saving it. Statuses: *pending → preparing → uploading → delivered*; on a transient failure *retryScheduled*; on a permanent one *failed* (fix the destination, tap Retry).
- Delivery counts only on a 2xx response. Semantics are **at-least-once**: de-duplicate on `Idempotency-Key`. Exactly-once processing is the receiver's job.
- Captures are kept after delivery by default. The optional **Auto-Delete Delivered Captures** setting (off by default) removes captures older than 30 days that were delivered successfully to at least one destination. Undelivered captures are never auto-deleted.

## Known iOS limitations
- Background execution is best-effort. `BGAppRefreshTask` runs when iOS decides (maybe hours later, maybe never). The reliable mechanism is the background `URLSession`, which the system runs after the app is suspended.
- **Force-quitting stops background transfers** and prevents relaunch-on-completion until you open the app again; on next launch the queue is reconciled and unfinished uploads are retried.
- Recording requires the app to start in the foreground; it can then continue locked/backgrounded. The mic can't be started silently from the background or while the device is locked.
- An M4A recording killed mid-write (force-quit, crash, battery) often can't be decoded; the file is kept and exportable but flagged *damaged*. See "Next steps".
- Folder writes depend on the Files provider; some don't allow unattended writes. Failures are surfaced and recoverable, never silent.
- Free-account builds expire after 7 days.

## Permissions and configuration (all set in `project.yml`)
| Item | Why |
|---|---|
| `NSMicrophoneUsageDescription` | Recording. The mic is used only during an explicit recording. |
| `UIBackgroundModes`: `audio` | Keep recording with screen locked/app backgrounded. |
| `UIBackgroundModes`: `fetch` + `BGTaskSchedulerPermittedIdentifiers` | Opportunistic retry task. |
| `NSAllowsLocalNetworking` (ATS) | Plain-HTTP development endpoints on the local network only. ATS is **not** disabled globally. |
| `NSLocalNetworkUsageDescription` | Prompt text for LAN webhooks. |

The app needs no paid-only capability: **Background Modes (Audio, Background fetch)** are Info.plist settings, with no special entitlements, App Group, iCloud or Push. The background upload session ID and the BGTask ID are derived from your bundle identifier automatically.

## Add a new destination type
See [`docs/ARCHITECTURE.md#adding-a-destination-type`](docs/ARCHITECTURE.md#adding-a-destination-type). Recording, editing and the delivery state machine are unaffected.

## Repository map
```
Package.swift            CaptureKit package (builds on iOS 18 and macOS 15)
Sources/CaptureKit/      Models · Persistence (Core Data store, FileStore) · Security (Keychain)
                         Delivery (state machine, coordinator, uploader, retry) · Formatting · Services
Tests/CaptureKitTests/   Swift Testing suites (+ scripted transport and a local HTTP server)
App/Capture/             iOS app: App · Services (recording/playback) · Features · Intents · Info.plist
Config/                  Shared.xcconfig (committed) · Local.xcconfig (yours, git-ignored)
scripts/                 check-no-dependencies.sh (CI: Apple frameworks only)
project.yml              XcodeGen spec → Capture.xcodeproj
docs/                    ARCHITECTURE · WEBHOOKS (+examples/receiver.py) · DEVICE_TEST_CHECKLIST
PLAN.md                  Plan and honest status
```

## Next steps
1. Walk the device checklist and record the results.
2. Make interrupted recordings fully recoverable: record to CAF (crash-tolerant) and convert to M4A on finalize.
3. Network-reachability hint to wake retries sooner; per-destination send history.
4. Optional WidgetKit control for one-tap recording (iOS 18 Control Center control).
