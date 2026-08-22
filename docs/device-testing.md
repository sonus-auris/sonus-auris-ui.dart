# Device testing with a dead iPhone USB port

This runbook covers on-hardware testing under one hard constraint:

> **The iPhone's USB port is faulty and the phone cannot be connected by cable at
> all.** The Android handset, the iPhone, and the Mac are on the same Wi-Fi, and
> both handsets are reachable over Bluetooth.

It is the cable-free companion to [`docs/end-device-testing.md`](end-device-testing.md),
which assumes USB and remains correct for a healthy phone. Where the two
disagree, this document wins for the iPhone and `end-device-testing.md` wins for
everything else. The safety contract in that document (no uninstall, no `pm
clear`, no permission mutation, no raw audio in evidence) applies unchanged here.

## Read this first: Bluetooth is not a transport

Bluetooth reachability does not help with deployment or debugging. There is no
adb-over-Bluetooth, no Xcode-over-Bluetooth, and no Flutter tooling that speaks
Bluetooth. Bluetooth matters here only as a **subject** of testing — audio route
changes, headset connect/disconnect, and the BLE context triggers in
`lib/src/services/context_trigger_sources.dart`. Do not spend time looking for a
Bluetooth debugging path; there isn't one.

## What is and is not possible

| Capability | Android (wireless ADB) | iPhone (never paired, dead port) |
|---|---|---|
| Install a build | Yes — `adb install` / `flutter install` over Wi-Fi | Only via TestFlight |
| `flutter run`, hot reload | Yes | **No** |
| Breakpoints / debugger | Yes | **No** |
| `flutter test integration_test` on device | Yes | **No** |
| `flutter drive` | Yes | **No** |
| Live device logs on the Mac | Yes — `adb logcat` | **No** (`log stream --device`, Console.app and Instruments all require a pairing record) |
| Crash reports | Yes — logcat, plus Play pre-launch/vitals | Yes — TestFlight/App Store Connect, and raw `.ips` exported from the phone itself (below) |
| Profiling (Instruments / DevTools) | Yes | **No** |
| Real-hardware acceptance | Yes | Yes, via TestFlight |

The iPhone rows marked **No** are not "hard" — they are unavailable. See the next
section for why, so nobody re-litigates it.

## iOS: the honest position

Xcode's **Connect via network** checkbox (Window ▸ Devices and Simulators) does
not create trust; it only switches an *already trusted* device to a network
transport. Trust comes from the lockdown pairing handshake, which happens over
USB and only over USB: the Mac sends a pair request, iOS shows **Trust This
Computer?**, and both sides store a pairing record. There is no Wi-Fi, Bluetooth,
or iCloud path to establish that record. On iOS 16 and later the **Developer
Mode** toggle in Settings ▸ Privacy & Security likewise only appears after the
device has been connected to a development machine.

So: a **never-paired** iPhone with a dead data port cannot run `flutter run`,
cannot be debugged, cannot run `integration_test` on device, and cannot stream
`os_log` to the Mac. Anything that claims otherwise is describing a device that
was paired at some point.

### Step 0 — check whether this Mac already has a pairing record

Do this before assuming the worst. Pairing records survive reboots and OS
updates, and if one is still valid the device may come back over Wi-Fi with no
cable at all.

```bash
# Pairing records are one plist per device UDID. Needs sudo; the directory is
# root-owned and Terminal may also need Full Disk Access.
sudo ls -l /var/db/lockdown/

# Inspect one (do not paste its contents anywhere — it contains device keys).
sudo plutil -p /var/db/lockdown/<UDID>.plist | head -20
```

Then ask the tooling directly, from most to least modern:

```bash
xcrun devicectl list devices          # Xcode 15+; lists paired devices, incl. network
xcrun xctrace list devices            # older equivalent
flutter devices                       # what Flutter is willing to target
idevice_id -n                         # libimobiledevice, if installed: network devices
```

If the iPhone appears in `flutter devices` with a network-style id, you are done
— use it exactly like a cabled device and ignore the rest of this section.

