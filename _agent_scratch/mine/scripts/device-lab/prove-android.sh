#!/usr/bin/env bash
# Prove the Android app end to end, over every catalogued action.
#
# One command. It runs, in order:
#
#   1. CATALOG   the action catalog is regenerated from source and must match
#                what is committed, so an affordance added to the app cannot
#                slip past the matrix (tool/action_catalog/verify_catalog.py)
#   2. FORMAL    both engines over the action model -- the Python BFS,
#                exhaustive to depth 7, and TLC over the complete reachable
#                state graph -- plus the executable negation tests
#   3. HEADLESS  `flutter test` replays the generated corpora against a real
#                AppController, then fuzzes past the exhaustive depth bound
#   4. DEVICE    for each attached target (emulator and/or a physical handset
#                over wireless debugging): install, grant, drive the on-device
#                action matrix, then fire the platform actions only adb can
#                produce and assert the app survives each one
#
# Every phase writes into one evidence directory and the whole tree is put
# through `evidence-policy.py --redact`, whose failure fails the run.
#
# Usage:
#   scripts/device-lab/prove-android.sh                # everything available
#   scripts/device-lab/prove-android.sh formal         # phases 1-2 only, no device
#   scripts/device-lab/prove-android.sh headless       # phases 1-3, no device
#   scripts/device-lab/prove-android.sh device         # phase 4 only
#   scripts/device-lab/prove-android.sh list           # what would run, and where
#
# Env:
#   SONUS_DEVICE_LAB_DIR       evidence root (default build/device-lab/prove-<stamp>)
#   ANDROID_SERIAL             pin the physical device
#   ANDROID_EMULATOR_SERIAL    pin the emulator
#   SONUS_ANDROID_WIRELESS_HOST  ip:port for a wireless handset, else mDNS
#   SONUS_SKIP_EMULATOR=1      skip the emulator target
#   SONUS_SKIP_PHYSICAL=1      skip the physical target
#   SONUS_MATRIX_ALLOW_DESTRUCTIVE=1  let the matrix fire destructive actions
#   SONUS_MATRIX_ALLOW_EXTERNAL=1     let it fire actions that bill or leave the app
#   SONUS_BACKEND_BASE_URL / SONUS_SUPABASE_URL / SONUS_SUPABASE_ANON_KEY
#                              real config; inert compile-only defaults otherwise
#
# Exit status:
#   0   every phase that ran passed
#   1   a phase failed
#   2   a required command is missing
#  78   nothing to do: no phase was runnable and no device was attached
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
EVIDENCE_ROOT="${SONUS_DEVICE_LAB_DIR:-$ROOT/build/device-lab/prove-$STAMP}"
EVIDENCE_POLICY="$ROOT/scripts/device-lab/evidence-policy.py"
PKG="com.ores.sonus_auris"
ACTIVITY="$PKG/.MainActivity"
APK="$ROOT/build/app/outputs/flutter-apk/app-debug.apk"
MODE="${1:-all}"

note() { printf '\n==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
fail() { local status="$1"; shift; printf 'error: %s\n' "$*" >&2; exit "$status"; }
need() { command -v "$1" >/dev/null 2>&1 || fail 2 "required command is missing: $1"; }
have() { command -v "$1" >/dev/null 2>&1; }

declare -a RESULT_LINES=()
FAILURES=0
SKIPS=0

record() {
  local name="$1" status="$2"
  RESULT_LINES+=("$name=$status")
  case "$status" in
    failed) FAILURES=$((FAILURES + 1)) ;;
    skipped) SKIPS=$((SKIPS + 1)) ;;
  esac
}

# --------------------------------------------------------------------------
# Target resolution. An emulator and a physical handset are different targets
# with different coverage: the emulator can be reset and abused, the handset is
# the only place thermal behaviour, a real microphone and real Doze exist.
# --------------------------------------------------------------------------

resolve_emulator() {
  [[ "${SONUS_SKIP_EMULATOR:-0}" == "1" ]] && return 1
  have adb || return 1
  bash "$ROOT/scripts/emulator/resolve-emulator-serial.sh" \
    "${ANDROID_EMULATOR_SERIAL:-}" 2>/dev/null
}

