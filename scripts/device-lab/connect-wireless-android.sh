#!/usr/bin/env bash
# Establish and verify an adb-over-TLS wireless link to a physical Android
# handset, following docs/device-testing.md > "Android: full wireless debugging,
# no cable ever".
#
# Like scripts/device-lab/android-attached-smoke.sh, this harness is
# non-destructive. It pairs, connects, and reads properties. It never installs,
# never touches app data, never mutates runtime permissions, never clears the
# shared log buffer, and never detaches an adb target it did not itself select.
#
# Usage:
#   connect-wireless-android.sh pair --pair-host <ip:port> --pair-code <123456>
#   connect-wireless-android.sh connect [--host <ip:port>]
#   connect-wireless-android.sh --self-test
#
# Everything a human reads goes to stderr. The verified adb serial is the only
# thing written to stdout, and is therefore also its last line, so a caller can
# capture it directly:
#
#   serial="$(bash scripts/device-lab/connect-wireless-android.sh connect)"
#   ANDROID_SERIAL="$serial" bash scripts/device-lab/android-attached-smoke.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
EVIDENCE_DIR="${SONUS_DEVICE_LAB_DIR:-$ROOT/build/device-lab/android-wireless-$STAMP}"
LINK_TIMEOUT="${SONUS_ANDROID_WIRELESS_TIMEOUT:-30}"
MDNS_ATTEMPTS="${SONUS_ANDROID_MDNS_ATTEMPTS:-3}"
ENV_HOST="${SONUS_ANDROID_WIRELESS_HOST:-}"
MODE="connect"
HOST_FLAG=""
PAIR_HOST=""
PAIR_CODE=""
SELF_TEST=0
SELF_TEST_FAILURES=0

WIRELESS_SCREEN="Settings > System > Developer options > Wireless debugging"
PAIRING_SCREEN="$WIRELESS_SCREEN > Pair device with pairing code"

note() {
  printf '%s\n' "$*" >&2
}

fail() {
  local status="$1"
  shift
  printf '%s\n' "$*" >&2
  exit "$status"
}

usage() {
  cat <<'USAGE'
Usage:
  connect-wireless-android.sh pair --pair-host <ip:port> --pair-code <123456> [--host <ip:port>]
  connect-wireless-android.sh connect [--host <ip:port>]
  connect-wireless-android.sh --self-test

Modes:
  pair      First-time trust. Read the pairing IP:PORT and the six-digit code off
            the phone under Wireless debugging > Pair device with pairing code,
            then attach using the separate connect port. The pairing persists
            across reboots; the connect port does not.
  connect   Subsequent runs. Discovers the connect port over mDNS
            (_adb-tls-connect._tcp), or takes --host, or SONUS_ANDROID_WIRELESS_HOST.

Environment:
  SONUS_ANDROID_WIRELESS_HOST       fallback ip:port when mDNS is unhelpful
  SONUS_ANDROID_WIRELESS_TIMEOUT    seconds to wait for state=device (default 30)
  SONUS_ANDROID_MDNS_ATTEMPTS       mDNS discovery attempts (default 3)
  SONUS_DEVICE_LAB_DIR              evidence directory
USAGE
}

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Required command is missing: $1" >&2
    exit 2
  }
}

# ---------------------------------------------------------------------------
# Pure helpers. Every function below is a deterministic text transform with no
# adb, no device, and no filesystem access, so --self-test can exercise all of
# the parsing and classification logic on a machine with no Android tooling.
# ---------------------------------------------------------------------------

# True when a serial has the IP:PORT shape adb uses for a wireless target.
host_port_serial() {
  local candidate="${1-}"
  [[ "$candidate" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{1,5}$ ]]
}

# The evidence transport keyword implied by a serial's shape.
transport_for_serial() {
  if host_port_serial "${1-}"; then
    printf 'adb-tls-wireless\n'
  else
    printf 'usb\n'
  fi
}

# Connect targets this script is willing to hand to `adb connect`: an
# <ip-or-host>:<port> pair, or an mDNS instance name as documented in the
# runbook (`adb connect <instance-name>._adb-tls-connect._tcp`).
valid_connect_target() {
  local candidate="${1-}"
  [[ "$candidate" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}$ ]] && return 0
  [[ "$candidate" == *._adb-tls-connect._tcp ]] && return 0
  return 1
}

pairing_code_is_valid() {
  [[ "${1-}" =~ ^[0-9]{6}$ ]]
}