Caveats before you get hopeful:

- A pairing record that has not been used in roughly 30 days is invalidated by
  iOS; the file may still exist while the trust behind it does not.
- Erasing the phone, "Reset Location & Privacy", or "Reset Network Settings"
  destroys pairing.
- The record is per-Mac. A record on someone else's Mac does not help this one.

### Option A — TestFlight (the primary path)

TestFlight needs no cable, ever. It is the acceptance path for this device.

**What it gives you**

- A real **release-configuration** build on real hardware — the same artifact
  shape that ships, with production `--dart-define` config, Dart obfuscation, and
  real App Store signing. Simulator testing cannot claim any of that.
- Over-the-air install and update, including update-over-existing-install
  behaviour (data migration, settings retention).
- Crash reports through TestFlight and App Store Connect ▸ Xcode Organizer,
  symbolicated against the dSYMs the export uploads (`uploadSymbols` is `true` in
  `ios/ExportOptions.plist`). Note that **Dart** frames are separately obfuscated
  by `--obfuscate --split-debug-info=build/symbols`; keep the `build/symbols/`
  artifact from the same workflow run and resolve those frames with
  `flutter symbolize`.
- Tester feedback with screenshots, and real battery/thermal/network behaviour.

**What it costs you**

- No debugger, no breakpoints, no hot reload, no `flutter logs`.
- No `os_log`/Console streaming and no Instruments — both need a pairing record.
- No Xcode Organizer "Device Logs" pull from the phone (also pairing-gated).
- Crash reports arrive only if the tester has analytics sharing enabled, and with
  a delay (minutes to a day).
- A round trip per build: version bump ▸ workflow dispatch ▸ upload ▸ App Store
  Connect processing (typically 10–60 minutes) ▸ install.

**Getting diagnostics off the phone without a cable**

1. Raw crash logs: on the iPhone, Settings ▸ Privacy & Security ▸ Analytics &
   Improvements ▸ Analytics Data. Entries are named `Sonus Auris-<date>.ips`.
   Share them off the device with AirDrop or Mail, then symbolicate on the Mac
   against the `.xcarchive`/dSYMs for that exact build.
2. In-app diagnostics: the app keeps a `DiagnosticLog`
   (`lib/src/services/diagnostic_log.dart`). Export/share it from the app rather
   than trying to read device logs. Redact before attaching it to an issue.
3. TestFlight ▸ send feedback (screenshot + comment) attaches device/OS/build
   metadata automatically.

### Option B — pair once on other hardware

One successful pairing is enough, forever (subject to the 30-day rule above).
Worth trying, in order of effort:

1. **A different cable or adapter.** If the port charges but does not enumerate,
   the data lines or the port's data pins are the problem and no cable will fix
   it. If it does not charge either, stop — the port is dead.
2. **A different Mac.** Pair there, enable **Connect via network** in Devices and
   Simulators, and do all iOS device work from *that* Mac while both it and the
   phone stay on the same network. Pairing is per-Mac: this does not enable
   network debugging from the primary Mac.
3. **Copying `/var/db/lockdown/<UDID>.plist` between Macs** is a known but
   unsupported trick. It sometimes works, needs `sudo` on both machines and Full
   Disk Access, moves device key material around, and can leave a half-trusted
   state. Treat it as a last resort, not a plan.

### Option C — iOS Simulator for everything that does not need real hardware

The repo already has this wired up:

```bash
bash scripts/device-lab/ios-simulator-smoke.sh          # install/launch/relaunch/update evidence
bash scripts/device-lab/ios-simulator-smoke.sh <udid>   # pick a specific simulator
flutter run -d <simulator-udid>
flutter test integration_test -d <simulator-udid>
flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/recording_pipeline_test.dart \
  -d <simulator-udid>
```

The same script runs on `macos-15` in `.github/workflows/device-lab.yml`, so
simulator regressions are already gated in CI.

What the simulator **cannot** stand in for, and therefore what must come from
TestFlight on the real phone:

- AVAudioSession interruption behaviour from a real phone call, and route
  changes to/from real Bluetooth audio.
- The real `audio` background mode: iOS suspension, memory pressure termination,
  and long-duration background capture.
- Real microphone hardware, real input gain, and the system recording indicator.
- The real TCC permission database, including revocation-while-running.
- Battery, thermal state, low-storage behaviour, and cellular/Wi-Fi handoff.
- StoreKit against real sandbox purchase flows on device.

### Option D — what is left over

`scripts/device-lab/ios-attached-smoke.sh` requires a paired iPhone and cannot
run. When running the Mac orchestrator, disable that target explicitly so it does
not report a false failure:

```bash
SONUS_RUN_IOS_DEVICE=0 \
SONUS_RUN_ANDROID_DEVICE=1 \
  bash scripts/device-lab/macos-end-device-smoke.sh
```

This also means the physical-iPhone step in the release acceptance sequence of
[`docs/mobile-ci.md`](mobile-ci.md) (install a signed IPA on the phone *before*
uploading) is not performable. Under this constraint the order inverts: upload to
TestFlight first, accept on the phone from TestFlight, and treat the TestFlight
build as the acceptance artifact. Record that substitution in the release
evidence so the deviation is deliberate and visible.

## Android: full wireless debugging, no cable ever

Android 11+ has a pairing-code flow that never needs USB. Note that the classic
`adb tcpip 5555` route **does** require an initial USB connection and is
therefore unavailable as a starting point — but see "fixed port" below for using
it *after* you are already connected wirelessly.

### One-time pairing

On the phone:

1. Settings ▸ About phone ▸ tap **Build number** seven times to unlock Developer
   options (if not already unlocked).
2. Settings ▸ System ▸ Developer options ▸ **Wireless debugging** ▸ On. Accept
   the prompt for the current Wi-Fi network.
3. Tap **Pair device with pairing code**. A dialog shows a six-digit code and an
   `IP:PORT`. That port is the **pairing** port — ephemeral, valid only while the
   dialog is open, and *different* from the connect port.

On the Mac, while that dialog is open:

```bash
adb pair 192.168.1.42:41234
# Enter pairing code: 123456

# Or non-interactively:
adb pair 192.168.1.42:41234 123456
```

Then read the **IP address & Port** shown on the Wireless debugging main screen
(the connect port) and attach:

```bash
adb connect 192.168.1.42:37021
adb devices -l
# 192.168.1.42:37021   device product:... model:... transport_id:2
```

The device serial is now the literal string `192.168.1.42:37021`. Use it verbatim
wherever a serial or a Flutter device id is expected.

### Finding the ports without reading the phone's screen

adb advertises both services over mDNS:

```bash
adb mdns check                       # confirms the mDNS backend is running
adb mdns services                    # lists _adb-tls-pairing._tcp and _adb-tls-connect._tcp
```

If `adb mdns check` reports the backend is unavailable, restart the server with
the Open Screen backend, which is the reliable one on macOS:

```bash
adb kill-server
ADB_MDNS_OPENSCREEN=1 adb start-server
adb mdns services
```

Bonjour works too and is useful when adb's own discovery is being unhelpful:

```bash
dns-sd -B _adb-tls-connect._tcp                 # find the instance name
dns-sd -L "<instance-name>" _adb-tls-connect._tcp .   # resolve it to host:port
```

Newer adb can also connect straight from discovery:

```bash
adb connect <instance-name>._adb-tls-connect._tcp
```

### Making it stick across reboots

Two different things persist differently, and conflating them wastes an
afternoon:

- **The pairing (the TLS trust) persists.** Once paired, the phone remembers this
  Mac's adb key across reboots, and it is listed under Wireless debugging ▸
  *Paired devices*. You do not re-pair.
- **The connect port does not persist.** It changes on reboot, on toggling
  Wireless debugging, and often on Wi-Fi reconnect. You must `adb connect` again
  with the new port. On many builds Wireless debugging itself also switches off
  after a reboot and must be re-enabled on the phone — that part is unavoidably
  manual.

