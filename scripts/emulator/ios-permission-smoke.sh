#!/usr/bin/env bash
# iOS Simulator permission/lifecycle evidence for the Sonus Auris Flutter app.
#
# This verifies the operating-system grant survives process termination, an
# in-place app update, and a simulator reboot. It intentionally does not claim
# that Simulator proves physical microphone quality, thermal behavior, or a
# 24/72-hour real-device soak.
#
# Usage: ios-permission-smoke.sh <Runner.app> <simulator-device-type-id>
set -euo pipefail

APP_BUNDLE="${1:?usage: ios-permission-smoke.sh <Runner.app> <device-type-id>}"
DEVICE_TYPE_ID="${2:?usage: ios-permission-smoke.sh <Runner.app> <device-type-id>}"
BUNDLE_ID="${SONUS_IOS_BUNDLE_ID:-com.ores.audioDashcam}"
EVIDENCE_DIR="${IOS_SIM_EVIDENCE_DIR:-ios-simulator-evidence}"

mkdir -p "$EVIDENCE_DIR"
exec > >(tee "$EVIDENCE_DIR/run.log") 2>&1

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Runner app bundle not found: $APP_BUNDLE" >&2
  exit 1
fi

xcrun simctl list runtimes -j > "$EVIDENCE_DIR/runtimes.json"
xcrun simctl list devicetypes -j > "$EVIDENCE_DIR/device-types.json"

RUNTIME_ID="$(python3 - "$EVIDENCE_DIR/runtimes.json" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)

runtimes = [
    runtime
    for runtime in data.get("runtimes", [])
    if runtime.get("isAvailable")
    and str(runtime.get("identifier", "")).startswith(
        "com.apple.CoreSimulator.SimRuntime.iOS-"
    )
]
if not runtimes:
    raise SystemExit("No available iOS Simulator runtime")

def version_key(runtime):
    version = str(runtime.get("version") or runtime.get("name") or "")
    return tuple(int(part) for part in re.findall(r"\d+", version))

print(max(runtimes, key=version_key)["identifier"])
PY
)"

python3 - "$EVIDENCE_DIR/device-types.json" "$DEVICE_TYPE_ID" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
requested = sys.argv[2]
identifiers = {item.get("identifier") for item in data.get("devicetypes", [])}
if requested not in identifiers:
    raise SystemExit(f"Simulator device type is unavailable: {requested}")
PY

PROFILE_NAME="${DEVICE_TYPE_ID##*.}"
DEVICE_NAME="Sonus-Auris-${PROFILE_NAME}-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
UDID="$(xcrun simctl create "$DEVICE_NAME" "$DEVICE_TYPE_ID" "$RUNTIME_ID")"
echo "created $DEVICE_NAME ($UDID) on $RUNTIME_ID"
printf '%s\n' "$UDID" > "$EVIDENCE_DIR/udid.txt"
printf '%s\n' "$RUNTIME_ID" > "$EVIDENCE_DIR/runtime-id.txt"
printf '%s\n' "$DEVICE_TYPE_ID" > "$EVIDENCE_DIR/device-type-id.txt"

cleanup() {
  collect_logs || true
  xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true
  xcrun simctl delete "$UDID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

TCC_DB="$HOME/Library/Developer/CoreSimulator/Devices/$UDID/data/Library/TCC/TCC.db"

boot_device() {
  xcrun simctl boot "$UDID" >/dev/null 2>&1 || true
  xcrun simctl bootstatus "$UDID" -b
}

collect_logs() {
  xcrun simctl spawn "$UDID" log show \
    --style compact \
    --last 15m \
    --predicate 'process == "Runner" OR eventMessage CONTAINS[c] "com.ores.audioDashcam"' \
    > "$EVIDENCE_DIR/runner.log" 2>&1 || true
  xcrun simctl io "$UDID" screenshot "$EVIDENCE_DIR/final.png" >/dev/null 2>&1 || true
}

# Output is schema-qualified so auth_value=1 (restricted/unknown) can never be
# mistaken for the legacy `allowed=1` representation.
permission_record() {
  [[ -f "$TCC_DB" ]] || return 1
  local columns value
  columns="$(sqlite3 "$TCC_DB" 'pragma table_info(access);')"
  if grep -q '|auth_value|' <<< "$columns"; then
    value="$(sqlite3 "$TCC_DB" \
      "select auth_value from access where service='kTCCServiceMicrophone' and client='$BUNDLE_ID' limit 1;")"
    [[ -n "$value" ]] && printf 'auth_value:%s\n' "$value"
    return
  fi
  if grep -q '|allowed|' <<< "$columns"; then
    value="$(sqlite3 "$TCC_DB" \
      "select allowed from access where service='kTCCServiceMicrophone' and client='$BUNDLE_ID' limit 1;")"
    [[ -n "$value" ]] && printf 'allowed:%s\n' "$value"
    return
  fi
  return 1
}

is_allowed_record() {
  case "$1" in
    auth_value:2|allowed:1) return 0 ;;
    *) return 1 ;;
  esac
}