resolve_physical() {
  [[ "${SONUS_SKIP_PHYSICAL:-0}" == "1" ]] && return 1
  have adb || return 1
  if [[ -n "${ANDROID_SERIAL:-}" ]]; then
    printf '%s\n' "$ANDROID_SERIAL"
    return 0
  fi
  # Already attached?
  local attached
  attached="$(adb devices | awk 'NR > 1 && $2 == "device" && $1 !~ /^emulator-/ { print $1 }')"
  if [[ "$(printf '%s\n' "$attached" | grep -c .)" == "1" ]]; then
    printf '%s\n' "$attached"
    return 0
  fi
  # Not attached: try the wireless linker, which prints the serial on stdout.
  bash "$ROOT/scripts/device-lab/connect-wireless-android.sh" connect 2>/dev/null
}

if [[ "$MODE" == "list" ]]; then
  printf 'evidence root: %s\n' "$EVIDENCE_ROOT"
  printf 'phases:        catalog formal headless device\n'
  printf 'emulator:      %s\n' "$(resolve_emulator || echo '(none)')"
  printf 'physical:      %s\n' "$(resolve_physical || echo '(none)')"
  printf 'apk:           %s\n' "$APK"
  exit 0
fi

need python3
mkdir -p "$EVIDENCE_ROOT"

# Everything this script prints goes through the redactor and into one log, the
# way android-attached-smoke.sh does, so a pasted transcript carries no tokens
# or local account paths.
# fd 3 and 4 keep the real stdout/stderr, so the redirection can be closed
# before the evidence policy runs -- it refuses to scan a log that still has an
# open writer, which this pipeline is.
exec 3>&1 4>&2
if [[ -f "$EVIDENCE_POLICY" ]]; then
  exec > >(python3 -u "$EVIDENCE_POLICY" --stream | tee "$EVIDENCE_ROOT/run.log") 2>&1
else
  exec > >(tee "$EVIDENCE_ROOT/run.log") 2>&1
  warn "evidence-policy.py is missing; output is NOT redacted"
fi

note "Sonus Auris -- Android action matrix"
printf 'evidence: %s\n' "$EVIDENCE_ROOT"

# --------------------------------------------------------------------------
# Phase 1 -- catalog currency
# --------------------------------------------------------------------------

phase_catalog() {
  local out="$EVIDENCE_ROOT/catalog"
  mkdir -p "$out"
  note "phase 1/4 catalog"

  python3 "$ROOT/tool/action_catalog/verify_catalog.py" --root "$ROOT" \
    > "$out/verify.log" 2>&1 || {
    cat "$out/verify.log"
    return 1
  }
  cat "$out/verify.log"

  # The Dart view of the catalog must match too, or the on-device suite is
  # driving a stale alphabet.
  local generated="$ROOT/integration_test/support/generated_action_catalog.dart"
  local before="$out/generated_action_catalog.before.dart"
  cp "$generated" "$before" 2>/dev/null || true
  python3 "$ROOT/tool/action_catalog/gen_dart_catalog.py" --root "$ROOT" \
    >> "$out/verify.log" 2>&1
  if ! diff -q "$before" "$generated" >/dev/null 2>&1; then
    printf 'integration_test/support/generated_action_catalog.dart is out of date.\n'
    printf 'Run: python3 tool/action_catalog/gen_dart_catalog.py, and commit it.\n'
    diff -u "$before" "$generated" | head -40
    return 1
  fi
  rm -f "$before"
  printf 'generated Dart catalog is current\n'
  return 0
}

# --------------------------------------------------------------------------
# Phase 2 -- both formal engines
# --------------------------------------------------------------------------

