# sonus-auris/sonus-auris-flutter.dart#22 — Reconcile recovered Sonus audit, formal, device-lab, and playback work

head: codex/reconcile-verify-audit-v2-20260825  base: main  author: ORESoftware  updated: 2026-08-29T18:30:24Z
dir: /Users/maca5/codes/.claude-fleet/scratch/merge/sonus-auris_sonus-auris-flutter.dart__22

## conflicted files
- .github/workflows/formal-methods.yml
- integration_test/support/shared_auth_test_client.dart
- lib/main.dart
- lib/src/app/app_controller.dart
- lib/src/app/authenticated_capture_policy.dart
- lib/src/app/session_reauthentication_policy.dart
- lib/src/models/cloud_secrets.dart
- lib/src/services/settings_store.dart
- test/authenticated_capture_policy_test.dart
- test/passwordless_platform_contract_test.dart
- test/session_reauthentication_policy_test.dart
- test/settings_store_auth_test.dart

## base (main) last 8 commits
4018978 Merge pull request #21 from sonus-auris/recovered/verify-complete-audit-20260822
c1186ec Merge origin/main, keeping unique PR work alongside later main hardening.
0c28096 Merge branch 'agent/den-3718-auth-error-visibility'
effac58 feat(playback): tap a clip to play it, and scrub within the window
971c50f chore: ignore tmp/temp and tmp/worktrees (DEN-3956)
a42604a ci: add pre-build JS and Rust source lint
5ea9c0b ci: add pre-build JS and Rust source lint
1c0fb6c docs(review): make the App Review test steps describe the app that exists

## head (codex/reconcile-verify-audit-v2-20260825) last 8 commits
88a8c06 formal: fail closed on unavailable checker runtimes
94275c2 reconcile recovered audit history and harden validation
f703667 feat(playback): tap a clip to play it, and scrub within the window
ac48f8c chore: ignore tmp/temp and tmp/worktrees (DEN-3956)
eafd684 docs(review): make the App Review test steps describe the app that exists
b2fdd68 formal: audit the verification estate, add TLC/Stateright/Kani, enforce in CI
28c8f03 device-lab: add wireless ADB recovery tooling
dfaaac7 audit: harden long-lived async/websocket state machines, add formal models and tests

## merge-base: effac589a44d7734efc38605f7b4055e9bbe7e10

## PR diff stat (merge-base..head)
 lib/src/services/background_capture_service.dart   |   57 -
 lib/src/services/billing_service.dart              |   45 +-
 lib/src/services/on_device_speech_client.dart      |   60 +-
 lib/src/services/playback_session_policy.dart      |   12 +-
 lib/src/services/rust_device_presence_client.dart  |   87 +-
 lib/src/services/segment_index.dart                |    8 +-
 lib/src/services/segment_recorder.dart             |  396 +------
 lib/src/services/settings_store.dart               |    9 -
 .../services/sound_recorder_backend_client.dart    |  118 +--
 .../voice_id/voice_challenge_recorder.dart         |   77 --
 .../services/voice_id/voice_profile_service.dart   |  342 +++---
 .../services/voice_id/voice_unlock_service.dart    |  397 -------
 lib/src/widgets/supabase_auth_form.dart            |    9 +-
 test/app_access_gate_test.dart                     |  115 --
 test/authenticated_capture_policy_test.dart        |   28 +-
 test/backend_version_contract_test.dart            |  115 --
 test/capture_lifecycle_machine_test.dart           |  264 +++++
 test/passwordless_platform_contract_test.dart      |   35 +-
 test/playback_session_policy_test.dart             |   25 +-
 test/playback_timeline_test.dart                   |   40 +-
 test/rust_device_presence_client_test.dart         |  763 -------------
 test/segment_block_identity_test.dart              |  105 --
 test/segment_handoff_timeline_test.dart            |   50 -
 test/session_reauthentication_policy_test.dart     |   30 +-
 test/settings_store_auth_test.dart                 |   40 +-
 test/supabase_device_presence_client_test.dart     |  136 ++-
 test/supabase_telemetry_realtime_client_test.dart  |  201 ++--
 test/support/fake_capture_services.dart            |  456 --------
 test/voice_fingerprint_test.dart                   |   74 +-
 62 files changed, 2790 insertions(+), 5479 deletions(-)

## base diff stat (merge-base..base)
 .github/workflows/formal-methods.yml           |  65 +++
 .github/workflows/source-policy-lint.yml       |  17 +
 apps/console/lib/src/services/auth_client.dart |  14 +-
 formal/README.md                               |  54 +++
 formal/capture_lifecycle.qnt                   | 288 +++++++++++++
 formal/capture_lifecycle_test.qnt              |  79 ++++
 lib/main.dart                                  |  75 +++-
 lib/main_desktop.dart                          | 131 ++++--
 lib/src/app/app_controller.dart                | 462 ++++++++++++++++----
 lib/src/app/app_view_model.dart                |   8 +
 lib/src/app/capture_lifecycle_machine.dart     | 559 +++++++++++++++++++++++++
 test/capture_lifecycle_machine_test.dart       | 264 ++++++++++++
 12 files changed, 1871 insertions(+), 145 deletions(-)

## merge output
Auto-merging .github/workflows/formal-methods.yml
CONFLICT (content): Merge conflict in .github/workflows/formal-methods.yml
Auto-merging integration_test/support/shared_auth_test_client.dart
CONFLICT (content): Merge conflict in integration_test/support/shared_auth_test_client.dart
Auto-merging lib/main.dart
CONFLICT (content): Merge conflict in lib/main.dart
Auto-merging lib/main_desktop.dart
Auto-merging lib/src/app/app_controller.dart
CONFLICT (content): Merge conflict in lib/src/app/app_controller.dart
Auto-merging lib/src/app/authenticated_capture_policy.dart
CONFLICT (content): Merge conflict in lib/src/app/authenticated_capture_policy.dart
Auto-merging lib/src/app/session_reauthentication_policy.dart
CONFLICT (content): Merge conflict in lib/src/app/session_reauthentication_policy.dart
Auto-merging lib/src/models/cloud_secrets.dart
CONFLICT (content): Merge conflict in lib/src/models/cloud_secrets.dart
Auto-merging lib/src/services/settings_store.dart
CONFLICT (content): Merge conflict in lib/src/services/settings_store.dart
Auto-merging test/authenticated_capture_policy_test.dart
CONFLICT (content): Merge conflict in test/authenticated_capture_policy_test.dart
Auto-merging test/passwordless_platform_contract_test.dart
CONFLICT (content): Merge conflict in test/passwordless_platform_contract_test.dart
Auto-merging test/session_reauthentication_policy_test.dart
CONFLICT (content): Merge conflict in test/session_reauthentication_policy_test.dart
Auto-merging test/settings_store_auth_test.dart
CONFLICT (content): Merge conflict in test/settings_store_auth_test.dart
Automatic merge failed; fix conflicts and then commit the result.
