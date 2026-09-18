# Mobile and desktop CI/release plan

Last reviewed: August 2, 2026.

## Runner matrix

| Target | Runner | Automatic evidence | Protected release path |
|---|---|---|---|
| Android | GitHub Linux plus the Kubernetes build server | analyze, unit tests, emulator tests, debug APK build | signed AAB for Play, signature-verified signed APK for physical-device acceptance, optional Play Developer API commit |
| iOS | GitHub-hosted macOS 15 | unsigned release compile plus non-destructive iOS Simulator install, launch, crash-log, and cold-relaunch smoke | signed IPA, optional App Store Connect upload |
| Linux desktop | GitHub Linux plus an on-cluster fixed build profile | release bundle from `lib/main_desktop.dart` | `.deb` installer |
| macOS desktop | GitHub-hosted macOS 15 | unsigned `.app` from `lib/main_desktop.dart` | Developer ID signed, notarized, stapled `.dmg` |
| Windows desktop | GitHub-hosted Windows | unsigned release directory from `lib/main_desktop.dart` | Authenticode-signed Inno Setup `.exe` |

The Kubernetes node is intentionally not an Apple or Windows builder. Xcode is
licensed and available only on macOS; Windows desktop must be compiled on
Windows. GitHub-hosted native runners provide reproducible clean machines now;
dedicated native self-hosted workers can replace them later without changing the
workflow contract.

Hosted CI cannot truthfully prove behavior on the operator's microphones,
physical iPhone, USB Android handset, macOS permission database, Bluetooth
accessories, battery, thermal envelope, or real app data. The complementary,
non-destructive operator workflow is documented in
[`docs/end-device-testing.md`](end-device-testing.md) and implemented under
`scripts/device-lab/`. Its one-command Mac orchestrator preserves app/device data,
does not mutate permissions, and emits a separate sanitized evidence directory
for every available target. Physical-device evidence remains pending until that
workflow actually runs on the MacBook that owns the paired/attached devices.

That workflow assumes a cable. The current iPhone's USB port is faulty, so its
iOS targets cannot run at all and TestFlight is the only real-hardware iOS path;
Android moves to wireless ADB. The cable-free procedure, including what iOS
genuinely cannot do without a one-time USB pairing, is in
[`docs/device-testing.md`](device-testing.md).

## Protected mobile release inputs

Create a GitHub environment named `mobile-production`, require reviewer approval,
restrict it to `main`, and add only the following narrowly scoped values.

Shared client configuration:

- `SONUS_BACKEND_BASE_URL`
- `SONUS_SUPABASE_URL`
- `SONUS_SUPABASE_ANON_KEY` (publishable/anon client key, never service-role)

Android signing and Play upload:

- `ANDROID_UPLOAD_KEYSTORE_BASE64`
- `ANDROID_UPLOAD_KEYSTORE_PASSWORD`
- `ANDROID_UPLOAD_KEY_ALIAS`
- `ANDROID_UPLOAD_KEY_PASSWORD`
- `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON` — service account with only the required
  app/track permissions in Play Console

Apple signing and App Store Connect upload:

- `IOS_DEVELOPMENT_TEAM`
- `IOS_DIST_CERT_P12_BASE64`
- `IOS_DIST_CERT_PASSWORD`
- `IOS_PROVISIONING_PROFILE_BASE64`
- `APP_STORE_CONNECT_KEY_ID`
- `APP_STORE_CONNECT_ISSUER_ID`
- `APP_STORE_CONNECT_API_KEY_P8_BASE64`

Optional Apple values. Neither is required for the protected workflow, which
derives the profile name from the profile it installs, but both are needed for a
deterministic export from a machine that is not that workflow:

- `IOS_PROVISIONING_PROFILE_NAME` — the *name* of the App Store provisioning
  profile as it appears in the Apple Developer portal (not the file name, not the
  UUID). `scripts/release/ios-build-ipa.sh` puts it in the rendered
  `provisioningProfiles` map so the export never has to ask the portal for a
  profile. When unset, the script reads the name out of the `.mobileprovision`
  at `SIGNING_PROFILE_PATH`, which the iOS workflow already exports.
- `IOS_BUNDLE_ID` — override for the export's bundle identifier. Defaults to
  `com.ores.audioDashcam`. Note this is intentionally different from the Android
  `applicationId` `com.ores.sonus_auris`; neither can change after first upload.

