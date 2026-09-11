#!/usr/bin/env bash
#
# TLC -- explicit-state second engine for this repository's Quint models.
#
# ---------------------------------------------------------------------------
# TLC HAS NEVER BEEN RUN THROUGH THIS SCRIPT.
#
# It was written in an environment with no network: tla2tools.jar could not be
# fetched and the quint npm package could not be installed. What HAS been run:
#
#   bash -n formal/scripts/check-tlc.sh     (syntax)
#   formal/scripts/check-tlc.sh list        (manifest parsing and the plan)
#
# so `emit_plan` and the [verification.cross_check] schema are exercised
# against the real manifests; `compile_one`, the .cfg generation, the fairness
# wrapper and `run_tlc` are not. Do not quote a TLC result from this repository
# until this script has produced one.
# ---------------------------------------------------------------------------
#
# Why TLC at all. `[verification] backend = "apalache"` in every manifest is a
# symbolic, SMT-based, *bounded* checker: it proves an invariant holds for all
# executions of at most `max_steps` transitions. TLC is explicit-state: it
# enumerates the reachable state graph. On these finite models that is an
# *unbounded* result (every reachable state, at any depth), it fails in a
# different way (state explosion rather than solver timeout), and it can check
# temporal properties under fairness constraints that are not expressible in
# the Quint module at all. See formal/TLC.md and formal/CHECKERS.md.
#
# Pipeline, once per (model, property):
#   1. quint compile --target=tlaplus     -> <artifacts>/<model>.<prop>/<main>.tla
#   2. generate the TLC .cfg from the manifest, and for a temporal property a
#      fairness wrapper module that EXTENDS the compiled one
#   3. java -cp tla2tools.jar tlc2.TLC    -> states generated / distinct / depth
#
# Usage:
#   formal/scripts/check-tlc.sh [all|list|compile|run]
#
# Environment:
#   TLA2TOOLS_JAR              path to tla2tools.jar
#                              (default: formal/tools/tla2tools.jar)
#   TLA2TOOLS_ALLOW_UNPINNED=1 run even though the lock file carries no checksum
#   TLC_ONLY                   restrict to one manifest `model` value
#   TLC_PROPERTY               restrict to one property name
#   TLC_MODE                   exhaustive | simulate
#                              (default: the manifest's cross_check mode)
#   TLC_WORKERS                TLC worker threads (default: auto)
#   QUINT_PACKAGE              npm coordinate of quint
#                              (default: the manifest's [toolchain] quint pin)
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mode=${1:-all}

readonly proof_timeout=3600
readonly solver_kill_grace=15
readonly artifacts_dir="$repo_root/.formal-artifacts/tlc"
readonly lock_file="$repo_root/formal/scripts/tla2tools.lock"
readonly default_jar="$repo_root/formal/tools/tla2tools.jar"

# --------------------------------------------------------------------------
# Tool detection. Unlike flags-2-env/scripts/formal-check.sh, which hard-fails
# on a missing tool, this script is also called from verify-all.sh, which needs
# to distinguish "absent" from "failed". Absence exits 78 (EX_CONFIG); a real
# failure exits non-zero for the usual reasons.
# --------------------------------------------------------------------------
readonly EXIT_TOOL_ABSENT=78

absent() {
  echo "SKIP: $*" >&2
  exit "$EXIT_TOOL_ABSENT"
}

require_python() {
  command -v python3 >/dev/null || absent "python3 is required to read fm.toml manifests"
  python3 -c 'import tomllib' 2>/dev/null ||
    absent "python3 >= 3.11 is required (tomllib); got $(python3 --version 2>&1)"
}

require_timeout() {
  command -v timeout >/dev/null || absent "GNU timeout is required"
}

require_node() {
  command -v npx >/dev/null || absent "npx (Node.js) is required to run quint compile"
}