Reconnecting is scriptable. Keep something like this on the Mac:

```bash
#!/usr/bin/env bash
# Reconnect to the paired handset by mDNS discovery, no screen-reading.
set -euo pipefail
target="$(adb mdns services | awk '/_adb-tls-connect/ { print $3; exit }')"
[[ -n "$target" ]] || { echo "No _adb-tls-connect service found." >&2; exit 1; }
adb connect "$target"
adb devices -l
```

### The committed reconnect script

That snippet now lives in the repo as
`scripts/device-lab/connect-wireless-android.sh`. It follows the procedure above
and then *verifies* rather than assumes: it refuses an `emulator-` serial and an
emulated runtime (`ro.kernel.qemu`), waits for `state=device`, and writes
`transport=adb-tls-wireless` into its evidence directory. Human-facing output
goes to stderr and the resolved serial is the only thing on stdout, so it can be
captured directly.

```bash
# First time only, while the pairing dialog is open on the phone.
bash scripts/device-lab/connect-wireless-android.sh pair \
  --pair-host 192.168.1.42:41234 --pair-code 123456

# Every run after that. mDNS finds the rotated connect port; --host <ip:port> or
# SONUS_ANDROID_WIRELESS_HOST override the discovery.
serial="$(bash scripts/device-lab/connect-wireless-android.sh connect)"

# Then drive the existing non-destructive harness over the wireless serial.
ANDROID_SERIAL="$serial" bash scripts/device-lab/android-attached-smoke.sh
```

Re-running `connect` when the link is already up is a no-op, and never re-pairs.
The parsing and classification logic runs with no adb and no handset via
`bash scripts/device-lab/connect-wireless-android.sh --self-test` and
`python3 tests/ci/wireless-android-connect.test.py`.

**Fixed port (optional).** Once you are connected wirelessly, you can ask adbd to
also listen on a stable port, which removes the port hunt until the next reboot:

```bash
adb -s 192.168.1.42:37021 tcpip 5555
adb connect 192.168.1.42:5555
```

Understand the trade: this is the legacy adbd TCP listener, it is dropped on
reboot, and it is a broader listening surface than the TLS wireless-debugging
channel. Also give the phone a DHCP reservation or static lease so the IP itself
stops moving.

**Keep the link alive.** Over Wi-Fi the connection dies when the radio sleeps.
Charge the phone from a wall adapter (not the Mac), and turn off any
"disconnect Wi-Fi when screen is off"/aggressive battery optimisation for the
device. `adb devices` reporting `offline` almost always means Wi-Fi slept or the
port rotated — `adb disconnect` then reconnect.

### Running everything over the wireless serial

```bash
serial=192.168.1.42:37021

# Flutter sees it like any other device.
flutter devices
flutter run -d "$serial"
flutter run -d "$serial" --profile
flutter run -d "$serial" --release \
  --dart-define=SONUS_BACKEND_BASE_URL="$SONUS_BACKEND_BASE_URL" \
  --dart-define=SONUS_SUPABASE_URL="$SONUS_SUPABASE_URL" \
  --dart-define=SONUS_SUPABASE_ANON_KEY="$SONUS_SUPABASE_ANON_KEY"

# Integration tests on the real handset.
flutter test integration_test -d "$serial"
flutter test integration_test/recording_pipeline_test.dart -d "$serial"

# Driver-hosted run, when you need the host side (screenshots, driver extensions).
flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/recording_pipeline_test.dart \
  -d "$serial"

# Install a signed candidate and watch it.
adb -s "$serial" install -r build/app/outputs/flutter-apk/app-release.apk
adb -s "$serial" logcat --pid="$(adb -s "$serial" shell pidof com.ores.sonus_auris)"
flutter attach -d "$serial"
```

The existing non-destructive harness takes the wireless serial unchanged — it
excludes emulators by the `emulator-` serial prefix and by runtime properties, so
an `IP:PORT` serial passes:

```bash
ANDROID_SERIAL="$serial" bash scripts/device-lab/android-attached-smoke.sh
ANDROID_SERIAL="$serial" bash scripts/device-lab/android-attached-smoke.sh \
  build/app/outputs/flutter-apk/app-release.apk "$serial"
```

Wireless-specific caveats: installs are slower and can time out on a weak link
(`adb install` on a large release APK over 2.4 GHz is painful — prefer 5 GHz);
the screen must be unlocked for install confirmations; and a dropped link during
`flutter test integration_test` fails the run rather than hanging, so re-run
after reconnecting rather than trusting a partial result.

`scripts/emulator/permission-smoke.sh` and
`scripts/emulator/grant-then-run-integration.sh` mutate permissions and do clean
installs. They remain **emulator-only** and must not be pointed at the wireless
handset.

## First TestFlight build — checklist in dependency order

Each step depends on the ones above it. `[human]` means a portal/console action
that cannot be scripted and must not be faked in repo config.

1. `[human]` Apple Developer Program membership active, with Account Holder or
   Admin access.
2. `[human]` App Store Connect ▸ create the app record for bundle id
   **`com.ores.audioDashcam`** (note: deliberately different from the Android
   `applicationId` `com.ores.sonus_auris`; neither can change after first upload).
3. `[human]` Developer portal ▸ create an **Apple Distribution** certificate and
   an **App Store** provisioning profile for that bundle id. Export the
   certificate as a `.p12` with a password.
4. Collect the values the release path needs, and note the provisioning
   profile's **name** as shown in the portal (not its filename, not its UUID):
   team id, `.p12` + password, `.mobileprovision`, profile name.
5. `[human]` App Store Connect ▸ Users and Access ▸ Integrations ▸ create an
   **App Store Connect API key** with the App Manager role. Download the `.p8`
   once — it cannot be re-downloaded. Record the key id and issuer id.
6. `[human]` GitHub ▸ create the reviewer-gated `mobile-production` environment
   restricted to `main`, and add the Apple secrets listed in
   [`docs/mobile-ci.md`](mobile-ci.md) ▸ *Protected mobile release inputs*.
   `IOS_PROVISIONING_PROFILE_NAME` is optional — the workflow derives the name
   from the profile it installs.
7. Confirm the compliance inputs that gate the *upload*, not the *review*:
   `ITSAppUsesNonExemptEncryption` is already `false` in `ios/Runner/Info.plist`
   (so no per-build export prompt), and `ios/Runner/PrivacyInfo.xcprivacy` is
   bundled. Internal TestFlight testing (team members, up to 100) needs no Beta
   App Review. **External** testing does, and additionally needs a beta
   description, a privacy policy URL, and a demo account if any flow is gated.
8. Bump the version on `main`: `scripts/release/bump-version.sh 1.0.0` — this is
   the source of truth for `CFBundleShortVersionString`. The build number comes
   from CI (`run_number * 100 + run_attempt`, see `docs/mobile-ci.md`).
9. Dispatch `.github/workflows/ios-build.yml` with `signed_ipa=true` and
   `upload_to_app_store=false`. Download the artifact, verify `SHA256SUMS`, and
   keep `build/symbols/**` — that is the only way to read Dart frames in a later
   crash report.
10. Dispatch the same workflow again with `upload_to_app_store=true` at the same
    version. Because the build number is derived per run attempt, this produces a
    *different* build number than step 9 — that is expected and correct; App
    Store Connect rejects duplicates.
11. `[human]` Wait for processing (10–60 min), then in App Store Connect ▸
    TestFlight assign the processed build to the **Internal Testing** group and
    answer any export-compliance prompt.
12. `[human]` Testers accept the invite, install the TestFlight app, and install
    the build. No cable is involved at any point.
13. Run the manual matrix below on the phone, and file evidence per the redaction
    rules in `docs/end-device-testing.md`.

## Play internal testing — checklist in dependency order

