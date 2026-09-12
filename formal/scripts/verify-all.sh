#!/usr/bin/env bash
#
# Run every formal checker this repository has, skip cleanly (with a named
# reason) when a tool is absent, and print a matrix at the end.
#
# ---------------------------------------------------------------------------
# NO CHECKER HAS BEEN RUN THROUGH THIS SCRIPT.
#
# It was written in an environment with no network: quint, Apalache, TLC,
# stateright and Kani could none of them be fetched or installed. What HAS been
# run against it:
#
#   bash -n formal/scripts/verify-all.sh        (syntax)
#   formal/scripts/verify-all.sh list           (manifest parsing, tool probe)
#
# so the manifest plan and the tool detection are exercised; every `step_*`
# function below is not. Nothing this script would print may be quoted as a
# result until it has actually printed it.
# ---------------------------------------------------------------------------
#
# Relationship to flags-2-env/scripts/formal-check.sh, which is the house
# convention for a multi-tool formal setup. This script keeps its shape --
# `set -euo pipefail`, a repo_root computed from BASH_SOURCE, a positional mode
# argument, per-tool `command -v` detection, a shared timeout guard -- and
# changes exactly one thing on purpose:
#
#   flags-2-env FAILS when a tool is missing ("cbmc is required; run this
#   command through nix develop"), because it is always run inside a nix shell
#   that guarantees the tool.
#
#   This script SKIPS with a named reason, because it is meant to be runnable
#   on a laptop with only Node installed, in a CI job with only Java, and in a
#   nix shell with everything -- and because the deliverable is a matrix that
#   distinguishes "checked and passed" from "not checked at all". A skip is
#   reported, counted, and visible in the matrix; it is never silent.
#
# Usage:
#   formal/scripts/verify-all.sh [all|list|manifests|quint|apalache|tlc|playback-tlc|stateright|kani|retention|upload-gen|concurrency|span-contract|android-matrix|android-matrix-tlc]
#
# Exit status: non-zero if any checker FAILED. Skips do not fail the run by
# default; set STRICT=1 to make a skip a failure, which is what a release gate
# should do.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mode=${1:-all}

readonly step_timeout=3600
readonly kill_grace=15
readonly artifacts_dir="$repo_root/.formal-artifacts"

# --------------------------------------------------------------------------
# Matrix accumulation
# --------------------------------------------------------------------------
matrix_tool=()
matrix_scope=()
matrix_status=()
matrix_note=()
skip_reason=""

record() {
  matrix_tool+=("$1")
  matrix_scope+=("$2")
  matrix_status+=("$3")
  matrix_note+=("$4")
}

# A step function returns 0 (pass), 78 (absent -- it must set `skip_reason`
# first), or anything else (fail).
readonly EXIT_TOOL_ABSENT=78

run_step() {
  local tool=$1 scope=$2 fn=$3
  echo
  echo "############################################################"
  echo "# $tool -- $scope"
  echo "############################################################"
  skip_reason=""
  local status=0
  set +e
  "$fn"
  status=$?
  set -e
  case "$status" in
    0)
      record "$tool" "$scope" PASS ""
      ;;
    "$EXIT_TOOL_ABSENT")
      echo "SKIP: ${skip_reason:-no reason given}"
      record "$tool" "$scope" SKIP "${skip_reason:-no reason given}"
      ;;
    *)
      record "$tool" "$scope" FAIL "exit $status"
      ;;
  esac
}

absent() {
  skip_reason=$*
  return "$EXIT_TOOL_ABSENT"
}

have() { command -v "$1" >/dev/null 2>&1; }

require_python() {
  have python3 || { absent "python3 is not installed"; return $?; }
  python3 -c 'import tomllib' 2>/dev/null ||
    { absent "python3 >= 3.11 is required for tomllib; found $(python3 --version 2>&1)"; return $?; }
}

require_timeout() {
  have timeout || { absent "GNU timeout is not installed"; return $?; }
}

require_java() {
  have java || { absent "java is not installed; the manifests pin java = \"21\""; return $?; }
  java -version >/dev/null 2>&1 || {
    absent "a java launcher exists, but no runnable Java runtime is installed"
    return $?
  }
}

guard() {
  timeout --signal=TERM --kill-after="${kill_grace}s" "${step_timeout}s" "$@"
}

# --------------------------------------------------------------------------
# Manifest plan. One line per Quint model.
# --------------------------------------------------------------------------
plan_file="$artifacts_dir/verify-all-plan.psv"