`DEVELOPMENT_TEAM` (from the `IOS_DEVELOPMENT_TEAM` secret) is not stored in
`ios/Runner.xcodeproj/project.pbxproj`. A team id is per-account, and the pbxproj
is rewritten by Xcode, so hand-edits there are lost or conflict. The build script
writes it instead to `ios/Flutter/Signing.xcconfig`, which is gitignored and
optionally included (`#include?`) by `ios/Flutter/Debug.xcconfig` and
`Release.xcconfig`. A checkout without that file still builds; a local developer
creates it once:

```bash
printf 'DEVELOPMENT_TEAM=ABCDE12345\n' > ios/Flutter/Signing.xcconfig
```

### fastlane credentials

`ios/fastlane`'s `beta` lane refuses to run without a complete App Store Connect
API key: a missing key used to silently fall back to interactive Apple-ID + 2FA
auth, which cannot complete on a runner. It reads `ASC_KEY_ID`, `ASC_ISSUER_ID`
and `ASC_KEY_CONTENT_B64`, and accepts the existing
`APP_STORE_CONNECT_KEY_ID` / `APP_STORE_CONNECT_ISSUER_ID` /
`APP_STORE_CONNECT_API_KEY_P8_BASE64` secrets under those names — so running
fastlane in CI needs **no new secret**. The base64 form is passed to
`app_store_connect_api_key` as `key_content`, so no `.p8` is ever written to
disk. A local `ios/fastlane/AuthKey_<key-id>.p8` still works.

The `metadata` lane keeps the Apple-ID fallback, because it is an interactive
lane run by a human.

## Build number scheme

Both mobile workflows derive the build number as:

```text
SONUS_BUILD_NUMBER = github.run_number * 100 + github.run_attempt
```

`github.run_number` alone is **not** re-run safe: re-running a workflow reuses
the same run number, so a re-run produced a duplicate Play `versionCode` and a
duplicate iOS `CFBundleVersion`, and both stores reject a duplicate.

Monotonicity guarantee: `run_number` increases by one for every new run of a
workflow and never decreases; `run_attempt` starts at 1 and increases by one for
each re-run of a given run. So for any two builds of the same workflow, the later
one has either a larger `run_number` (and therefore a larger product, since
`run_attempt <= 99` is enforced) or the same `run_number` and a larger
`run_attempt`. The value is also strictly greater than every bare `run_number`
previously used, so the counters never go backwards across this change. Each
workflow fails with a clear error if `run_attempt` ever exceeds 99; pass an
explicit `build_number` input in that case.

iOS and Android use the same formula but not the same value — `run_number` is
per-workflow, and the two stores keep independent counters. `build_number` on
either dispatch still overrides everything, which is the path to use when a
version has to be published to both stores with matching numbers.

The Android and iOS workflows always create reviewable signed artifacts first.
Publication is a separate boolean dispatch input and remains behind the protected
environment. Android defaults to the internal track. The iOS upload only sends a
build to App Store Connect for processing/TestFlight; it does not submit an app
version for review or release it to customers.

The Android artifact includes both formats with one checksum manifest:

- `app-release.aab` — publish through Google Play; do not present it as a
  tappable physical-device installer.
- `app-release.apk` — controlled direct-install acceptance build, signed with
  the upload certificate and verified by `apksigner` before artifact upload.

If Play App Signing uses a different app-signing certificate, a device cannot
update between the sideloaded upload-key APK and the Play-served app. Uninstall
the acceptance build before installing from Play; first export any intentionally
kept app-private data because uninstall removes it.

## Protected desktop release inputs

Create a second `desktop-production` environment, also reviewer-gated and
restricted to `main`.

Shared client configuration:

- `SONUS_BACKEND_BASE_URL`
- `SONUS_SUPABASE_URL`
- `SONUS_SUPABASE_ANON_KEY`

Windows Authenticode:

- `WINDOWS_SIGNING_PFX_BASE64`
- `WINDOWS_SIGNING_PFX_PASSWORD`

macOS Developer ID and notarization:

- `MACOS_DEVELOPER_ID_P12_BASE64`
- `MACOS_DEVELOPER_ID_P12_PASSWORD`
- `APPLE_NOTARY_KEY_ID`
- `APPLE_NOTARY_ISSUER_ID`
- `APPLE_NOTARY_API_KEY_P8_BASE64`