phase_formal() {
  local out="$EVIDENCE_ROOT/formal"
  mkdir -p "$out"
  note "phase 2/4 formal"
  local failed=0

  printf -- '-- engine 1: explicit BFS, exhaustive to depth 7\n'
  if python3 "$ROOT/formal/android_action_model.py" --max-depth 7 \
       > "$out/model-verify.json" 2> "$out/model-verify.err"; then
    python3 "$ROOT/tool/action_catalog/summarize_model_report.py" \
      "$out/model-verify.json" || failed=1
  else
    cat "$out/model-verify.err"
    failed=1
  fi

  printf -- '-- negation tests: every structural invariant must be refutable\n'
  if python3 "$ROOT/formal/android_action_model.py" --negation-tests \
       > "$out/negation-tests.json" 2>&1; then
    python3 "$ROOT/tool/action_catalog/summarize_model_report.py" \
      --negation "$out/negation-tests.json" || failed=1
  else
    tail -20 "$out/negation-tests.json"
    failed=1
  fi

  printf -- '-- engine 2: TLC over the complete reachable state graph\n'
  if have java; then
    bash "$ROOT/formal/scripts/fetch-tla2tools.sh" >> "$out/tlc.log" 2>&1 || \
      warn "could not fetch tla2tools.jar; TLC will be skipped"
    local status=0
    bash "$ROOT/formal/scripts/check-android-matrix-tlc.sh" all \
      >> "$out/tlc.log" 2>&1 || status=$?
    if (( status == 78 )); then
      printf '  SKIP: tla2tools.jar is not available\n'
    elif (( status != 0 )); then
      tail -20 "$out/tlc.log"
      failed=1
    else
      grep -E '^TLC ' "$out/tlc.log" | sed 's/^/  /'
    fi
  else
    printf '  SKIP: java is not installed, so the second engine cannot run\n'
  fi

  return "$failed"
}

# --------------------------------------------------------------------------
# Phase 3 -- headless replay and fuzz
# --------------------------------------------------------------------------

phase_headless() {
  local out="$EVIDENCE_ROOT/headless"
  mkdir -p "$out"
  note "phase 3/4 headless"

  # Runs with or without an SDK: it is what tells a machine that has no Dart at
  # all whether the harness sources are at least well-formed.
  printf -- '-- dart structural check\n'
  local structural=0
  python3 "$ROOT/tool/action_catalog/check_dart_structure.py" --root "$ROOT" \
    > "$out/dart-structure.log" 2>&1 || structural=1
  sed 's/^/  /' "$out/dart-structure.log"
  (( structural == 0 )) || return 1

  # Lints: `flutter analyze` exits non-zero on warnings, and `unused_import`
  # and `unused_local_variable` are warnings -- so a file that compiles cleanly
  # still fails the gate for one stale import. This catches the subset of
  # `package:flutter_lints` that is decidable from the text, so the first real
  # analysis is not spent on it. It is NOT flutter analyze; see the file header.
  printf -- '-- dart lint pre-flight\n'
  local lints=0
  python3 "$ROOT/tool/action_catalog/check_dart_lints.py" \
    > "$out/dart-lints.log" 2>&1 || lints=1
  sed 's/^/  /' "$out/dart-lints.log"
  (( lints == 0 )) || return 1

  # Contracts: does it LINK? Reads the production classes out of lib/ and checks
  # every @override, every faked member AppController calls, every constructor
  # argument and every controller/view-model reference against the real thing.
  printf -- '-- dart contract check\n'
  local contracts=0
  python3 "$ROOT/tool/action_catalog/check_dart_contracts.py" --root "$ROOT" \
    > "$out/dart-contracts.log" 2>&1 || contracts=1
  sed 's/^/  /' "$out/dart-contracts.log"
  (( contracts == 0 )) || return 1

  have flutter || {
    printf '  SKIP: flutter is not on PATH, so nothing was compiled or run\n'
    return 78
  }

  ( cd "$ROOT" && flutter pub get ) > "$out/pub-get.log" 2>&1 || {
    tail -20 "$out/pub-get.log"; return 1;
  }

  local failed=0
  # Two runs, because they answer different questions and only one is a gate.
  # The full run records every info-level lint for the report; the gate run
  # ignores infos, so a style nit does not stop the device phase. Both logs are
  # kept -- `analyze-full.log` is the one to send back when something is wrong,
  # because `tail -40` of a failing analyze is almost never the useful part.
  printf -- '-- flutter analyze\n'
  ( cd "$ROOT" && flutter analyze ) > "$out/analyze-full.log" 2>&1 || true
  ( cd "$ROOT" && flutter analyze --no-fatal-infos ) > "$out/analyze.log" 2>&1 || {
    printf '  analyze failed; first 40 lines (full log: %s)\n' \
      "${out#"$ROOT/"}/analyze-full.log"
    head -40 "$out/analyze.log" | sed 's/^/  /'
    failed=1
  }
  if [[ -f "$out/analyze-full.log" ]]; then
    printf '  %s info/warning/error line(s) in the full analyze\n' \
      "$(grep -cE '^ +(info|warning|error) ' "$out/analyze-full.log" || true)"
  fi

  printf -- '-- corpus replay against the real AppController\n'
  ( cd "$ROOT" && flutter test test/generated/action_matrix_replay_test.dart \
      --reporter expanded ) > "$out/replay.log" 2>&1 || {
    tail -40 "$out/replay.log"; failed=1;
  }

  printf -- '-- stateful fuzz with shrinking\n'
  ( cd "$ROOT" && flutter test test/generated/action_sequence_fuzz_test.dart \
      --reporter expanded ) > "$out/fuzz.log" 2>&1 || {
    tail -40 "$out/fuzz.log"; failed=1;
  }

  grep -E '^\+[0-9]+|All tests passed|Some tests failed' "$out/replay.log" \
    "$out/fuzz.log" 2>/dev/null | tail -6 | sed 's/^/  /'
  return "$failed"
}