emit_plan() {
  python3 - "$repo_root" <<'PY'
import pathlib
import sys
import tomllib

repo_root = pathlib.Path(sys.argv[1])
rows = []
problems = []

for manifest in sorted((repo_root / "formal").glob("*.toml")):
    try:
        data = tomllib.loads(manifest.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001
        problems.append(f"{manifest.name}: not valid TOML: {exc}")
        continue
    if data.get("language") != "quint" or "spec" not in data:
        continue

    for key in ("model", "main", "spec"):
        if not data.get(key):
            problems.append(f"{manifest.name}: `{key}` is required")

    verification = data.get("verification") or {}
    cross = verification.get("cross_check") or {}
    if not cross:
        problems.append(
            f"{manifest.name}: no [verification.cross_check]. Every model must "
            f"name its second engine, or say in that table why it has none."
        )

    simulation = data.get("simulation") or {}
    rows.append(
        "|".join(
            [
                str(manifest.relative_to(repo_root)),
                str(data.get("model", "")),
                str(data.get("spec", "")),
                str(data.get("tests", "")),
                str(data.get("main", "")),
                ",".join(data.get("invariants") or []),
                ",".join(data.get("defect_invariants") or []),
                ",".join(data.get("witnesses") or []),
                str(simulation.get("max_samples", 10000)),
                str(simulation.get("max_steps", 30)),
                str(verification.get("max_steps", 12)),
                ",".join(verification.get("temporal") or []),
                str((data.get("toolchain") or {}).get("quint", "")),
            ]
        )
    )

if problems:
    for line in problems:
        print(f"manifest problem: {line}", file=sys.stderr)
    raise SystemExit(1)
if not rows:
    print("no Quint manifests found under formal/", file=sys.stderr)
    raise SystemExit(1)
print("\n".join(rows))
PY
}

quint_pkg() {
  local pinned=$1
  if [[ -n "${QUINT_PACKAGE:-}" ]]; then
    printf '%s\n' "$QUINT_PACKAGE"
  elif [[ -n "$pinned" ]]; then
    printf '%s\n' "@informalsystems/quint@$pinned"
  else
    printf '%s\n' "@informalsystems/quint"
  fi
}

# --------------------------------------------------------------------------
# Steps
# --------------------------------------------------------------------------

# Manifest validity, mirroring flags-2-env's `run_manifest`. This one is not
# skippable in spirit -- a broken manifest is a failure, not an absent tool --
# but it still needs python, so it can report absence.
step_manifests() {
  require_python || return $?
  mkdir -p "$artifacts_dir"
  echo "==> Manifests under formal/"
  emit_plan >"$plan_file"
  local count
  count=$(wc -l <"$plan_file" | tr -d ' ')
  echo "$count Quint model(s), each declaring [verification.cross_check]"
  cut -d '|' -f2 "$plan_file" | sed 's/^/  /'
}

step_quint() {
  require_python || return $?
  require_timeout || return $?
  have npx || { absent "npx (Node.js) is not installed; the manifests pin node = \"22\""; return $?; }
  [[ -s "$plan_file" ]] || { absent "the manifest step did not produce a plan"; return $?; }

  local out="$artifacts_dir/quint"
  mkdir -p "$out"
  local failures=0

  local manifest model spec tests main invariants defects witnesses samples sim_steps verify_steps temporal pinned
  # A non-whitespace delimiter is intentional. Bash collapses adjacent tab
  # delimiters under IFS rules, which used to shift every field after an empty
  # `defect_invariants` or `temporal` column into the wrong variable.
  while IFS='|' read -r manifest model spec tests main invariants defects witnesses samples sim_steps verify_steps temporal pinned; do
    local pkg
    pkg=$(quint_pkg "$pinned")

    echo "==> quint typecheck: $spec"
    guard npx --yes --package="$pkg" quint typecheck "$repo_root/$spec" \
      2>&1 | tee "$out/$main.typecheck.log" || failures=$((failures + 1))

    if [[ -n "$tests" && -f "$repo_root/$tests" ]]; then
      echo "==> quint typecheck: $tests"
      guard npx --yes --package="$pkg" quint typecheck "$repo_root/$tests" \
        2>&1 | tee "$out/$main.tests.typecheck.log" || failures=$((failures + 1))

      echo "==> quint test: $tests"
      guard npx --yes --package="$pkg" quint test "$repo_root/$tests" \
        --main="${main}_test" --match='.*Test$' \
        2>&1 | tee "$out/$main.test.log" || failures=$((failures + 1))
    fi

    # Randomized exploration of the aggregate invariant, with the witnesses as
    # reachability obligations. A witness that cannot be reached is as much a
    # defect as a failed invariant -- both model docs say so explicitly.
    local first_invariant=${invariants%%,*}
    if [[ -n "$first_invariant" ]]; then
      echo "==> quint run: $main --invariant=$first_invariant"
      local -a witness_args=()
      if [[ -n "$witnesses" ]]; then
        witness_args+=(--witnesses)
        local witness
        while IFS= read -r witness; do
          [[ -n "$witness" ]] && witness_args+=("$witness")
        done < <(tr ',' '\n' <<<"$witnesses")
      fi
      guard npx --yes --package="$pkg" quint run "$repo_root/$spec" \
        --main="$main" \
        --max-samples="$samples" \
        --max-steps="$sim_steps" \
        --invariant="$first_invariant" \
        "${witness_args[@]}" \
        2>&1 | tee "$out/$main.run.log" || failures=$((failures + 1))

      # ------------------------------------------------------------------
      # ANTI-VACUITY GATE. `quint run --witnesses` REPORTS a hit count; it
      # does not fail on zero. A witness that was never reached means the
      # invariant checked above may have passed over a state space that never
      # contained the interesting states at all, which is not a result. This
      # is the same discipline as
      #   formal/review-procedure/model.py:235-257  (require(... "was not
      #   explored") after exhausting the reachable set), and
      #   flags-2-env/scripts/formal-check.sh:183-186 (checks > 0, "no proof
      #   obligations were evaluated").
      #
      # See formal/VACUITY.md. Every witness named in a manifest must be shown
      # reachable, or the run fails.
      #
      # `formal/ci/quint_ci.py assert-witnesses` already implements exactly
      # this judgement for the GitHub workflow, with a self-test over recorded
      # fixtures, so it is reused here rather than reimplemented; the inline
      # fallback below only runs in a checkout without it. NOT YET EXECUTED,
      # like the rest of this script.
      # ------------------------------------------------------------------
      if [[ -n "$witnesses" ]]; then
        local ci_tool="$repo_root/formal/ci/quint_ci.py"
        if [[ -f "$ci_tool" ]] && have python3; then
          echo "==> witness reachability: $main"
          python3 "$ci_tool" assert-witnesses \
            --manifest "$repo_root/$manifest" \
            --log "$out/$main.run.log" || failures=$((failures + 1))
        else
          # Fallback for a checkout without the CI helper. Fails CLOSED: a
          # witness whose name does not appear in the log at all counts as
          # unreached, so a change in quint's output format is loud.
          local unreached=0
          local witness
          while IFS= read -r witness; do
            [[ -z "$witness" ]] && continue
            if ! grep -qE -- "^[[:space:]]*$witness\b.*[0-9]+[[:space:]]+trace" \
                   "$out/$main.run.log"; then
              echo "    UNREPORTED WITNESS: \`$witness\` produced no report line."
              unreached=$((unreached + 1))
            elif grep -qE -- "^[[:space:]]*$witness\b.*[^0-9]0[[:space:]]+trace" \
                   "$out/$main.run.log"; then
              echo "    UNREACHED WITNESS: \`$witness\` was reached in 0 traces."
              unreached=$((unreached + 1))
            fi
          done < <(tr ',' '\n' <<<"$witnesses")
          if (( unreached > 0 )); then
            echo "    $unreached declared witness(es) for \`$main\` were never reached."
            echo "    The bounds are too tight, the model is over-constrained, or the"
            echo "    witness names a state that cannot happen. An invariant whose"
            echo "    interesting states are unreachable has not been checked."
            echo "    See formal/VACUITY.md."
            failures=$((failures + 1))
          fi
        fi
      fi
    fi
  done <"$plan_file"

  (( failures == 0 ))
}

step_apalache() {
  require_python || return $?
  require_timeout || return $?
  have npx || { absent "npx (Node.js) is not installed"; return $?; }
  require_java || return $?
  [[ -s "$plan_file" ]] || { absent "the manifest step did not produce a plan"; return $?; }

  local out="$artifacts_dir/apalache"
  mkdir -p "$out"
  local failures=0

  local manifest model spec tests main invariants defects witnesses samples sim_steps verify_steps temporal pinned
  while IFS='|' read -r manifest model spec tests main invariants defects witnesses samples sim_steps verify_steps temporal pinned; do
    local pkg
    pkg=$(quint_pkg "$pinned")

    local invariant
    while IFS= read -r invariant; do
      [[ -z "$invariant" ]] && continue
      echo "==> quint verify (apalache): $main --invariant=$invariant"
      guard npx --yes --package="$pkg" quint verify "$repo_root/$spec" \
        --main="$main" \
        --max-steps="$verify_steps" \
        --invariant="$invariant" \
        --out-itf="$out/$main.$invariant.counterexample.itf.json" \
        2>&1 | tee "$out/$main.$invariant.log" || failures=$((failures + 1))
    done < <(tr ',' '\n' <<<"$invariants")

    # Defect invariants are EXPECTED to produce counterexamples. A pass here is
    # the signal that a fix landed, not that the run went well; see the
    # expected-failure convention in the model documentation.
    local defect
    while IFS= read -r defect; do
      [[ -z "$defect" ]] && continue
      echo "==> quint verify (apalache, EXPECTED TO FAIL): $main --invariant=$defect"
      if guard npx --yes --package="$pkg" quint verify "$repo_root/$spec" \
        --main="$main" \
        --max-steps="$verify_steps" \
        --invariant="$defect" \
        --out-itf="$out/$main.$defect.counterexample.itf.json" \
        2>&1 | tee "$out/$main.$defect.log"; then
        echo "    UNEXPECTED PASS: \`$defect\` is a declared defect invariant."
        echo "    Either the fix landed (promote it into \`invariants\`), or a guard"
        echo "    was tightened until the defective trace became unreachable."
        failures=$((failures + 1))
      else
        echo "    (expected: a counterexample is the deliverable here)"
      fi
    done < <(tr ',' '\n' <<<"$defects")
  done <"$plan_file"

  (( failures == 0 ))
}

step_tlc() {
  local runner="$repo_root/formal/scripts/check-tlc.sh"
  [[ -x "$runner" ]] || { absent "formal/scripts/check-tlc.sh is missing or not executable"; return $?; }
  local status=0
  "$runner" all || status=$?
  if [[ "$status" -eq "$EXIT_TOOL_ABSENT" ]]; then
    skip_reason="check-tlc.sh reported a missing tool; see its output above (usually tla2tools.jar, see formal/TLC.md)"
    return "$EXIT_TOOL_ABSENT"
  fi
  return "$status"
}

# The playback session has a hand-written TLA+ model and does not depend on
# Quint's npm-distributed compiler. Keep it separate from [step_tlc] so a
# machine without npm can still run the pinned explicit-state checker.
step_playback_session_tlc() {
  local runner="$repo_root/formal/scripts/check-playback-session-tlc.sh"
  [[ -x "$runner" ]] || {
    absent "formal/scripts/check-playback-session-tlc.sh is missing or not executable"
    return $?
  }
  require_timeout || return $?
  require_java || return $?
  local status=0
  guard "$runner" all || status=$?
  if [[ "$status" -eq "$EXIT_TOOL_ABSENT" ]]; then
    absent "the pinned tla2tools.jar is absent; run formal/scripts/fetch-tla2tools.sh"
    return $?
  fi
  return "$status"
}

step_stateright() {
  local crate="$repo_root/formal/stateright"
  [[ -f "$crate/Cargo.toml" ]] || { absent "no Stateright crate in this repository"; return $?; }
  have cargo || { absent "cargo is not installed"; return $?; }
  require_timeout || return $?
  # `cargo test` in that crate IS the verification: it runs the exhaustive
  # breadth-first check and asserts every declared property.
  #
  # It needs the network the first time, to resolve `stateright`. That is the
  # one step here that cannot run offline, and it is why an offline run reports
  # this as a FAIL rather than a SKIP -- the distinction between "no checker"
  # and "checker could not fetch its dependency" is worth keeping.
  ( cd "$crate" && guard cargo test --all-targets -- --nocapture )
}

step_kani() {
  [[ -f "$repo_root/Cargo.toml" ]] || { absent "no Rust crate at the repository root"; return $?; }
  grep -q 'cfg(kani)' "$repo_root/src/service.rs" 2>/dev/null ||
    { absent "no #[cfg(kani)] harnesses in src/service.rs"; return $?; }
  have cargo || { absent "cargo is not installed"; return $?; }
  have cargo-kani || {
    absent "cargo-kani is not on PATH; install with \`cargo install --locked kani-verifier && cargo kani setup\` (a per-user install under ~/.kani; deliberately NOT a Cargo.toml dependency)"
    return $?
  }
  require_timeout || return $?
  ( cd "$repo_root" && guard cargo kani )
}

# The Android action matrix. Two steps, because the two engines have different
# prerequisites: the Python engine needs nothing but python3, while TLC needs
# java and the pinned jar. Keeping them apart means a machine without the jar
# still gets the first engine rather than skipping both.
step_android_action_matrix() {
  local model="$repo_root/formal/android_action_model.py"
  [[ -f "$model" ]] || { absent "no Android action model in this repository"; return $?; }
  have python3 || { absent "python3 is not installed"; return $?; }

  local out="$artifacts_dir/android-action-matrix"
  mkdir -p "$out"

  # The catalog gate runs first: a model checked against a stale alphabet is
  # checking the wrong app.
  # Not piped into tee: a pipeline's status is the LAST command's, so `| tee`
  # would swallow a failing gate and report the whole step green.
  guard python3 "$repo_root/tool/action_catalog/verify_catalog.py" > "$out/catalog.log" 2>&1 || {
    cat "$out/catalog.log" >&2
    return 1
  }
  cat "$out/catalog.log"
  # The engine-parity gate runs next. Two engines that have quietly drifted
  # into covering different alphabets are not two engines over one abstraction,
  # and "10M states, no error found" then reads as covering things TLC never
  # touched. Same pipeline reason as above: not piped into tee.
  guard python3 "$repo_root/tool/action_catalog/check_engine_parity.py" \
    > "$out/engine-parity.log" 2>&1 || {
    cat "$out/engine-parity.log" >&2
    return 1
  }
  cat "$out/engine-parity.log"
  guard python3 "$model" --max-depth 7 > "$out/verify.json"
  guard python3 "$model" --negation-tests > "$out/negation-tests.json"
  guard python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("android action matrix: %d states, %d transitions, exhaustive to depth %s, %d safety invariants held, %d defect invariants refuted, %d non-vacuous obligations" % (r["reachable_states"], r["transitions"], r["depth_bound"], len(r["safety_invariants_held"]), len(r["defect_invariants_refuted"]), r["invariant_obligations_tested"]))' "$out/verify.json"
}

step_android_action_matrix_tlc() {
  local runner="$repo_root/formal/scripts/check-android-matrix-tlc.sh"
  [[ -f "$runner" ]] || { absent "no TLC runner for the Android action matrix"; return $?; }
  have java || { absent "java is not installed"; return $?; }
  local status=0
  guard bash "$runner" all || status=$?
  if (( status == EXIT_TOOL_ABSENT )); then
    absent "tla2tools.jar is not fetched; run formal/scripts/fetch-tla2tools.sh"
    return $?
  fi
  return "$status"
}

# The playback session. TLC only: formal/playback_session.qnt models the same
# machine but has never been executed, because quint installs from npm. The
# TLA+ module is hand-written from the Dart and needs only java and the jar.
step_playback_session_tlc() {
  local runner="$repo_root/formal/scripts/check-playback-session-tlc.sh"
  [[ -f "$runner" ]] || { absent "no TLC runner for the playback session"; return $?; }
  have java || { absent "java is not installed"; return $?; }
  local status=0
  guard bash "$runner" all || status=$?
  if (( status == EXIT_TOOL_ABSENT )); then
    absent "tla2tools.jar is not fetched; run formal/scripts/fetch-tla2tools.sh"
    return $?
  fi
  return "$status"
}

step_retention_journal() {
  local model="$repo_root/formal/retention_journal_model.py"
  [[ -f "$model" ]] || { absent "no retention journal procedure in this repository"; return $?; }
  have python3 || { absent "python3 is not installed"; return $?; }
  guard python3 "$model"
}

# --------------------------------------------------------------------------
# Engines that read production Dart
# --------------------------------------------------------------------------
#
# CHECKERS.md's standing complaint is that Apalache and TLC both read the same
# `.qnt`, so a wrong reading of the Dart is invisible to both identically.
# These three do not read the `.qnt` at all. They are transliterations of, or
# tripwires on, the production source, and they need nothing but CPython -- so
# unlike every engine above them, they actually run in CI.

step_upload_generation() {
  local model="$repo_root/formal/upload_generation_model.py"
  [[ -f "$model" ]] || { absent "no upload-generation model in this repository"; return $?; }
  have python3 || { absent "python3 is not installed"; return $?; }
  guard python3 "$model"
}

step_concurrent_retention() {
  local model="$repo_root/formal/concurrent_retention_model.py"
  [[ -f "$model" ]] || { absent "no concurrent-retention model in this repository"; return $?; }
  have python3 || { absent "python3 is not installed"; return $?; }
  guard python3 "$model"
}

# The span contract has two halves and only one of them needs a database. The
# vector-structure and Dart-parity checks always run; the PostgreSQL replay runs
# only when SONUS_TELEMETRY_DSN points at a database with
# supabase/migrations/20260823120000_client_telemetry_tracing.sql applied.
#
# The half that runs unconditionally is the one that catches the expensive bug:
# a span the Dart accepts and the database rejects takes its whole batch down.
step_span_contract() {
  local checker="$repo_root/formal/check_client_span_contract.py"
  [[ -f "$checker" ]] || { absent "no client-span contract in this repository"; return $?; }
  have python3 || { absent "python3 is not installed"; return $?; }
  guard python3 "$checker" --check-dart-parity || return $?
  if [[ -z "${SONUS_TELEMETRY_DSN:-}" ]]; then
    echo "NOTE: Dart parity checked; set SONUS_TELEMETRY_DSN to also replay through PostgreSQL."
    guard python3 "$checker" --check-vectors
    return $?
  fi
  have psql || { absent "SONUS_TELEMETRY_DSN is set but psql is not on PATH"; return $?; }
  guard python3 "$checker" --dsn "$SONUS_TELEMETRY_DSN"
}

# --------------------------------------------------------------------------
# Matrix
# --------------------------------------------------------------------------
print_matrix() {
  local passes=0 fails=0 skips=0 index
  echo
  echo "============================================================"
  echo "  Formal checker matrix -- $(basename "$repo_root")"
  echo "============================================================"
  printf '%-14s %-30s %-6s %s\n' CHECKER SCOPE STATUS NOTE
  for index in "${!matrix_tool[@]}"; do
    printf '%-14s %-30s %-6s %s\n' \
      "${matrix_tool[$index]}" \
      "${matrix_scope[$index]}" \
      "${matrix_status[$index]}" \
      "${matrix_note[$index]}"
    case "${matrix_status[$index]}" in
      PASS) passes=$((passes + 1)) ;;
      FAIL) fails=$((fails + 1)) ;;
      SKIP) skips=$((skips + 1)) ;;
    esac
  done
  echo "------------------------------------------------------------"
  printf '%d passed, %d failed, %d skipped\n' "$passes" "$fails" "$skips"
  echo
  echo "A SKIP is not a pass. formal/CHECKERS.md is the authority on which"
  echo "property has how many engines behind it; this matrix only says which"
  echo "checkers ran on THIS machine, on this invocation."
  echo "============================================================"

  if (( fails > 0 )); then
    return 1
  fi
  if (( skips > 0 )) && [[ "${STRICT:-0}" == "1" ]]; then
    echo "STRICT=1 and $skips checker(s) were skipped." >&2
    return 1
  fi
  return 0
}

