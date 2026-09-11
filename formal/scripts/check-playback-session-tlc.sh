#!/usr/bin/env bash
# Run TLC over formal/tlc/playback_session.tla.
#
# WHY. formal/playback_session.qnt models the same state machine and its own
# header says it "has never been typechecked, run, tested or verified" --
# Quint needs an npm registry this environment cannot reach. This runner
# checks the hand-written TLA+ transcription with the pinned tla2tools jar,
# which needs only java. Agreement between the two is evidence about the
# MODEL; neither is evidence about the Dart. The Dart-level evidence is
# test/playback_session_policy_test.dart.
#
# Three passes, because they need different settings:
#
#   safety     PlaybackSessionSafety, exhaustive, with VIEW Core so the
#              monotone ghosts do not multiply the state graph.
#   witnesses  each expected to be REFUTED, run with NO VIEW -- a ghost that
#              is projected out of the dedup key can hide the very state a
#              witness is trying to reach.
#   negations  one run per switch, with the guard removed. The invariant that
#              guard protects MUST then be refuted; a pass means the negation
#              test has gone stale and proves nothing. formal/VACUITY.md.
#
# Usage:
#   formal/scripts/check-playback-session-tlc.sh              # everything
#   formal/scripts/check-playback-session-tlc.sh safety
#   formal/scripts/check-playback-session-tlc.sh witnesses
#   formal/scripts/check-playback-session-tlc.sh negations
#   formal/scripts/check-playback-session-tlc.sh list
#
# Env: TLC_WORKERS (default auto), TLC_HEAP (default 4g), TLC_TIMEOUT (900/180)
#
# Exit status:
#   0   safety held, every witness was refuted, every negation test refuted
#   1   any of those did not happen
#   2   a required command is missing
#  78   the pinned jar is absent (skipped, not failed)
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
module="playback_session"
spec="$repo_root/formal/tlc/$module.tla"
artifacts_root="$repo_root/.formal-artifacts/tlc/$module"
run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
artifacts="$artifacts_root/$run_id"
jar="${TLA2TOOLS_JAR:-$repo_root/formal/tools/tla2tools.jar}"
workers="${TLC_WORKERS:-auto}"
heap="${TLC_HEAP:-4g}"

readonly EXIT_TOOL_ABSENT=78

note() { printf '%s\n' "$*" >&2; }
fail() { local status="$1"; shift; printf 'error: %s\n' "$*" >&2; exit "$status"; }
need() { command -v "$1" >/dev/null 2>&1 || fail 2 "required command is missing: $1"; }

readonly SAFETY="PlaybackSessionSafety"

# Expected to be REFUTED. The refutation is the reachability proof.
WITNESSES=(
  WLoadingReached
  WPlayingReached
  WPausedReached
  WFailedReached
  WIdleAfterUseReached
  WHeldSeekApplied
  WHeldSeekDropped
  WStaleResultDropped
  WPositionSuppressed
  WSameRequestIgnored
  WEmptyLoadBecameFailure
  WTwoLiveSeeks
  WLoadOutlivesAStop
  WStaleResultArrives
)

# name : switches : invariant that must now be refuted
# The switch column is the FULL constant assignment for that run.
NEGATIONS=(
  "empty_load_guard_removed:EmptyLoadGuard<-FALSE:LoadedHasATimeline"
  "seek_token_guard_removed:SeekTokenGuard<-FALSE:SeekAckMatchesItsSeek"
  "stop_and_phase_guards_removed:StopBumpsGeneration<-FALSE,LoadPhaseGuard<-FALSE:StopPreventsLateInstall"
  "generation_guard_removed:GenerationGuard<-FALSE:NoStaleResultCommits"
)

mode="${1:-all}"

if [[ "$mode" == "list" ]]; then
  printf 'module\t%s\n' "$module"
  printf 'safety\t%s\texhaustive\tVIEW=Core\n' "$SAFETY"
  for w in "${WITNESSES[@]}"; do
    printf 'witness\t%s\texpected-counterexample\tVIEW=none\n' "$w"
  done
  for entry in "${NEGATIONS[@]}"; do
    printf 'negation\t%s\texpected-counterexample\tswitches=%s\n' \
      "${entry##*:}" "$(cut -d: -f2 <<<"$entry")"
  done
  exit 0
fi

need java
need awk
java -version >/dev/null 2>&1 ||
  fail 2 "a java launcher exists, but no runnable Java runtime is installed"
[[ -f "$spec" ]] || fail 2 "missing spec: ${spec#"$repo_root/"}"
if [[ ! -f "$jar" ]]; then
  note "SKIP: tla2tools.jar not found at ${jar#"$repo_root/"}."
  note "      Run formal/scripts/fetch-tla2tools.sh first."
  exit "$EXIT_TOOL_ABSENT"
fi
bash "$repo_root/formal/scripts/fetch-tla2tools.sh" --verify

mkdir -p "$artifacts"
cp "$spec" "$artifacts/"

# Shipped switch values. A negation run overrides one of these.
constants_block() {
  local overrides="${1:-}"
  local -A value=(
    [GenerationGuard]=TRUE
    [StopBumpsGeneration]=TRUE
    [LoadPhaseGuard]=TRUE
    [EmptyLoadGuard]=TRUE
    [SeekTokenGuard]=TRUE
  )
  if [[ -n "$overrides" ]]; then
    local pair
    while IFS= read -r pair; do
      [[ -n "$pair" ]] || continue
      value["${pair%%<-*}"]="${pair##*<-}"
    done < <(tr ',' '\n' <<<"$overrides")
  fi
  local key
  for key in GenerationGuard StopBumpsGeneration LoadPhaseGuard \
             EmptyLoadGuard SeekTokenGuard; do
    printf '%s = %s\n' "$key" "${value[$key]}"
  done
}

