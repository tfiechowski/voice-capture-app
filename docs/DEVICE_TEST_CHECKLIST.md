# Physical-device test checklist

**None of this has been run.** The environment that produced this code had no Xcode, iOS SDK, simulator or device. Everything below is unverified until you tick it. The automated suite (`swift test`, 79 tests) covers the delivery/persistence logic on macOS only.

Test on a real iPhone (iOS 18+), a debug build from Xcode. Use `docs/examples/receiver.py` on your Mac (same Wi-Fi) as the endpoint. Watch Settings → Delivery → Diagnostics, and Console.app (subsystem `app.capture`) for state changes.

Mark each: ☐ not run · ✅ pass · ❌ fail (note what happened).

## 0. Build and install
- ☐ App builds and installs (see README: signing, bundle ID).
- ☐ Launches to the home screen; no onboarding; Record and Write buttons visible.
- ☐ Console shows no Core Data / Keychain errors on first launch.

## 1. Microphone permission
- ☐ **First-ever recording**: tapping Record shows the system prompt; granting starts recording **without another tap**.
- ☐ Deny the prompt → screen explains and offers **Open Settings**; no crash; no recording row left in history.
- ☐ Re-enable in Settings → next Record works.
- ☐ Via Shortcut with permission *not yet granted*: prompt appears, recording starts after Allow.

## 2. Shortcuts and Action Button (Scenario A)
- ☐ Shortcuts app lists Record Voice Note, Write Thought, Save Text Note, Sync Pending Notes.
- ☐ **Cold launch** (app force-quit): run *Record Voice Note* → app opens straight to recording screen and the timer is already running.
- ☐ **Warm, foreground**: run it while the app is open on Home → recording starts, no duplicate row.
- ☐ **Suspended** (app in background): run it → foregrounds and starts recording.
- ☐ **Recording already active**: run it again → stays on the same recording, timer not reset, only one capture results.
- ☐ **Write Thought** (cold/warm): editor opens with the **keyboard already up**.
- ☐ **Write Thought during a recording**: recording continues and stays on screen.
- ☐ **Save Text Note** from Shortcuts with text input: success dialog, app does not open, note appears in history and is delivered. Empty input → clear error.
- ☐ **Sync Pending Notes**: dialog says how many were *started* (not "delivered"); 0 pending → "Nothing is waiting".
- ☐ **Action Button**: Settings → Action Button → Shortcut → Capture → Record Voice Note; press and hold → recording starts.
- ☐ Siri: "Record a voice note in Capture".
- ☐ Back Tap assigned to the shortcut works.
- ☐ **Locked device**: run the shortcut from the Lock Screen/Action Button. Note exactly what iOS does (expect: asks to unlock, then opens). Record the behaviour; it is an iOS restriction, not something the app can bypass.

## 3. Recording behaviour
- ☐ Timer, level meter, pause/resume, stop; stop returns to Home and the row shows duration.
- ☐ Playback in the detail view works and sounds right (speech clear at **Standard**; compare **High**).
- ☐ Discard asks for confirmation; confirming deletes audio (check Settings → Storage).
- ☐ **Lock the screen mid-recording** (side button), wait 30 s, unlock → recording continued; duration includes the locked time.
- ☐ **Background**: switch to another app for 1 min → orange mic indicator stays, recording continues.
- ☐ **Incoming call**: recording pauses with a notice; after the call, resume works; audio before the call is intact.
- ☐ Siri/alarm/timer interrupting the recording behaves the same.
- ☐ **Bluetooth** headset mic: record with AirPods → switch them off mid-recording → recording pauses with a notice → Resume continues on the built-in mic.
- ☐ Fill the phone nearly full (<50 MB free) → Record shows a "not enough storage" message and creates no capture.
- ☐ A 60+ minute recording completes; file size ≈ 14 MB/h (Standard); app stays responsive; upload works.