run_all() {
  mkdir -p "$artifacts_dir"
  run_step manifests "formal/*.toml" step_manifests
  run_step retention "crash-recovery procedure" step_retention_journal
  run_step upload-gen "upload generations, PRODUCTION Dart" step_upload_generation
  run_step concurrency "upload/retention race (F1)" step_concurrent_retention
  run_step span-contract "client span wire contract" step_span_contract
  run_step android-matrix "action ordering (engine 1)" step_android_action_matrix
  run_step android-matrix-tlc "action ordering (engine 2)" step_android_action_matrix_tlc
  run_step playback-tlc "playback session (TLC)" step_playback_session_tlc
  run_step quint "typecheck, tests, simulation" step_quint
  run_step apalache "bounded symbolic (engine 1)" step_apalache
  run_step tlc "explicit-state (engine 2)" step_tlc
  run_step playback-tlc "playback session (pinned TLC)" step_playback_session_tlc
  run_step stateright "explicit-state, Rust model" step_stateright
  run_step kani "bounded, PRODUCTION Rust" step_kani
  print_matrix
}

run_list() {
  require_python || {
    echo "$skip_reason" >&2
    exit 1
  }
  mkdir -p "$artifacts_dir"
  emit_plan >"$plan_file"
  printf '%-36s %-40s %s\n' MODEL SPEC MAIN
  cut -d '|' -f2,3,5 "$plan_file" |
    while IFS='|' read -r model spec main; do
      printf '%-36s %-40s %s\n' "$model" "$spec" "$main"
    done
  echo
  echo "Checkers, and whether this repository has the artefact AND the tool:"
  # Both halves matter. A repository with no Stateright crate skips for a
  # different reason than a machine with no cargo, and the matrix must not
  # conflate "this repository does not have that checker" with "this machine
  # cannot run it".
  local probe name cmd artefact
  for probe in \
    "quint|npx|formal" \
    "apalache|java|formal" \
    "tlc|java|formal/scripts/check-tlc.sh" \
    "playback-tlc|java|formal/scripts/check-playback-session-tlc.sh" \
    "stateright|cargo|formal/stateright/Cargo.toml" \
    "kani|cargo-kani|src/service.rs" \
    "retention|python3|formal/retention_journal_model.py" \
    "upload-gen|python3|formal/upload_generation_model.py" \
    "concurrency|python3|formal/concurrent_retention_model.py" \
    "span-contract|python3|formal/check_client_span_contract.py"; do
    name=${probe%%|*}
    cmd=$(cut -d'|' -f2 <<<"$probe")
    artefact=${probe##*|}
    if [[ ! -e "$repo_root/$artefact" ]]; then
      printf '  %-12s N/A  (this repository has no %s)\n' "$name" "$artefact"
    elif [[ "$cmd" == "java" ]] && java -version >/dev/null 2>&1; then
      printf '  %-12s ready (%s runtime found)\n' "$name" "$cmd"
    elif [[ "$cmd" == "java" ]]; then
      printf '  %-12s SKIP (%s launcher exists but no runtime is available)\n' "$name" "$cmd"
    elif have "$cmd"; then
      printf '  %-12s ready (%s found)\n' "$name" "$cmd"
    else
      printf '  %-12s SKIP (%s not on PATH)\n' "$name" "$cmd"
    fi
  done
  echo
  echo "\"ready\" means the checker could start, not that it would pass, and not"
  echo "that its dependencies resolve. formal/CHECKERS.md is the authority on what"
  echo "is actually checked by what."
}

case "$mode" in
  all) run_all ;;
  list) run_list ;;
  manifests)
    run_step manifests "formal/*.toml" step_manifests
    print_matrix
    ;;
  quint)
    run_step manifests "formal/*.toml" step_manifests
    run_step quint "typecheck, tests, simulation" step_quint
    print_matrix
    ;;
  apalache)
    run_step manifests "formal/*.toml" step_manifests
    run_step apalache "bounded symbolic (engine 1)" step_apalache
    print_matrix
    ;;
  tlc)
    run_step tlc "explicit-state (engine 2)" step_tlc
    print_matrix
    ;;
  playback-tlc)
    run_step playback-tlc "playback session (pinned TLC)" step_playback_session_tlc
    print_matrix
    ;;
  stateright)
    run_step stateright "explicit-state, Rust model" step_stateright
    print_matrix
    ;;
  kani)
    run_step kani "bounded, PRODUCTION Rust" step_kani
    print_matrix
    ;;
  upload-gen)
    run_step upload-gen "upload generations, PRODUCTION Dart" step_upload_generation
    print_matrix
    ;;
  concurrency)
    run_step concurrency "upload/retention race (F1)" step_concurrent_retention
    print_matrix
    ;;
  span-contract)
    run_step span-contract "client span wire contract" step_span_contract
    print_matrix
    ;;
  retention)
    run_step retention "crash-recovery procedure" step_retention_journal
    ;;
  android-matrix)
    run_step android-matrix "action ordering (engine 1)" step_android_action_matrix
    ;;
  android-matrix-tlc)
    run_step android-matrix-tlc "action ordering (engine 2)" step_android_action_matrix_tlc
    print_matrix
    ;;
  playback-tlc)
    run_step playback-tlc "playback session (TLC)" step_playback_session_tlc
    print_matrix
    ;;
  *)
    echo "usage: $0 [all|list|manifests|quint|apalache|tlc|playback-tlc|stateright|kani|retention|upload-gen|concurrency|span-contract|android-matrix|android-matrix-tlc]" >&2
    exit 2
    ;;
esac