1. `[human]` Play Console account active and the app record created for package
   **`com.ores.sonus_auris`** (already done per `PUBLISHING.md`).
2. Generate the upload keystore locally with
   `scripts/release/android-generate-keystore.sh`, then `[human]` enrol in **Play
   App Signing** (Google holds the app-signing key; you hold the upload key).
3. `[human]` Play Console ▸ Setup ▸ API access ▸ create a service account with
   only "Release to testing tracks", and download its JSON.
4. `[human]` Add the Android secrets from `docs/mobile-ci.md` to the
   `mobile-production` environment.
5. `[human]` Complete Play Console ▸ **App content**: privacy policy URL, data
   safety (`docs/compliance/DATA_SAFETY_play.md`), content rating questionnaire,
   target audience, ads declaration, and the **Foreground Service** declaration
   for `FOREGROUND_SERVICE_MICROPHONE`
   (`docs/compliance/ANDROID_FOREGROUND_SERVICE_POLICY.md`). Play blocks a
   rollout — including internal — until these are complete, so do them before
   the first upload rather than after.
6. `[human]` Create the **Internal testing** track and add tester emails.
7. Dispatch `.github/workflows/android-release.yml` with `publish_to_play=false`.
   Verify `SHA256SUMS`, then sideload over the wireless link:
   `adb -s "$serial" install -r build/app/outputs/flutter-apk/app-release.apk`.
8. Run the manual matrix below on the sideloaded APK.
9. Dispatch again with `publish_to_play=true`, `play_track=internal`, and
   `play_status=draft` for a reviewable draft (or `completed` to release to the
   track immediately). Publication still requires the environment reviewer.
10. `[human]` Testers opt in through the internal-test link and install from Play.
11. Before switching a device from the sideloaded APK to the Play build: the
    sideload uses the **upload** certificate while Play serves the **app-signing**
    certificate, so Android will refuse the update. Uninstall first, which
    deletes that installation's app-private recordings, keys, settings, and
    account state — export anything worth keeping beforehand.

## Manual on-device tests automation cannot cover

Automation on this app tops out at install/launch/lifecycle plus Dart-level
integration tests. Everything below depends on real radios, a real audio HAL, a
real battery, or a real OS policy decision, and none of it is provable on an
emulator, on a simulator, or in hosted CI. Run each on both handsets unless noted.
Capture the evidence listed, and never attach raw audio, account identifiers,
tokens, or an unreviewed full system log.

**1. Background audio continuation.** Start a recording, lock the screen, and
leave the app backgrounded for at least 30 minutes; then extend to a multi-hour
run for release acceptance. On iOS this exercises the `audio` background mode —
the only background mode the app declares. On Android it exercises the
microphone-typed foreground service. *Check:* the recording indicator stays
visible (iOS status pill / Android ongoing notification); segments keep rotating
with no gap at the lock boundary; the app is not killed; on return to foreground
the UI matches the true recorder state. *Evidence:* segment count and timestamps
across the boundary, screenshot of the indicator, app version/build.

**2. Phone-call interruption.** Place and receive a real cellular call mid
recording. Repeat with a VoIP call (FaceTime/WhatsApp), a Siri/Assistant
invocation, and a firing alarm. *Check:* capture pauses per the designed
behaviour rather than silently continuing with a dead input; the in-flight
segment is finalized rather than truncated to a corrupt file; capture resumes
automatically after the interruption ends, or the UI states truthfully that it
did not; the segment index (`lib/src/services/segment_index.dart`) has no
orphaned entry. *Evidence:* before/after segment list, any diagnostic-log lines
around the interruption.

**3. Permission revocation mid-recording.** While recording, go to Settings and
revoke microphone access. Both platforms terminate or hard-fault the app for this
by design, so the interesting part is what happens next. *Check:* no crash loop
on relaunch; already-finalized segments survive; the next launch shows a truthful,
recoverable state and re-prompts rather than pretending to record. Also test
Android's "Ask every time" one-time grant, and denying notification permission
(which the foreground service needs). *Evidence:* relaunch screenshot, segment
integrity, crash log if one was produced.