# TLC writes beside the module and resolves relative paths from the working
# directory, so every run happens inside the artifacts directory.
run_tlc() {
  local label="$1" invariant="$2" view="$3" overrides="$4" timeout_s="$5"
  local cfg="$artifacts/$label.cfg"
  local log="$artifacts/tlc-$label.log"
  {
    printf '\\* Generated by formal/scripts/check-playback-session-tlc.sh. Do not edit.\n'
    printf 'INIT Init\nNEXT Next\n'
    [[ "$view" == "core" ]] && printf 'VIEW Core\n'
    printf 'INVARIANT %s\n' "$invariant"
    printf 'CONSTANTS\n'
    constants_block "$overrides" | sed 's/^/  /'
    # The generation cap is a modelling bound. Running out of generations is
    # not a deadlock in the app, so checking for one here would report the
    # bound rather than a defect.
    printf 'CHECK_DEADLOCK FALSE\n'
  } > "$cfg"
  local status=0
  ( cd "$artifacts" && timeout "$timeout_s" java -XX:+UseParallelGC "-Xmx$heap" \
      -cp "$jar" tlc2.TLC -workers "$workers" -config "$label.cfg" \
      -metadir "states-$label" "$module" ) > "$log" 2>&1 || status=$?
  printf '%s' "$status"
}

stats() {
  local log="$1" generated distinct depth
  generated=$(awk '/states generated,/ {gsub(",","",$1); print $1}' "$log" | tail -1)
  distinct=$(awk '/distinct states found/ {for (i=1;i<=NF;i++) if ($(i+1)=="distinct") {gsub(",","",$i); print $i}}' "$log" | tail -1)
  depth=$(awk '/The depth of the complete state graph search is/ {gsub("\\.","",$NF); print $NF}' "$log" | tail -1)
  printf 'generated=%s distinct=%s depth=%s' "${generated:-?}" "${distinct:-?}" "${depth:-?}"
}

failures=0

run_safety() {
  local status; status=$(run_tlc "$SAFETY" "$SAFETY" core "" "${TLC_TIMEOUT:-900}")
  local log="$artifacts/tlc-$SAFETY.log"
  if grep -q "Model checking completed. No error has been found." "$log"; then
    printf 'TLC %-34s HELD exhaustively | %s\n' "$SAFETY" "$(stats "$log")"
    return 0
  fi
  printf 'TLC %-34s FAILED (exit %s) -- see %s\n' "$SAFETY" "$status" \
    "${log#"$repo_root/"}"
  grep -m1 -A2 "is violated" "$log" | sed 's/^/    /' || true
  return 1
}

run_refutation() {
  local label="$1" invariant="$2" view="$3" overrides="$4" what="$5"
  run_tlc "$label" "$invariant" "$view" "$overrides" "${TLC_TIMEOUT:-180}" >/dev/null
  local log="$artifacts/tlc-$label.log"
  if grep -q "Invariant $invariant is violated" "$log"; then
    local trace; trace=$(grep -c '^State [0-9]*:' "$log" || true)
    printf 'TLC %-34s REFUTED as expected | trace=%s states\n' "$label" "$trace"
    return 0
  fi
  if [[ "$what" == "witness" ]]; then
    printf 'TLC %-34s UNREACHABLE -- not a success. The situation this\n' "$label"
    printf '    witness names is never reached, so every invariant about it is\n'
    printf '    holding vacuously. See formal/VACUITY.md.\n'
  else
    printf 'TLC %-34s GUARD NOT LOAD-BEARING -- not a success. Removing the\n' "$label"
    printf '    guard did NOT refute %s, so that invariant is\n' "$invariant"
    printf '    not evidence the guard does anything. See formal/VACUITY.md.\n'
  fi
  return 1
}

if [[ "$mode" == "all" || "$mode" == "safety" ]]; then
  run_safety || failures=$((failures + 1))
fi

if [[ "$mode" == "all" || "$mode" == "witnesses" ]]; then
  for w in "${WITNESSES[@]}"; do
    run_refutation "$w" "$w" none "" witness || failures=$((failures + 1))
  done
fi

if [[ "$mode" == "all" || "$mode" == "negations" ]]; then
  for entry in "${NEGATIONS[@]}"; do
    label="${entry%%:*}"
    rest="${entry#*:}"
    overrides="${rest%%:*}"
    invariant="${rest##*:}"
    run_refutation "$label" "$invariant" none "$overrides" negation \
      || failures=$((failures + 1))
  done
fi

printf '\n%d check(s) failed. Evidence: %s\n' "$failures" \
  "${artifacts#"$repo_root/"}"
printf 'Exhaustive WITHIN the bounds in the module header (3 generations, 2 seek\n'
printf 'tokens, 4 timelines, 6 probe positions) and silent outside them.\n'
printf 'formal/tlc/playback_session.tla is the authority on what each property\n'
printf 'means and which line of playback_session_policy.dart it abstracts.\n'
exit $(( failures > 0 ? 1 : 0 ))