## 4. Interruption and recovery (Scenario F)
- ☐ Start recording, **force-quit** the app (swipe away), reopen → the recording appears in history. Record whether it is **playable** (`recovered`) or flagged **damaged**. Expect *damaged* for most force-quits (see limitation in ARCHITECTURE.md) with the file still exportable via Share.
- ☐ Start recording, let the phone run out of battery/restart (or crash via Xcode stop) → same check.
- ☐ Kill the app during an upload → reopen → delivery is not duplicated unnecessarily; it completes or retries once.
- ☐ Type a long thought, background the app, force-quit, reopen, Write Thought → draft text is back.

## 5. Delivery and background uploads (Scenarios A–D)
- ☐ Test Connection against the receiver: success; wrong token: clear 401 message with no token shown.
- ☐ Voice note → receiver gets multipart with identical audio bytes; `Idempotency-Key` present.
- ☐ Text note in each format (plain / Markdown / JSON) arrives intact (emoji, newlines, quotes).
- ☐ **Airplane mode**: record a voice note and save a thought → both appear locally, status "Waiting". Close and reopen the app → still there. Disable airplane mode → deliveries complete **without opening the app** (note how long iOS took).
- ☐ **Receiver returning 503**: stop the receiver (or script 503) → status "Retrying", next-attempt time shown; start it → delivers; the receiver sees the **same Idempotency-Key** on both attempts.
- ☐ Receiver returning 401 → "Failed" with an authentication message, **not** retried automatically; fix token → Retry → delivers.
- ☐ **Two destinations**: one up, one down → one Delivered, one retrying; only the down one is retried.
- ☐ Disable a destination with waiting items → they stay waiting; re-enable → they send. Remove one → its waiting items show Cancelled; captures remain.
- ☐ Edit a destination's URL while an item waits → the waiting item still goes to the **old** URL; a failed one goes to the **new** URL after Retry.
- ☐ Start a large upload, background the app, wait → transfer continues (Receiver log).
- ☐ **Force-quit during a background upload**: confirm whether it continues, and that reopening reconciles (no stuck "Sending" row).
- ☐ Automatic Delivery off → nothing sends until Sync Now.
- ☐ Opportunistic retry: schedule a retry, background the app, leave overnight with the phone on charger/Wi-Fi; check whether it delivered. (BGTaskScheduler is best-effort.)

## 6. Folder destinations
- ☐ Pick a folder in **On My iPhone**, **iCloud Drive**, and a third-party provider (e.g. Dropbox/Google Drive if installed).
- ☐ Voice note → `.m4a` + `.json` appear; text note → `.md`/`.txt`/`.json` appears.
- ☐ Delete/rename the folder, or sign out of the provider → delivery shows Failed with "folder unavailable"; capture intact; re-pick folder → Retry succeeds.
- ☐ Write while the device is locked → note result (provider-dependent; failure should be recoverable).
- ☐ After reboot, before first unlock, behaviour is graceful.

## 7. Privacy and security
- ☐ Console.app shows no note text, URLs with tokens, or Authorization headers (filter subsystem `app.capture`).
- ☐ Mic indicator (orange dot) is only on while recording.
- ☐ Credentials are not in the app container: after saving a token, inspect the container (Xcode → Devices → Download Container) and confirm no secret in `Capture.sqlite` or any plist.
- ☐ With no destinations configured, nothing leaves the device (check receiver / network).
- ☐ HTTP to a public host is rejected by the editor; `http://<mac>.local` is accepted.

## 8. Accessibility and UI
- ☐ VoiceOver: Record/Stop/Pause/Discard are labelled and operable; timer is read sensibly; list rows read type, date, status.
- ☐ Largest Dynamic Type: Home, recording, editor, Settings all usable.
- ☐ Light and Dark mode; red appears only for active recording; failed items are clearly distinct.
- ☐ Haptics on start/stop/pause; off when disabled in Settings.
