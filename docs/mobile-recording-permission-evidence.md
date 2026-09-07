# Mobile continuous-recording permission and endurance evidence

Tracking: **DEN-198**

## Claim boundary

Sonus Auris supports a user-started rolling recording session that may continue
while the app is backgrounded, subject to the operating system, an active
microphone grant, visible platform indicators, interruptions, power/thermal
management, storage limits, and the user not force-stopping or force-quitting the
app.

A scheduled future boundary is **not** authority to cold-start the microphone in
the background. Android alarms and iOS local notifications are reminders and
state-reconciliation inputs. Capture starts only from a visible app or a
user-visible notification action, unless a user-started recording session is
already active and the OS permits it to continue.

Emulators and simulators prove app logic, manifest/plist declarations,
permission persistence, lifecycle handling, and API-level compatibility. They do
not prove physical microphone behavior, battery endurance, thermal throttling,
OEM process killing, baseband/phone-call interruptions, or every device model.
Those claims require the physical-device matrix below.

## Permission and schedule-approval model

Two independent approvals are intentionally maintained:

1. **Operating-system microphone grant.** Requested during onboarding or an
   explicit user start. Saving or editing a recording schedule must never invoke
   the OS microphone prompt. The grant remains valid until the user or OS revokes
   it, the user chooses a one-time grant, the app is uninstalled, or the platform
   resets an unused app's permissions.
2. **App-level schedule authorization.** Binds a revision, approval time,
   timezone policy, disclosure version, and canonical fingerprint to one exact
   schedule definition. Changing enablement, timezone, days, or windows makes
   the old binding stale. Pressing Save is the explicit reapproval action and
   creates the next revision without asking for microphone permission again.

The scheduler fails closed when a persisted authorization is missing, stale,
tampered with, or tied to an older disclosure version. Existing pre-migration
schedules receive a one-time binding so an app update does not nag users merely
because the storage schema changed.

## Automated evidence matrix

### Android emulator

Workflow: `.github/workflows/android-emulator-test.yml`

| Coverage | API levels | Assertions |
| --- | --- | --- |
| Permission and lifecycle | 30, 31, 32, 33, 34, 35, 36 | Sensitive permissions begin denied; microphone can be granted; no fatal crash; force-stop and cold relaunch work; the grant survives an in-place APK update. |
| Recording pipeline | 30, 33, 36 | Emulator audio input reaches the real plugin/WAV path; rapid segment rotation works; recorder restart works; Home/background/foreground transition is exercised while the microphone foreground service is active. |
| Static platform contract | host tests | Manifest declares `RECORD_AUDIO`, microphone foreground-service type and permission, notifications, and reboot re-arming; boot/alarm code cannot cold-start microphone capture. |

Artifacts include the full assertion trace, package state, process/activity state,
logcat, screenshots, and recording/background probe evidence. API 30 represents
the Android 11 generation introduced in 2020; API 36 is the newest pinned lane.

### iOS Simulator

Workflow: `.github/workflows/ios-simulator-permission-test.yml`

| Device profile | Runtime | Assertions |
| --- | --- | --- |
| iPhone 13 | Latest available CI iOS runtime | Clean microphone state is unapproved; one grant is recorded; app survives termination/relaunch; grant survives in-place update and Simulator reboot; no crash signature. |
| iPhone 14 | Latest available CI iOS runtime | Same lifecycle and grant-persistence assertions. |
| iPhone 15 | Latest available CI iOS runtime | Same lifecycle and grant-persistence assertions. |
| iPhone 16 | Latest available CI iOS runtime | Same lifecycle and grant-persistence assertions. |

The harness records the exact runtime identifier, device-type identifier, TCC
permission representation, launch PIDs, logs, and screenshots. It uses the
actual app bundle identifier (`com.ores.audioDashcam`) and grants the permission
only once per fresh simulator.

Simulator does not provide valid evidence for real microphone fidelity or
multi-day endurance. A green Simulator lane is necessary but not sufficient for
a production 24/7 claim.

## Automated schedule regressions

The following tests are required in pull requests:

- `recording_schedule_authorization_test.dart`: exact-definition binding,
  revision increments, timezone changes, disclosure expiry, tamper detection,
  legacy migration, and JSON persistence.
- `recording_scheduler_authorization_test.dart`: stale approval clears OS events,
  saved changes can register transitions, and active-window queries fail closed.