# stdin: `adb mdns services` output.
# stdout: one host:port per advertised _adb-tls-connect._tcp instance, in
# discovery order, deduplicated. The pairing service is deliberately excluded --
# its port is ephemeral and is not connectable.
mdns_connect_targets() {
  awk '
    /_adb-tls-connect\._tcp/ {
      for (index_field = 1; index_field <= NF; index_field++) {
        if ($index_field ~ /^[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]+$/) {
          if (!seen[$index_field]++) {
            print $index_field
          }
          break
        }
      }
    }
  '
}

# $1: `adb mdns check` output. $2: its exit status.
mdns_backend_ready() {
  local text="${1-}"
  local status="${2-}"
  [[ "$status" == "0" ]] || return 1
  case "$text" in
    *unavailable*|*ERROR*|*error*|*"not supported"*) return 1 ;;
    "") return 1 ;;
    *) return 0 ;;
  esac
}

# $1: serial. stdin: `adb devices` output. stdout: the adb state, or nothing.
device_state() {
  local serial="${1-}"
  awk -v serial="$serial" 'NR > 1 && $1 == serial { print $2; exit }'
}

# Mirror of classify_probe() in resolve-physical-android.py: a target is
# physical only when the serial is not an emulator serial and ro.kernel.qemu
# reads back empty, 0, or false.
# $1: serial. $2: getprop exit status. $3: raw getprop output.
classify_target() {
  local serial="${1-}"
  local status="${2-}"
  local raw="${3-}"
  local value
  if [[ "$serial" == emulator-* ]]; then
    printf 'emulator\n'
    return 0
  fi
  if [[ "$status" != "0" ]]; then
    printf 'unverified\n'
    return 0
  fi
  value="$(printf '%s' "$raw" | tr -d '\r' | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "$value" in
    1|true) printf 'emulator\n' ;;
    ''|0|false) printf 'physical\n' ;;
    *) printf 'unverified\n' ;;
  esac
}

# adb connect exits 0 even when it could not attach, so classify its text.
classify_connect_output() {
  local text="${1-}"
  case "$text" in
    *"failed to connect"*|*"cannot connect"*|*"unable to connect"*|*refused*)
      printf 'failed\n' ;;
    *"already connected to"*) printf 'already-connected\n' ;;
    *"connected to"*) printf 'connected\n' ;;
    *) printf 'failed\n' ;;
  esac
}

classify_pair_output() {
  local text="${1-}"
  case "$text" in
    *"Successfully paired"*|*"successfully paired"*) printf 'paired\n' ;;
    *) printf 'failed\n' ;;
  esac
}

# Target precedence: an explicit --host beats the environment, which beats mDNS.
# $1: --host value. $2: environment value. $3: newline-separated mDNS candidates.
choose_connect_target() {
  local explicit="${1-}"
  local env_host="${2-}"
  local discovered="${3-}"
  local first
  if [[ -n "$explicit" ]]; then
    printf '%s\n' "$explicit"
    return 0
  fi
  if [[ -n "$env_host" ]]; then
    printf '%s\n' "$env_host"
    return 0
  fi
  first="$(printf '%s\n' "$discovered" | sed '/^[[:space:]]*$/d' | head -n 1)"
  [[ -n "$first" ]] || return 1
  printf '%s\n' "$first"
}

no_target_message() {
  cat <<MESSAGE
No _adb-tls-connect._tcp service was discovered and no host was supplied.
On the handset open:
  $WIRELESS_SCREEN
Switch Wireless debugging on, accept the prompt for this Wi-Fi network, and read
the "IP address & Port" shown on that screen. Then rerun as:
  bash scripts/device-lab/connect-wireless-android.sh connect --host <ip:port>
If the handset has never been paired with this Mac, open:
  $PAIRING_SCREEN
and run the pair mode first with the IP:PORT and the six-digit code that dialog
shows (that port is the pairing port, and it is not the connect port):
  bash scripts/device-lab/connect-wireless-android.sh pair --pair-host <ip:port> --pair-code <123456>
Remember the connect port rotates on every reboot and whenever Wireless
debugging is toggled, while the pairing itself persists.
MESSAGE
}

# ---------------------------------------------------------------------------
# Self-test
# ---------------------------------------------------------------------------

expect_equal() {
  local label="$1"
  local expected="$2"
  local actual="$3"
  if [[ "$expected" != "$actual" ]]; then
    printf 'self-test mismatch [%s]: expected <%s>, got <%s>\n' \
      "$label" "$expected" "$actual" >&2
    SELF_TEST_FAILURES=$((SELF_TEST_FAILURES + 1))
  fi
}