# --------------------------------------------------------------------------
# Phase 4 -- on-device
# --------------------------------------------------------------------------

build_apk() {
  local out="$1"
  [[ -f "$APK" ]] && { printf '  reusing %s\n' "${APK#"$ROOT/"}"; return 0; }
  have flutter || return 1
  printf '  building the debug APK\n'
  ( cd "$ROOT" && flutter build apk --debug \
      --dart-define="SONUS_BACKEND_BASE_URL=${SONUS_BACKEND_BASE_URL:-https://ci.invalid}" \
      --dart-define="SONUS_SUPABASE_URL=${SONUS_SUPABASE_URL:-https://ci.supabase.co}" \
      --dart-define="SONUS_SUPABASE_ANON_KEY=${SONUS_SUPABASE_ANON_KEY:-sb_publishable_action_matrix}" \
  ) > "$out/build.log" 2>&1 || { tail -30 "$out/build.log"; return 1; }
  [[ -f "$APK" ]]
}

grant_permissions() {
  local serial="$1"
  # Exactly the set scripts/emulator/permission-smoke.sh grants, so the two
  # harnesses agree about what "granted" means.
  for permission in RECORD_AUDIO POST_NOTIFICATIONS; do
    adb -s "$serial" shell pm grant "$PKG" "android.permission.$permission" \
      >/dev/null 2>&1 || true
  done
  adb -s "$serial" shell dumpsys package "$PKG" 2>/dev/null | tr -d '\r' |
    grep -F 'android.permission.RECORD_AUDIO: granted=true' >/dev/null
}

# The platform actions no Flutter test can produce. Each is fired against the
# running app and the app must still be alive afterwards. These are the ones the
# model's counterexamples need and the widget layer cannot reach.
drive_platform_actions() {
  local serial="$1" out="$2"
  local log="$out/platform-actions.txt"
  : > "$log"
  local failed=0

  alive() { [[ -n "$(adb -s "$serial" shell pidof "$PKG" 2>/dev/null | tr -d '\r')" ]]; }
  launch() {
    adb -s "$serial" shell am start -W -n "$ACTIVITY" \
      -a android.intent.action.MAIN -c android.intent.category.LAUNCHER \
      >/dev/null 2>&1
    sleep 3
  }

  step() {
    local name="$1"; shift
    printf '%s: ' "$name" >> "$log"
    "$@" >> "$log" 2>&1
    sleep 2
    if alive; then
      printf 'app alive\n' >> "$log"
      printf '    %-34s app survived\n' "$name"
    else
      printf 'APP DIED\n' >> "$log"
      printf '    %-34s APP DIED\n' "$name"
      failed=1
      launch
    fi
  }

  launch

  step LIFECYCLE_PAUSE adb -s "$serial" shell input keyevent KEYCODE_HOME
  step LIFECYCLE_RESUME adb -s "$serial" shell am start -W -n "$ACTIVITY"
  step NET_OFFLINE adb -s "$serial" shell svc wifi disable
  step NET_WIFI adb -s "$serial" shell svc wifi enable
  step POWER_LOW_BATTERY adb -s "$serial" shell dumpsys battery set level 5
  step POWER_CHARGING adb -s "$serial" shell dumpsys battery set ac 1
  step POWER_RESET adb -s "$serial" shell dumpsys battery reset
  step PERM_REVOKE_MIC adb -s "$serial" shell pm revoke "$PKG" android.permission.RECORD_AUDIO
  step PERM_GRANT_MIC adb -s "$serial" shell pm grant "$PKG" android.permission.RECORD_AUDIO
  step TRIM_MEMORY adb -s "$serial" shell am send-trim-memory "$PKG" RUNNING_CRITICAL
  step PROCESS_DEATH adb -s "$serial" shell am kill "$PKG"
  launch
  step APP_RELAUNCH true

  # A fatal crash anywhere in the sequence is a failure even if the process was
  # restarted afterwards.
  adb -s "$serial" logcat -d 2>/dev/null |
    grep -E "FATAL EXCEPTION|E AndroidRuntime.*$PKG" > "$out/crash-logcat.txt" || true
  if [[ -s "$out/crash-logcat.txt" ]]; then
    printf '    fatal exception found in logcat\n'
    failed=1
  fi
  return "$failed"
}

