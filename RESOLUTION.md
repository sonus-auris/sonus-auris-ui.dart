Criss-cross history: this branch (codex/reconcile-verify-audit-v2, 2026-08-25) and PR #21
(recovered/verify-complete-audit-20260822, merged to main 2026-08-28 as "Merge origin/main, keeping unique PR
work alongside later main hardening") are two reconciliations of the same recovered Sonus audit work. For
every conflicted file main's version is the later, richer reconciliation: the 9 policy/model/store/test files
differ from this PR's only by extra doc comments and extra test cases on main; the main.dart /
app_controller.dart / formal-methods.yml hunks on main already contain this PR's fresh-sign-in-home and
settings-sync behaviour plus the newer AccountAccessGate / voice-unlock routing and live-handoff messaging.
Kept main's side for all 12 conflicted files. Everything this PR adds that main lacks merged without
conflict and is kept: the recovered audit history record, the async/websocket state-machine hardening with
formal models (TLC/Stateright/Kani) and tests, the device-lab wireless ADB tooling, the clip playback/scrub
feature, and the App Review docs. Gated with `flutter analyze`.