expect_true() {
  local label="$1"
  shift
  if ! "$@"; then
    printf 'self-test mismatch [%s]: expected success\n' "$label" >&2
    SELF_TEST_FAILURES=$((SELF_TEST_FAILURES + 1))
  fi
}

expect_false() {
  local label="$1"
  shift
  if "$@"; then
    printf 'self-test mismatch [%s]: expected failure\n' "$label" >&2
    SELF_TEST_FAILURES=$((SELF_TEST_FAILURES + 1))
  fi
}

self_test() {
  local mdns_one mdns_many mdns_none devices_fixture
  local output status

  mdns_one="$(printf '%s\n' \
    'List of discovered mdns services' \
    'adb-39061FDJH00P8T-vWTMTr	_adb-tls-connect._tcp	192.168.1.42:37021')"
  mdns_many="$(printf '%s\n' \
    'List of discovered mdns services' \
    'adb-39061FDJH00P8T-vWTMTr	_adb-tls-pairing._tcp	192.168.1.42:41234' \
    'adb-39061FDJH00P8T-vWTMTr	_adb-tls-connect._tcp	192.168.1.42:37021' \
    'adb-9A271FDEE003TQ-KpQz1s	_adb-tls-connect._tcp	192.168.1.77:45113' \
    'adb-9A271FDEE003TQ-KpQz1s	_adb-tls-connect._tcp	192.168.1.77:45113')"
  mdns_none="$(printf '%s\n' \
    'List of discovered mdns services' \
    'adb-39061FDJH00P8T-vWTMTr	_adb-tls-pairing._tcp	192.168.1.42:41234')"
  devices_fixture="$(printf '%s\n' \
    'List of devices attached' \
    '192.168.1.42:37021	device product:raven model:Pixel_6_Pro device:raven transport_id:2' \
    'emulator-5554	device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 transport_id:3' \
    '0A111FDD4000GT	unauthorized' \
    '192.168.1.77:45113	offline')"

  # mDNS parsing: one service, several services, none.
  expect_equal 'mdns/single' '192.168.1.42:37021' \
    "$(printf '%s\n' "$mdns_one" | mdns_connect_targets)"
  expect_equal 'mdns/multiple' \
    "$(printf '%s\n' '192.168.1.42:37021' '192.168.1.77:45113')" \
    "$(printf '%s\n' "$mdns_many" | mdns_connect_targets)"
  expect_equal 'mdns/pairing-only' '' \
    "$(printf '%s\n' "$mdns_none" | mdns_connect_targets)"
  expect_equal 'mdns/empty' '' "$(printf '' | mdns_connect_targets)"

  # mDNS backend readiness.
  expect_true 'mdns/backend-ready' mdns_backend_ready 'mdns daemon version [10102]' 0
  expect_false 'mdns/backend-unavailable' mdns_backend_ready 'ERROR: mdns daemon unavailable' 0
  expect_false 'mdns/backend-status' mdns_backend_ready 'mdns daemon version [10102]' 1
  expect_false 'mdns/backend-empty' mdns_backend_ready '' 0

  # Target precedence.
  expect_equal 'target/explicit-wins' '10.0.0.5:5555' \
    "$(choose_connect_target '10.0.0.5:5555' '10.0.0.9:5555' '192.168.1.42:37021')"
  expect_equal 'target/environment-second' '10.0.0.9:5555' \
    "$(choose_connect_target '' '10.0.0.9:5555' '192.168.1.42:37021')"
  expect_equal 'target/mdns-last' '192.168.1.42:37021' \
    "$(choose_connect_target '' '' "$(printf '%s\n' '192.168.1.42:37021' '192.168.1.77:45113')")"
  status=0
  choose_connect_target '' '' '' >/dev/null || status=$?
  expect_equal 'target/none' '1' "$status"

  # adb devices parsing.
  expect_equal 'devices/wireless' 'device' \
    "$(printf '%s\n' "$devices_fixture" | device_state '192.168.1.42:37021')"
  expect_equal 'devices/unauthorized' 'unauthorized' \
    "$(printf '%s\n' "$devices_fixture" | device_state '0A111FDD4000GT')"
  expect_equal 'devices/offline' 'offline' \
    "$(printf '%s\n' "$devices_fixture" | device_state '192.168.1.77:45113')"
  expect_equal 'devices/absent' '' \
    "$(printf '%s\n' "$devices_fixture" | device_state '192.168.9.9:1234')"
  expect_equal 'devices/header-is-not-a-serial' '' \
    "$(printf '%s\n' "$devices_fixture" | device_state 'List')"

  # Physical vs emulator classification.
  expect_equal 'classify/wireless-empty' 'physical' \
    "$(classify_target '192.168.1.42:37021' 0 '')"
  expect_equal 'classify/wireless-zero' 'physical' \
    "$(classify_target '192.168.1.42:37021' 0 '0
')"
  expect_equal 'classify/wireless-false' 'physical' \
    "$(classify_target '192.168.1.42:37021' 0 'false')"
  expect_equal 'classify/usb' 'physical' "$(classify_target '0A111FDD4000GT' 0 '')"
  expect_equal 'classify/emulator-serial' 'emulator' \
    "$(classify_target 'emulator-5554' 0 '')"
  expect_equal 'classify/emulator-property' 'emulator' \
    "$(classify_target '127.0.0.1:5555' 0 '1')"
  expect_equal 'classify/emulator-property-true' 'emulator' \
    "$(classify_target '127.0.0.1:5555' 0 'true')"
  expect_equal 'classify/probe-failed' 'unverified' \
    "$(classify_target '192.168.1.42:37021' 1 '')"
  expect_equal 'classify/probe-garbage' 'unverified' \
    "$(classify_target '192.168.1.42:37021' 0 'unexpected')"

  # Serial shape and transport keyword.
  expect_true 'shape/wireless' host_port_serial '192.168.1.42:37021'
  expect_false 'shape/usb' host_port_serial '0A111FDD4000GT'
  expect_false 'shape/emulator' host_port_serial 'emulator-5554'
  expect_false 'shape/no-port' host_port_serial '192.168.1.42'
  expect_equal 'transport/wireless' 'adb-tls-wireless' \
    "$(transport_for_serial '192.168.1.42:37021')"
  expect_equal 'transport/usb' 'usb' "$(transport_for_serial '0A111FDD4000GT')"
  expect_true 'accept/host-port' valid_connect_target '192.168.1.42:37021'
  expect_true 'accept/mdns-instance' valid_connect_target 'adb-39061FDJH00P8T-vWTMTr._adb-tls-connect._tcp'
  expect_false 'accept/bare-ip' valid_connect_target '192.168.1.42'
  expect_false 'accept/empty' valid_connect_target ''

  # Pairing code shape.
  expect_true 'pair-code/six-digits' pairing_code_is_valid '123456'
  expect_false 'pair-code/short' pairing_code_is_valid '12345'
  expect_false 'pair-code/letters' pairing_code_is_valid '12345a'

  # adb connect / adb pair result classification, including idempotent reconnect.
  expect_equal 'connect/fresh' 'connected' \
    "$(classify_connect_output 'connected to 192.168.1.42:37021')"
  expect_equal 'connect/idempotent' 'already-connected' \
    "$(classify_connect_output 'already connected to 192.168.1.42:37021')"
  expect_equal 'connect/failed' 'failed' \
    "$(classify_connect_output 'failed to connect to 192.168.1.42:37021')"
  expect_equal 'connect/refused' 'failed' \
    "$(classify_connect_output 'cannot connect to 192.168.1.42:37021: Connection refused')"
  expect_equal 'connect/empty' 'failed' "$(classify_connect_output '')"
  expect_equal 'pair/ok' 'paired' \
    "$(classify_pair_output 'Successfully paired to 192.168.1.42:41234 [guid=adb-39061FDJH00P8T-vWTMTr]')"
  expect_equal 'pair/failed' 'failed' \
    "$(classify_pair_output 'Failed: wrong password')"

  # The operator-facing failure text has to name the screen on the handset.
  output="$(no_target_message)"
  case "$output" in
    *"$WIRELESS_SCREEN"*) ;;
    *)
      printf 'self-test mismatch [message/screen]: guidance omits the phone screen\n' >&2
      SELF_TEST_FAILURES=$((SELF_TEST_FAILURES + 1))
      ;;
  esac

  if (( SELF_TEST_FAILURES > 0 )); then
    printf 'wireless Android connect self-test failed: %s mismatch(es)\n' \
      "$SELF_TEST_FAILURES" >&2
    return 1
  fi
  printf 'wireless Android connect self-test passed: mDNS parsing + target precedence + adb devices states + emulator exclusion + qemu probe + transport keyword + idempotent reconnect\n'
  return 0
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