**4. Low storage.** Bring free space under a few hundred MB, then start and run a
recording. Fill space with a large user-visible file you can delete afterwards —
do not use a device-lab script for this, and do not touch app-private storage.
*Check:* retention/rotation frees space as designed rather than the recorder
dying; a genuine out-of-space condition produces a clear message, not a crash or
a truncated file; the segment index and the encrypted-upload queue stay
consistent; recovery is clean once space is restored. *Evidence:* free space
before/after, error UI screenshot, post-recovery segment list.

**5. Battery and thermal.** Run a 1–4 hour recording unplugged, screen off. iOS:
read Settings ▸ Battery for the app's share and note any thermal warnings.
Android: `adb -s "$serial" shell dumpsys batterystats --charged com.ores.sonus_auris`
and `adb -s "$serial" shell dumpsys deviceidle` to confirm Doze did not kill the
service. *Check:* drain is proportionate and stable (no runaway wakelock — the
foreground task sets `allowWakeLock: true`); no thermal-throttle crash; capture
survives Doze/App Standby on Android and background suspension on iOS. *Evidence:*
start/end battery percentage and elapsed time, thermal observations, whether the
process survived.

**6. Airplane-mode upload resume.** Queue an upload of a finalized segment, enable
airplane mode part-way through, wait several minutes, then disable it. Repeat with
a Wi-Fi ▸ cellular handoff and with the metered-network policy in
`lib/src/services/power_network_gate.dart` set both ways. *Check:*
`segment_upload_state_machine.dart` resumes rather than restarting from zero; no
duplicate objects land in storage; no partial ciphertext is committed as complete;
retry backs off instead of hammering the radio; the queue drains fully once
connectivity returns. *Evidence:* upload queue state before/during/after, remote
object listing count, sanitized diagnostic-log excerpt.

**7. Bluetooth audio routing (Bluetooth's real role here).** Connect a Bluetooth
headset, start recording, then disconnect it mid-recording; reconnect; connect a
second device. *Check:* the input actually used is the one the UI claims; a
disconnect does not silently switch to a dead or unintended input; no crash on
route change; BLE context triggers stay opt-in and do not arm capture on their own.

**8. Reboot and schedule re-arm (Android).** Arm a recording schedule, reboot the
handset. *Check:* schedule reminders are re-armed via `RECEIVE_BOOT_COMPLETED`
while capture itself does **not** auto-start from the boot receiver (Android 14+
forbids starting a microphone-typed foreground service from boot, and
`allowAutoRestart` is deliberately `false`); the exact-alarm permission state is
respected. Remember Wireless debugging usually needs re-enabling after this
reboot before you can collect logs.

## Evidence handling

Unchanged from [`docs/end-device-testing.md`](end-device-testing.md) ▸ *Evidence
handling*. In particular: no raw audio, no transcripts, no account email or
phone, no OTPs, no session or refresh tokens, no recovery codes, no encryption
keys, no local paths containing a username, and no unreviewed full device log.
Screenshots only after visually confirming the frame contains none of the above.

## Human portal and console actions this document depends on

These cannot be scripted or committed, and no repo config should pretend they
exist:

- Apple Developer Program membership; App Store Connect app record for
  `com.ores.audioDashcam`.
- Apple Distribution certificate and App Store provisioning profile; the profile
  **name** for `IOS_PROVISIONING_PROFILE_NAME`, and the 10-character Team ID for
  `IOS_DEVELOPMENT_TEAM`.
- App Store Connect API key (`.p8`, key id, issuer id).
- TestFlight internal group membership and build assignment.
- Play Console app record, Play App Signing enrolment, service-account JSON.
- Play "App content" declarations, content rating, data safety, and the
  foreground-service declaration.
- Play internal-testing track and tester list.
- Populating the `mobile-production` GitHub environment with the secrets in
  `docs/mobile-ci.md`.