Cloudflare R2 publication:

- `R2_ENDPOINT_URL` — `https://<account-id>.r2.cloudflarestorage.com`
- `R2_BUCKET`
- `R2_PUBLIC_BASE_URL` — production custom domain such as
  `https://downloads.sonusauris.app`
- `R2_ACCESS_KEY_ID`
- `R2_SECRET_ACCESS_KEY`

Use an R2 token scoped to object read/write for this one bucket. The workflow
publishes immutable objects under `releases/<version>/`, then replaces the
`latest/` aliases and `latest.json` with `Cache-Control: no-store`. The marketing
site links directly to the R2 custom domain. The Rust backend may return release
metadata or an HTTP redirect, but it must not proxy public installer bytes.

## Release acceptance sequence

1. Merge a green version bump to `main` and confirm unit, emulator, iOS
   Simulator, unsigned iOS, desktop, and release-tooling jobs.
2. Confirm the Argo-managed Kubernetes backend is ready and production Supabase
   passes auth/RLS isolation smoke tests.
3. Dispatch Android with `publish_to_play=false`. Download the complete protected
   artifact, verify `SHA256SUMS`, install `app-release.apk` on physical Android
   devices, and test Wi-Fi loss, reboot, background recording, permissions,
   purchase restore, encrypted sync, retention deletion, and account deletion.
4. Dispatch or upload the accepted `app-release.aab` with
   `publish_to_play=true` on the `internal` track. Promote beyond internal only
   after the cohort passes. Do not upload the APK as the Play artifact.
5. Dispatch iOS with `signed_ipa=true` and `upload_to_app_store=false`; install
   and validate on a physical iPhone. Then upload the same accepted version/build
   to App Store Connect for TestFlight processing.
6. Review client telemetry and traces while testing. Redact secrets, audio
   content, tokens, and user-entered text; validate retention and RLS.
7. Build signed desktop installers with `publish_to_r2=false`, verify signatures,
   notarization, installation, upgrade, and uninstall on clean machines, then
   publish the same version to R2.
8. Only after internal cohorts pass, complete store privacy forms and move to
   closed/external testing. Production promotion remains a human decision.

## GitOps boundary

The app consumes the backend; it does not deploy it. The backend lives in the
Sonus Auris GitOps definitions and all workload, routing, secret-reference, and
revision changes are reviewed there and reconciled by Argo CD. CI builds and
publishes client artifacts but must not perform a direct live-cluster apply.

## Pinned Android build contract

`android/app/build.gradle.kts` pins `compileSdk`, `targetSdk` **and** `minSdk` to
literals rather than inheriting `flutter.*` defaults, so a Flutter or AGP upgrade
cannot silently move the store contract. `minSdk` is 24 (Android 7.0). If a
Flutter upgrade raises its own floor above the pin, the Gradle configuration
fails with an explicit message instead of quietly changing which devices can
install the app; raise the pin deliberately and update this document with it.

R8 is deliberately disabled (`isMinifyEnabled = false`, `isShrinkResources =
false`). The app is mostly Dart behind platform channels plus reflective natives
(`tflite_flutter`, `jni`/`jni_flutter`, in-app purchase, foreground service), so
shrinking the Java side saves little next to the Dart AOT blob while risking a
release-only reflective failure. Consequences to remember:

- There is no `mapping.txt`, so nothing should be passed to Play's deobfuscation
  upload. `build/symbols/` holds **Dart** obfuscation symbols from
  `--split-debug-info` — use `flutter symbolize` with them; they are not an R8
  mapping and uploading them as one yields unusable stacks.
- `android/app/proguard-rules.pro` is retained but currently inert. Enabling R8
  is a separate, testable change: flip both flags, restore the `proguardFiles`
  call, point Play at `build/app/outputs/mapping/release/mapping.txt`, and
  re-run device acceptance before shipping it.

## Toolchain watch list

Current builds are green but emit upstream migration warnings. Several plugins
still apply the legacy Kotlin Gradle plugin, several Apple plugins have not
adopted Swift Package Manager, and `in_app_purchase_storekit` uses StoreKit 1
APIs deprecated on macOS 15. Track these on dependency upgrades so a future
Flutter/Xcode release does not turn a warning into a release-day failure.