require_value() {
  local flag="$1"
  local count="$2"
  (( count >= 2 )) || fail 2 "$flag requires a value."
}

while (( $# > 0 )); do
  case "$1" in
    pair|connect)
      MODE="$1"
      shift
      ;;
    --host)
      require_value --host "$#"
      HOST_FLAG="$2"
      shift 2
      ;;
    --pair-host)
      require_value --pair-host "$#"
      PAIR_HOST="$2"
      shift 2
      ;;
    --pair-code)
      require_value --pair-code "$#"
      PAIR_CODE="$2"
      shift 2
      ;;
    --self-test)
      SELF_TEST=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unrecognized argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if (( SELF_TEST == 1 )); then
  self_test
  exit $?
fi

# ---------------------------------------------------------------------------
# Live flow
# ---------------------------------------------------------------------------

need adb
need shasum

mkdir -p "$EVIDENCE_DIR"

pairing_performed=false
discovery=explicit-flag

if [[ "$MODE" == "pair" ]]; then
  [[ -n "$PAIR_HOST" ]] || fail 2 "pair mode requires --pair-host <ip:port> from $PAIRING_SCREEN"
  [[ -n "$PAIR_CODE" ]] || fail 2 "pair mode requires --pair-code <123456> from $PAIRING_SCREEN"
  valid_connect_target "$PAIR_HOST" \
    || fail 2 "The pairing host must look like 192.168.1.42:41234. Read it from $PAIRING_SCREEN"
  pairing_code_is_valid "$PAIR_CODE" \
    || fail 2 "The pairing code is the six-digit number shown on $PAIRING_SCREEN"

  note "== pair =="
  note "Keep the pairing dialog open on the handset; its port is valid only while it is."
  pair_status=0
  pair_output="$(adb pair "$PAIR_HOST" "$PAIR_CODE" 2>&1)" || pair_status=$?
  pair_output="${pair_output//$PAIR_CODE/<redacted-pairing-code>}"
  note "$pair_output"
  if [[ "$(classify_pair_output "$pair_output")" != "paired" || "$pair_status" != "0" ]]; then
    fail 4 "Pairing was refused. Reopen $PAIRING_SCREEN, read the current IP:PORT and the fresh six-digit code, and rerun immediately while that dialog is still showing."
  fi
  pairing_performed=true
  note "Paired. The trust persists across reboots; only the connect port rotates."