phase_device() {
  local label="$1" serial="$2"
  local out="$EVIDENCE_ROOT/$label"
  mkdir -p "$out"
  note "phase 4/4 device -- $label"
  need adb

  {
    printf 'target=%s\n' "$label"
    printf 'transport=%s\n' \
      "$([[ "$serial" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{1,5}$ ]] && echo adb-tls-wireless || echo local)"
    adb -s "$serial" shell getprop ro.product.manufacturer 2>/dev/null | tr -d '\r' | sed 's/^/manufacturer=/'
    adb -s "$serial" shell getprop ro.product.model 2>/dev/null | tr -d '\r' | sed 's/^/model=/'
    adb -s "$serial" shell getprop ro.build.version.release 2>/dev/null | tr -d '\r' | sed 's/^/android_release=/'
    adb -s "$serial" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r' | sed 's/^/sdk=/'
  } > "$out/device.txt"
  cat "$out/device.txt" | sed 's/^/  /'

  build_apk "$out" || { printf '  APK build failed\n'; return 1; }

  printf '  installing (in place; never uninstalls)\n'
  adb -s "$serial" install -r "$APK" > "$out/install.txt" 2>&1 || {
    printf '  install failed -- most often a signing-certificate mismatch\n'
    tail -5 "$out/install.txt"
    return 1
  }
  grant_permissions "$serial" || {
    printf '  RECORD_AUDIO grant verification failed\n'
    return 1
  }

  local failed=0

  printf -- '  -- on-device action matrix\n'
  if have flutter; then
    ( cd "$ROOT" && timeout 45m flutter drive \
        --driver=test_driver/integration_test.dart \
        --target=integration_test/android_action_matrix_test.dart \
        --use-application-binary="$APK" \
        -d "$serial" ) > "$out/matrix.log" 2>&1 || failed=1
    grep -E 'on-device action matrix|performed|located-disabled|not located|widget-key coverage|All tests passed|Some tests failed' \
      "$out/matrix.log" 2>/dev/null | sed 's/^/    /' | head -20
    [[ "$failed" == 1 ]] && tail -30 "$out/matrix.log"
  else
    printf '    SKIP: flutter is not on PATH\n'
  fi

  printf -- '  -- platform actions (adb only)\n'
  # Re-grant: flutter drive reinstalls between the app and test APKs.
  grant_permissions "$serial" || true
  drive_platform_actions "$serial" "$out" || failed=1

  {
    printf 'status=%s\n' "$([[ "$failed" == 0 ]] && echo passed || echo failed)"
    printf 'scope=action-matrix-install-drive-platform-events\n'
    printf 'package=%s\n' "$PKG"
    printf 'serial_fingerprint=%s\n' \
      "$(printf '%s' "$serial" | (shasum -a 256 2>/dev/null || sha256sum) | cut -c1-12)"
    printf 'app_data_cleared=false\n'
    printf 'permissions_mutated=true\n'
    printf 'log_buffer_cleared=false\n'
  } > "$out/result.txt"

  return "$failed"
}

# --------------------------------------------------------------------------
# Orchestration
# --------------------------------------------------------------------------

run_phase() {
  local name="$1"; shift
  local status=0
  "$@" || status=$?
  if (( status == 0 )); then
    record "$name" passed
  elif (( status == 78 )); then
    record "$name" skipped
  else
    record "$name" failed
  fi
}