assert_microphone_allowed() {
  local phase="$1"
  local record=""
  for _ in {1..10}; do
    record="$(permission_record 2>/dev/null || true)"
    [[ -n "$record" ]] && break
    sleep 1
  done
  printf '%s\n' "$record" > "$EVIDENCE_DIR/microphone-$phase.txt"
  if is_allowed_record "$record"; then
    echo "  ✓ microphone authorization persisted at $phase (TCC=$record)"
    return 0
  fi
  echo "  ✗ microphone authorization missing at $phase (TCC=${record:-none})" >&2
  return 1
}

launch_and_assert_alive() {
  local phase="$1"
  local launch_output pid
  launch_output="$(xcrun simctl launch "$UDID" "$BUNDLE_ID" 2>&1)"
  printf '%s\n' "$launch_output" | tee "$EVIDENCE_DIR/launch-$phase.txt"
  pid="$(sed -E 's/.*: ([0-9]+)$/\1/' <<< "$launch_output" | tail -1)"
  if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
    echo "  ✗ could not parse app pid at $phase" >&2
    return 1
  fi
  sleep 8
  if ! xcrun simctl spawn "$UDID" /bin/kill -0 "$pid" >/dev/null 2>&1; then
    echo "  ✗ app process exited at $phase (pid $pid)" >&2
    collect_logs
    return 1
  fi
  echo "  ✓ app alive at $phase (pid $pid)"
}

echo "== boot + clean permission state =="
boot_device
xcrun simctl install "$UDID" "$APP_BUNDLE"
xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" app \
  > "$EVIDENCE_DIR/app-container.txt"
xcrun simctl privacy "$UDID" reset microphone "$BUNDLE_ID" >/dev/null 2>&1 || \
  xcrun simctl privacy "$UDID" reset all "$BUNDLE_ID"
initial_record="$(permission_record 2>/dev/null || true)"
printf '%s\n' "$initial_record" > "$EVIDENCE_DIR/microphone-before-grant.txt"
if is_allowed_record "$initial_record"; then
  echo "  ✗ microphone unexpectedly authorized after reset" >&2
  exit 1
fi
echo "  ✓ microphone starts unapproved"

echo "== grant once + launch =="
xcrun simctl privacy "$UDID" grant microphone "$BUNDLE_ID"
assert_microphone_allowed after-grant
launch_and_assert_alive after-grant
xcrun simctl io "$UDID" screenshot "$EVIDENCE_DIR/after-grant.png"

echo "== process terminate + relaunch without another grant =="
xcrun simctl terminate "$UDID" "$BUNDLE_ID"
launch_and_assert_alive after-process-relaunch
assert_microphone_allowed after-process-relaunch

echo "== in-place app update + relaunch without another grant =="
xcrun simctl terminate "$UDID" "$BUNDLE_ID"
xcrun simctl install "$UDID" "$APP_BUNDLE"
launch_and_assert_alive after-update
assert_microphone_allowed after-update

echo "== simulator reboot + relaunch without another grant =="
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl shutdown "$UDID"
boot_device
launch_and_assert_alive after-reboot
assert_microphone_allowed after-reboot

collect_logs
if grep -Eiq 'Terminating app due to uncaught exception|Fatal error:|EXC_CRASH' \
  "$EVIDENCE_DIR/runner.log"; then
  echo "  ✗ crash signature found in Runner logs" >&2
  exit 1
fi

echo "IOS SIMULATOR PERMISSION/LIFECYCLE SMOKE TEST PASSED"