fi

# Discover the connect port. Explicit flag beats the environment beats mDNS.
mdns_candidates=""
if [[ -z "$HOST_FLAG" && -z "$ENV_HOST" ]]; then
  discovery=mdns
  note "== discover _adb-tls-connect._tcp =="
  check_status=0
  check_output="$(adb mdns check 2>&1)" || check_status=$?
  if ! mdns_backend_ready "$check_output" "$check_status"; then
    note "adb's mDNS backend is unavailable; restarting the server with the Open Screen backend."
    adb kill-server >/dev/null 2>&1 || true
    ADB_MDNS_OPENSCREEN=1 adb start-server >/dev/null 2>&1 || true
  fi
  attempt=1
  while (( attempt <= MDNS_ATTEMPTS )); do
    mdns_candidates="$(adb mdns services 2>/dev/null | mdns_connect_targets || true)"
    [[ -z "$mdns_candidates" ]] || break
    attempt=$((attempt + 1))
    sleep 2
  done
elif [[ -z "$HOST_FLAG" ]]; then
  discovery=environment
fi

TARGET="$(choose_connect_target "$HOST_FLAG" "$ENV_HOST" "$mdns_candidates")" || {
  no_target_message >&2
  exit 3
}

candidate_count="$(printf '%s\n' "$mdns_candidates" | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' ')"
if [[ "$discovery" == "mdns" && "$candidate_count" != "1" ]]; then
  note "Discovered $candidate_count _adb-tls-connect._tcp services; using the first. Pass --host <ip:port> to pick another."
fi

valid_connect_target "$TARGET" \
  || fail 2 "Not a usable wireless target: $TARGET. Expected <ip:port> as shown on $WIRELESS_SCREEN"

# ---------------------------------------------------------------------------
# Connect, then verify rather than assume.
# ---------------------------------------------------------------------------

note "== connect =="
initial_state="$(adb devices | device_state "$TARGET" || true)"
if [[ "$initial_state" == "device" ]]; then
  link_state=already-connected
  note "Already attached; no pairing and no reconnect needed."