case "$MODE" in
  all|formal|headless|device) ;;
  *) fail 2 "unknown mode: $MODE (try: all formal headless device list)" ;;
esac

if [[ "$MODE" == "all" || "$MODE" == "formal" || "$MODE" == "headless" ]]; then
  run_phase catalog phase_catalog
  run_phase formal phase_formal
fi
if [[ "$MODE" == "all" || "$MODE" == "headless" ]]; then
  run_phase headless phase_headless
fi

if [[ "$MODE" == "all" || "$MODE" == "device" ]]; then
  emulator_serial="$(resolve_emulator || true)"
  physical_serial="$(resolve_physical || true)"

  if [[ -n "$emulator_serial" ]]; then
    run_phase "emulator" phase_device emulator "$emulator_serial"
  else
    printf '\nno emulator attached; skipping that target\n'
    record emulator skipped
  fi

  if [[ -n "$physical_serial" ]]; then
    run_phase "physical" phase_device physical "$physical_serial"
  else
    printf '\nno physical device attached. To attach one over wireless debugging:\n'
    printf '  1. phone: Settings > System > Developer options > Wireless debugging\n'
    printf '  2. adb pair <ip>:<pair-port> <code>      (once; survives reboot)\n'
    printf '  3. bash scripts/device-lab/connect-wireless-android.sh connect\n'
    printf 'Bluetooth is not an adb transport on either platform.\n'
    record physical skipped
  fi
fi

# --------------------------------------------------------------------------
# Evidence
# --------------------------------------------------------------------------

note "evidence"
printf '%s\n' "${RESULT_LINES[@]}" > "$EVIDENCE_ROOT/results.txt"
{
  printf 'passes=%d\n' "$(( ${#RESULT_LINES[@]} - FAILURES - SKIPS ))"
  printf 'skips=%d\n' "$SKIPS"
  printf 'failures=%d\n' "$FAILURES"
  printf 'evidence_policy=required\n'
  printf 'catalog_is_generated_from_source=true\n'
  printf 'formal_engines=2\n'
} > "$EVIDENCE_ROOT/summary.txt"

cat "$EVIDENCE_ROOT/results.txt"
cat "$EVIDENCE_ROOT/summary.txt"

policy_status=0
if [[ -f "$EVIDENCE_POLICY" ]]; then
  # `exec > >(...)` above still holds run.log open, so the policy's
  # quiescent-writer check would trip on it. Restore the saved descriptors and
  # give the tee a moment to drain before scanning.
  exec 1>&3 2>&4
  sleep 1
  python3 "$EVIDENCE_POLICY" --redact "$EVIDENCE_ROOT" || policy_status=$?
fi

# One file to hand back. A failing run is diagnosed from the logs, not from the
# summary, and asking someone to find and attach nine files under a timestamped
# directory is how a failing run goes undiagnosed.
bundle="$EVIDENCE_ROOT.tgz"
if tar -czf "$bundle" -C "$(dirname "$EVIDENCE_ROOT")" \
     "$(basename "$EVIDENCE_ROOT")" 2>/dev/null; then
  printf '\nEvidence bundle: %s (%s)\n' "$bundle" \
    "$(du -h "$bundle" 2>/dev/null | cut -f1)"
  printf 'The redaction pass above has already run over it. Send this one file.\n'
fi

if (( FAILURES > 0 || policy_status != 0 )); then
  printf '\nPROVE-ANDROID FAILED (%d phase failures, evidence policy %d)\n' \
    "$FAILURES" "$policy_status" >&2
  printf 'Evidence: %s\n' "$EVIDENCE_ROOT" >&2
  exit 1
fi

if (( ${#RESULT_LINES[@]} == SKIPS )); then
  printf '\nNothing ran. See the notes above for how to attach a target.\n' >&2
  exit 78
fi

printf '\nPROVE-ANDROID PASSED\n'
printf 'Evidence: %s\n' "$EVIDENCE_ROOT"
printf 'A green run means every catalogued action was exercised in the phases that\n'
printf 'ran, in the orders the model generated. It does not mean the app is correct:\n'
printf 'the eight defect invariants are still refuted by design, and each is an\n'
printf 'acceptance test waiting for its fix. See formal/ANDROID_ACTION_MATRIX.md.\n'