- `schedule_permission_contract_test.dart`: schedule saves contain no microphone
  request; OS prompting remains in onboarding; background callbacks cannot open
  the microphone; starts require current approval and foreground state.
- Existing schedule, platform, DST, interruption, segment rotation, retention,
  and lifecycle tests remain part of the suite.

## Physical-device release gate

Do not describe rolling recording as proven on post-2020 hardware until a signed
evidence bundle exists for the release commit. At minimum, test the oldest
supported generation, a middle generation, and the newest available generation
across major platform/OEM families.

| Platform family | Minimum device coverage | 24-hour run | 72-hour run | Required scenarios |
| --- | --- | --- | --- | --- |
| iPhone | iPhone 13 plus each later major generation available in the device lab | Two devices | One device | Screen locked, app backgrounded, charger on/off, Bluetooth route change, wired route when available, incoming call/interruption, low-power mode, schedule edit, app update, reboot and user relaunch. |
| Google Android | Pixel 6-era or newer, oldest and newest supported Android APIs | Two devices | One device | Screen locked, Doze, battery saver, notification interaction, route change, call/interruption, schedule edit, app update, reboot and user relaunch. |
| Samsung Android | Galaxy S21-era or newer on at least two One UI generations | Two devices | One device | Same scenarios plus OEM background/battery optimization defaults and the user-facing exemption flow. |
| Additional OEM | At least one current Motorola/OnePlus/Xiaomi-class device where supported | One device | Risk-based | OEM-specific process management, notification delivery, and recorder recovery. |

Each run must capture:

- release commit, app version, device model, OS build, battery health, power mode,
  timezone, schedule revision, permission status, and start mechanism;
- every segment's monotonic start/end time, wall-clock time, byte count, checksum,
  close reason, interruption reason, and recovery attempt;
- process deaths, application-not-responding events, crashes, thermal state,
  storage pressure, audio-route changes, calls, alarms, and media-service resets;
- count of system microphone prompts after the initial grant (expected: zero
  unless the user/OS revoked or reset permission);
- count of app schedule reapprovals (expected: zero for unchanged schedules and
  exactly one revision increase for each saved material change).

### Pass criteria

- No silent background cold-start of the microphone.
- No microphone re-prompt caused by an unchanged schedule, a schedule save, a
  normal relaunch, or an in-place app update.
- A changed schedule remains disarmed until the user saves it; saving creates one
  new authorization revision without an OS microphone prompt.
- No unexplained segment gap during an uninterrupted active session. Every
  interruption or restart gap is explicitly journaled with monotonic timestamps.
- Recorder resumes after a recoverable call, route, or media-service interruption
  once the OS makes the input route available again.
- Retention remains bounded and encrypted-segment upload/index operations do not
  block segment rotation.
- No crash, ANR, unbounded memory growth, unbounded storage growth, or thermal
  shutdown attributable to Sonus Auris.

## Expected platform limitations

- The user can revoke microphone or notification permission at any time.
- Android one-time permission, unused-app reset/hibernation, force-stop, OEM
  battery controls, or a platform policy change can invalidate prior capability.
- Android 12+ generally restricts foreground-service starts from the background;
  microphone while-in-use rules are stricter on Android 14+.
- iOS background audio supports continuation of an appropriately configured
  active session; background task scheduling is system-controlled and is not an
  exact future microphone-start mechanism.
- Phone calls, alarms, Siri/Assistant, audio-route changes, and media-service
  resets can interrupt capture. Recovery must be observable; zero interruption
  is not a credible guarantee.
- Recording legality and notice/consent duties vary by jurisdiction and context.
  Product UX and deployment policy must make the recording state conspicuous and
  must not represent technical permission as legal permission to record others.

## Evidence status vocabulary

Use only these labels in release notes and tickets:

- **Contract-proven:** deterministic unit/static checks passed.
- **Emulator-proven:** named API/runtime/profile workflow passed with artifacts.
- **Device-proven:** named physical model and OS build passed the signed run.
- **Endurance-proven:** named physical device passed the stated 24/72-hour run.
- **Not proven:** missing, blocked, canceled, or infrastructure-only result.

Never convert a compiled build, skipped job, Simulator profile, or emulator lane
into an “all devices” or “24/7 proven” claim.