else
  connect_status=0
  connect_output="$(adb connect "$TARGET" 2>&1)" || connect_status=$?
  note "$connect_output"
  link_state="$(classify_connect_output "$connect_output")"
  if [[ "$link_state" == "failed" || "$connect_status" != "0" ]]; then
    fail 5 "adb could not attach to $TARGET. Open $WIRELESS_SCREEN, check the handset is on this Wi-Fi and that the switch is on, and re-read the IP address & Port -- the connect port changes on every reboot and whenever Wireless debugging is toggled. If the handset is not listed under Paired devices, run the pair mode first."
  fi
fi

wait_for_device_state() {
  local serial="$1"
  local limit="$2"
  local deadline
  local state
  deadline=$((SECONDS + limit))
  while :; do
    state="$(adb devices | device_state "$serial" || true)"
    if [[ "$state" == "device" ]]; then
      printf '%s\n' "$state"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      printf '%s\n' "${state:-missing}"
      return 1
    fi
    sleep 1
  done
}

note "== verify =="
observed_state=""
if ! observed_state="$(wait_for_device_state "$TARGET" "$LINK_TIMEOUT")"; then
  case "$observed_state" in
    unauthorized)
      fail 3 "$TARGET is unauthorized. Unlock the handset and accept the wireless debugging prompt on $WIRELESS_SCREEN, then rerun." ;;
    offline)
      fail 3 "$TARGET is offline. Over Wi-Fi this almost always means the radio slept or the port rotated: wake the handset, re-open $WIRELESS_SCREEN, and rerun with the port shown there." ;;
    *)
      fail 3 "$TARGET never reached state=device within ${LINK_TIMEOUT}s. Re-read the IP address & Port on $WIRELESS_SCREEN and rerun." ;;
  esac
fi

if [[ "$TARGET" == emulator-* ]]; then
  fail 3 "This harness targets a physical handset and refuses emulator serials. Use scripts/emulator/permission-smoke.sh for the emulator matrix."
fi

qemu_status=0
qemu_raw="$(adb -s "$TARGET" shell getprop ro.kernel.qemu 2>/dev/null)" || qemu_status=$?
classification="$(classify_target "$TARGET" "$qemu_status" "$qemu_raw")"
case "$classification" in
  physical) ;;
  emulator)
    fail 3 "$TARGET reports an emulator runtime. The wireless device lab targets a physical handset only." ;;
  *)
    fail 3 "$TARGET could not be verified as physical (ro.kernel.qemu was unreadable). Wake the handset, keep it on this Wi-Fi, and rerun." ;;
esac

transport="$(transport_for_serial "$TARGET")"
if [[ "$transport" != "adb-tls-wireless" ]]; then
  transport=adb-tls-wireless
fi
if host_port_serial "$TARGET"; then
  target_shape=ip-port
else
  target_shape=mdns-instance
fi

target_fingerprint="$(printf '%s' "$TARGET" | shasum -a 256 | awk '{print substr($1, 1, 12)}')"
{
  echo "status=passed"
  echo "mode=$MODE"
  echo "transport=$transport"
  echo "link_state=$link_state"
  echo "discovery=$discovery"
  echo "target_fingerprint=$target_fingerprint"
  echo "target_shape=$target_shape"
  echo "physical_verified=true"
  echo "emulator_refused=true"
  echo "pairing_performed=$pairing_performed"
  echo "pairing_code_recorded=false"
  echo "other_targets_detached=false"
  echo "app_data_cleared=false"
  echo "permissions_mutated=false"
  echo "log_buffer_cleared=false"
} > "$EVIDENCE_DIR/wireless-link.txt"

{
  echo "manufacturer=$(adb -s "$TARGET" shell getprop ro.product.manufacturer | tr -d '\r')"
  echo "model=$(adb -s "$TARGET" shell getprop ro.product.model | tr -d '\r')"
  echo "android_release=$(adb -s "$TARGET" shell getprop ro.build.version.release | tr -d '\r')"
  echo "sdk=$(adb -s "$TARGET" shell getprop ro.build.version.sdk | tr -d '\r')"
  echo "transport=$transport"
} > "$EVIDENCE_DIR/wireless-device.txt"

note "WIRELESS ANDROID LINK VERIFIED ($link_state, transport=$transport)"
note "Evidence: $EVIDENCE_DIR"
note "Next: ANDROID_SERIAL=\"\$serial\" bash scripts/device-lab/android-attached-smoke.sh"
printf '%s\n' "$TARGET"