require_java() {
  command -v java >/dev/null || absent "java is required to run TLC; the manifests pin java = \"21\""
  local version_text raw major
  version_text=$(java -version 2>&1) ||
    absent "a java launcher exists, but no runnable Java runtime is installed"
  raw=$(printf '%s\n' "$version_text" | head -n 1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p')
  if [[ -z "$raw" ]]; then
    absent "could not parse a runnable Java version from: $(printf '%s\n' "$version_text" | head -n 1)"
  fi
  major=$raw
  if (( major < 17 )); then
    echo "java $major is too old; TLA+ 1.8.0 needs 11+, and the manifests pin 21" >&2
    return 1
  fi
}

# Resolve and integrity-check tla2tools.jar. Provenance and pinning are
# documented in formal/TLC.md; the machine-readable pin is tla2tools.lock.
#
# Sets the global `tla2tools_jar` rather than printing, so that the `exit 78`
# inside `absent` terminates the script rather than a command substitution.
tla2tools_jar=""
resolve_jar() {
  local jar=${TLA2TOOLS_JAR:-$default_jar}
  if [[ ! -f "$jar" ]]; then
    absent "tla2tools.jar not found at $jar; see formal/TLC.md for how to fetch and pin it"
  fi

  if [[ ! -f "$lock_file" ]]; then
    echo "missing pin file: ${lock_file#"$repo_root/"}" >&2
    return 1
  fi

  local expected
  expected=$(python3 - "$lock_file" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as handle:
    data = tomllib.load(handle)
print((data.get("tla2tools") or {}).get("sha256", ""))
PY
  )

  if [[ -z "$expected" || "$expected" == UNPINNED* ]]; then
    if [[ "${TLA2TOOLS_ALLOW_UNPINNED:-0}" != "1" ]]; then
      echo "tla2tools.lock carries no sha256 for tla2tools.jar." >&2
      echo "Record one (see formal/TLC.md), or re-run with TLA2TOOLS_ALLOW_UNPINNED=1" >&2
      echo "to accept an unverified jar for a throwaway local run." >&2
      return 1
    fi
    echo "WARN: running an UNPINNED tla2tools.jar; this result is not reproducible" >&2
  else
    command -v sha256sum >/dev/null || absent "sha256sum is required to verify the pinned tla2tools.jar"
    local actual
    actual=$(sha256sum "$jar" | cut -d' ' -f1)
    if [[ "$actual" != "$expected" ]]; then
      echo "tla2tools.jar checksum mismatch" >&2
      echo "  expected $expected (formal/scripts/tla2tools.lock)" >&2
      echo "  actual   $actual  ($jar)" >&2
      return 1
    fi
  fi

  tla2tools_jar=$jar
}

# --------------------------------------------------------------------------
# Plan. Every `formal/*.toml` that declares `language = "quint"` and a `spec`
# is a model manifest; each contributes one TLC run per property. Emitted as
# tab-separated fields so bash can read it without another dependency.
# --------------------------------------------------------------------------
emit_plan() {
  python3 - "$repo_root" <<'PY'
import pathlib
import sys
import tomllib

repo_root = pathlib.Path(sys.argv[1])
formal = repo_root / "formal"
rows = []
problems = []

for manifest in sorted(formal.glob("*.toml")):
    try:
        data = tomllib.loads(manifest.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001 - reported, not swallowed
        problems.append(f"{manifest}: {exc}")
        continue
    if data.get("language") != "quint" or "spec" not in data:
        continue

    model = data.get("model") or manifest.stem
    spec = data["spec"]
    main = data.get("main")
    init = data.get("init", "init")
    step = data.get("step", "step")
    if not main:
        problems.append(f"{manifest}: `main` is required for a TLC run")
        continue

    cross = (data.get("verification") or {}).get("cross_check") or {}
    if not cross:
        problems.append(
            f"{manifest}: no [verification.cross_check]; add one naming the "
            f"second engine before this model can be cross-checked"
        )
        continue
    if cross.get("engine") != "tlc":
        continue

    mode = cross.get("mode", "exhaustive")
    depth = str(cross.get("depth", data.get("verification", {}).get("max_steps", 12)))
    traces = str(cross.get("simulate_traces", 20000))
    fairness = cross.get("fairness_module", "-")

    shared = list(cross.get("shared_invariants") or [])
    tlc_only = list(cross.get("tlc_only_properties") or [])
    defects = list(cross.get("shared_defect_invariants") or [])

    # Deliberately NOT cross-checked against the manifest's `invariants` list:
    # a manifest names only the aggregate invariant it wants CI to run, while
    # cross_check names each conjunct so that a TLC failure identifies itself.
    # The real existence check happens against the compiled TLA+ module, in
    # `resolve_operator`, which is authoritative in a way the manifest is not.
    for name in shared:
        rows.append((manifest, model, spec, main, init, step, "invariant", name, mode, depth, traces, "-"))
    for name in defects:
        rows.append((manifest, model, spec, main, init, step, "defect_invariant", name, mode, depth, traces, "-"))
    for name in tlc_only:
        rows.append((manifest, model, spec, main, init, step, "temporal", name, mode, depth, traces, fairness))

if problems:
    for line in problems:
        print(f"manifest problem: {line}", file=sys.stderr)
    raise SystemExit(1)

if not rows:
    print("no Quint manifest declares [verification.cross_check] engine = \"tlc\"", file=sys.stderr)
    raise SystemExit(1)

for row in rows:
    manifest = row[0].relative_to(repo_root)
    print("\t".join([str(manifest), *row[1:]]))
PY
}

quint_package_for() {
  local manifest=$1
  if [[ -n "${QUINT_PACKAGE:-}" ]]; then
    printf '%s\n' "$QUINT_PACKAGE"
    return 0
  fi
  python3 - "$repo_root/$manifest" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as handle:
    data = tomllib.load(handle)
version = (data.get("toolchain") or {}).get("quint")
print(f"@informalsystems/quint@{version}" if version else "@informalsystems/quint")
PY
}

# Compile one model to TLA+ for one property. quint drives Apalache's TLA+
# writer, so the emitted module is Apalache-flavoured TLA+; see the
# "Compatibility hazards" section of formal/TLC.md for what can go wrong here
# and what to do about it.
compile_one() {
  local manifest=$1 spec=$2 main=$3 init=$4 step=$5 prop=$6 outdir=$7
  local package
  package=$(quint_package_for "$manifest")
  mkdir -p "$outdir"
  echo "==> quint compile: $spec ($main, property $prop)"
  timeout \
    --signal=TERM \
    --kill-after="${solver_kill_grace}s" \
    "${proof_timeout}s" \
    npx --yes --package="$package" quint compile \
    "$repo_root/$spec" \
    --target=tlaplus \
    --main="$main" \
    --init="$init" \
    --step="$step" \
    --invariant="$prop" \
    --out "$outdir/$main.tla"
}

# TLC needs the operator names as they appear in the *compiled* module, not as
# they appear in the .qnt. quint has been observed to preserve them, but that
# is not a guarantee, so resolve each one against the generated file and fail
# loudly (listing what is actually there) rather than emitting a .cfg that TLC
# will reject with a less useful message.
resolve_operator() {
  local tla=$1 name=$2
  if grep -Eq "^[[:space:]]*${name}[[:space:]]*==" "$tla"; then
    printf '%s\n' "$name"
    return 0
  fi
  echo "operator \`$name\` is not defined in $(basename "$tla")." >&2
  echo "Top-level operators the compiler actually emitted:" >&2
  grep -Eo '^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*==' "$tla" |
    sed 's/[[:space:]]*==//' | sort -u | sed 's/^/  /' >&2
  echo "Map the manifest name onto one of these, or fix the manifest." >&2
  return 1
}

warn_on_apalache_extends() {
  local tla=$1
  if grep -Eq '^[[:space:]]*EXTENDS.*(Apalache|Variants)' "$tla"; then
    cat >&2 <<'EOF'
WARN: the compiled module EXTENDS Apalache and/or Variants. TLC cannot resolve
      those from tla2tools.jar alone. Copy Apalache.tla / Variants.tla out of an
      Apalache distribution's `src/tla` directory into the same output directory
      before running TLC. formal/TLC.md, "Compatibility hazards", has the detail.
EOF
  fi
}

write_invariant_cfg() {
  local cfg=$1 init=$2 step=$3 prop=$4
  cat >"$cfg" <<EOF
\\* Generated by formal/scripts/check-tlc.sh. Do not edit.
INIT $init
NEXT $step
INVARIANT $prop
EOF
}

# A temporal property needs a fairness constraint, and fairness is not
# expressible in the .qnt (which this repository must not modify). So it is
# added in a wrapper module that EXTENDS the compiled one. The default is weak
# fairness on the whole next-state relation, which is weaker than what the
# model docs assume; a manifest may point `fairness_module` at a hand-written
# override that names individual actions.
write_temporal_wrapper() {
  local outdir=$1 main=$2 init=$3 step=$4 prop=$5 fairness=$6
  local wrapper="$outdir/${main}_TLC.tla"
  local cfg="$outdir/${main}_TLC.cfg"

  if [[ "$fairness" != "-" ]]; then
    if [[ ! -f "$repo_root/$fairness" ]]; then
      echo "fairness module not found: $fairness" >&2
      return 1
    fi
    sed \
      -e "s/@@MAIN@@/$main/g" \
      -e "s/@@INIT@@/$init/g" \
      -e "s/@@STEP@@/$step/g" \
      "$repo_root/$fairness" >"$wrapper"
  else
    cat >"$wrapper" <<EOF
---------------------------- MODULE ${main}_TLC ----------------------------
\\* Generated by formal/scripts/check-tlc.sh. Do not edit.
\\* Weak fairness on the whole next-state relation. Every model in this
\\* repository has an \`idle\` disjunct, so \`$step\` is always enabled and this
\\* constrains only that a *state-changing* step is taken infinitely often
\\* whenever one is enabled. That is weaker than the per-action fairness the
\\* model documentation assumes. Point cross_check.fairness_module at a
\\* hand-written override to state the real constraint.
EXTENDS $main

TLCVars == << s >>
Spec == $init /\\ [][$step]_TLCVars /\\ WF_TLCVars($step)
=============================================================================
EOF
  fi

  cat >"$cfg" <<EOF
\\* Generated by formal/scripts/check-tlc.sh. Do not edit.
SPECIFICATION Spec
PROPERTY $prop
EOF
  printf '%s\n' "${main}_TLC"
}

run_tlc() {
  local jar=$1 outdir=$2 module=$3 cfg=$4 run_mode=$5 depth=$6 traces=$7 label=$8
  local workers=${TLC_WORKERS:-auto}
  local meta="$outdir/states"
  local log="$outdir/tlc.log"
  local -a extra=()

  if [[ "$run_mode" == "simulate" ]]; then
    extra+=(-simulate "num=$traces" -depth "$depth")
  fi

  echo "==> TLC ($run_mode): $label"
  set +e
  (
    cd "$outdir" &&
      timeout \
        --signal=TERM \
        --kill-after="${solver_kill_grace}s" \
        "${proof_timeout}s" \
        java -XX:+UseParallelGC -cp "$jar" tlc2.TLC \
        -workers "$workers" \
        -config "$(basename "$cfg")" \
        -metadir "$meta" \
        "${extra[@]}" \
        "$module"
  ) 2>&1 | tee "$log"
  local status=${PIPESTATUS[0]}
  set -e

  # TLC's own accounting, which is the number this deliverable asks to report.
  local generated distinct queue graph_depth
  generated=$(sed -n 's/^\([0-9][0-9]*\) states generated.*/\1/p' "$log" | tail -n 1)
  distinct=$(sed -n 's/.*, \([0-9][0-9]*\) distinct states found.*/\1/p' "$log" | tail -n 1)
  queue=$(sed -n 's/.*, \([0-9][0-9]*\) states left on queue.*/\1/p' "$log" | tail -n 1)
  graph_depth=$(sed -n 's/^The depth of the complete state graph search is \([0-9][0-9]*\).*/\1/p' "$log" | tail -n 1)

  printf 'TLC %s: %s | states=%s distinct=%s queue=%s depth=%s exit=%s\n' \
    "$run_mode" "$label" \
    "${generated:-?}" "${distinct:-?}" "${queue:-?}" "${graph_depth:-?}" "$status"

  return "$status"
}

run_all() {
  require_python
  require_timeout
  require_node
  require_java
  resolve_jar
  local jar=$tla2tools_jar

  mkdir -p "$artifacts_dir"

  # Materialize the plan first: a failure inside a process substitution would
  # otherwise be invisible to `set -e`.
  local plan="$artifacts_dir/plan.tsv"
  emit_plan >"$plan"

  local failures=0 runs=0
  local manifest model spec main init step kind prop plan_mode depth traces fairness
  while IFS=$'\t' read -r manifest model spec main init step kind prop plan_mode depth traces fairness; do
    [[ -n "${TLC_ONLY:-}" && "$model" != "$TLC_ONLY" ]] && continue
    [[ -n "${TLC_PROPERTY:-}" && "$prop" != "$TLC_PROPERTY" ]] && continue

    local run_mode=${TLC_MODE:-$plan_mode}
    local outdir="$artifacts_dir/$main.$prop"
    rm -rf "$outdir"

    compile_one "$manifest" "$spec" "$main" "$init" "$step" "$prop" "$outdir"
    warn_on_apalache_extends "$outdir/$main.tla"

    local resolved_init resolved_step resolved_prop module cfg
    resolved_init=$(resolve_operator "$outdir/$main.tla" "$init")
    resolved_step=$(resolve_operator "$outdir/$main.tla" "$step")
    resolved_prop=$(resolve_operator "$outdir/$main.tla" "$prop")

    if [[ "$kind" == "temporal" ]]; then
      module=$(write_temporal_wrapper \
        "$outdir" "$main" "$resolved_init" "$resolved_step" "$resolved_prop" "$fairness")
      cfg="$outdir/${main}_TLC.cfg"
    else
      module=$main
      cfg="$outdir/$main.cfg"
      write_invariant_cfg "$cfg" "$resolved_init" "$resolved_step" "$resolved_prop"
    fi

    runs=$((runs + 1))
    if ! run_tlc "$jar" "$outdir" "$module" "$cfg" "$run_mode" "$depth" "$traces" "$model/$prop"; then
      # A `defect_invariant` is EXPECTED to produce a counterexample. See the
      # expected-failure convention in formal/ASYNC_MODELS.md; a PASS there is
      # the signal that a fix landed, not that the run went well.
      if [[ "$kind" == "defect_invariant" ]]; then
        echo "    (expected: \`$prop\` is a defect invariant; a counterexample is the deliverable)"
      else
        failures=$((failures + 1))
      fi
    elif [[ "$kind" == "defect_invariant" ]]; then
      echo "    UNEXPECTED PASS: \`$prop\` is declared a defect invariant but TLC found no"
      echo "    counterexample. Either the fix landed (promote it into \`invariants\`) or a"
      echo "    guard was tightened until the defective trace became unreachable in the model."
      failures=$((failures + 1))
    fi
  done <"$plan"

  echo
  echo "TLC: $runs run(s), $failures unexpected result(s)"
  (( failures == 0 ))
}

run_compile_only() {
  require_python
  require_timeout
  require_node
  mkdir -p "$artifacts_dir"
  local plan="$artifacts_dir/plan.tsv"
  emit_plan >"$plan"
  local manifest model spec main init step kind prop plan_mode depth traces fairness
  while IFS=$'\t' read -r manifest model spec main init step kind prop plan_mode depth traces fairness; do
    [[ -n "${TLC_ONLY:-}" && "$model" != "$TLC_ONLY" ]] && continue
    [[ -n "${TLC_PROPERTY:-}" && "$prop" != "$TLC_PROPERTY" ]] && continue
    local outdir="$artifacts_dir/$main.$prop"
    rm -rf "$outdir"
    compile_one "$manifest" "$spec" "$main" "$init" "$step" "$prop" "$outdir"
    warn_on_apalache_extends "$outdir/$main.tla"
  done <"$plan"
}

run_list() {
  require_python
  mkdir -p "$artifacts_dir"
  local plan="$artifacts_dir/plan.tsv"
  emit_plan >"$plan"
  printf '%-36s %-38s %-18s %s\n' MODEL PROPERTY KIND MODE
  local manifest model spec main init step kind prop plan_mode depth traces fairness
  while IFS=$'\t' read -r manifest model spec main init step kind prop plan_mode depth traces fairness; do
    printf '%-36s %-38s %-18s %s\n' "$model" "$prop" "$kind" "${TLC_MODE:-$plan_mode}"
  done <"$plan"
}

case "$mode" in
  all) run_all ;;
  compile) run_compile_only ;;
  run) run_all ;;
  list) run_list ;;
  *)
    echo "usage: $0 [all|compile|run|list]" >&2
    exit 2
    ;;
esac
