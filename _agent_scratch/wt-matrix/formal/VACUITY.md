# Anti-vacuity discipline

A green invariant is not a result. An invariant that no reachable state could
falsify tells you nothing about the system, and the estate has been shipping
several of them: properties that are the literal constant `true` because the
variable they read is never written, and aggregate invariants that pass over a
state space that never contained the interesting states at all.

This file states the rule, the mechanism that enforces it, and the current
register of properties in this repository that are honestly structural rather
than checked.

The same file exists in `sonus-auris-api-server.rs/formal/VACUITY.md`. The rule
is estate-wide.

---

## The rule

> **1. Every named invariant must have either a witness or a negation test that
> demonstrates some reachable state could falsify it.**
>
> **2. Every witness listed in a manifest must be shown reachable, or the run
> fails.**

Neither half is optional, and neither substitutes for the other. Rule 1 says
the property has content. Rule 2 says the search actually visited the states
that give it content.

An invariant that satisfies neither is not a property. It is a comment with a
checker attached, and it should be labelled as such rather than counted in a
pass total.

### What counts as a witness

A `val` that is true only in a state the property is about, listed in the
model's manifest under `witnesses`, and reached by the simulator. Witnesses are
reachability obligations: a witness that cannot be reached means the model is
under-constrained or the bounds are too tight, and is as much a defect as a
failed invariant.

A witness that is satisfied by the initial state, or by one step from it, is
not a witness. It is a restatement of `init`. `seamless_interruption_reached`
in `capture_resume.qnt` was exactly this — satisfied by
`user_starts_recording` alone, with no interruption anywhere in the trace,
while being quoted as evidence that the seamless-interruption path had been
exercised. It now requires the ghost `interruption_completed`, which only an
`onInterruptionEnd` action sets, and is reachable at depth 5.

### What counts as a negation test

A named, mechanical mutation of the model — delete this guard, flip this
constant, weaken this precondition — together with the depth at which the
invariant must then be refuted. A negation test is written down next to the
invariant it protects, in the model, so that the next person to edit the guard
finds out what it was load-bearing for.

A negation test is the honest fallback for a property whose truth really does
come from a guard rather than from an argument about reachable states. The
claim it supports is narrow and should be stated narrowly: *this guard is what
makes this true, and here is the edit that would break it.*

### Structural is a label, not a failure

Some properties are true by construction and cannot be made falsifiable without
restructuring a model around one conjunct. That is acceptable. What is not
acceptable is letting them be counted as checked.

A structural property must carry, at its definition site:

1. the word **STRUCTURAL** (or **HONESTLY STRUCTURAL**), so a reader scanning
   the invariant list sees it;
2. what actually guarantees the claim in production, with a source pointer —
   because if the model does not prove it, something else has to;
3. the negation test that would refute it.

---

## Enforcement

`formal/scripts/verify-all.sh` fails the run when a witness declared in a
manifest was never reached. `quint run --witnesses` only *reports* a hit count;
it does not fail on zero, so the count is parsed and gated.

`formal/ci/quint_ci.py assert-witnesses` already implements this judgement for
the GitHub workflow — it parses quint's `name was witnessed in N trace(s)`
report, fails on a zero count, and fails on a declared witness whose line is
missing entirely. It has a `self-test` over recorded fixtures. What was missing
was the same gate in the local runner: `formal/scripts/verify-all.sh` piped
`--witnesses` output to a log and never read it, so a laptop or nix-shell run
reported green on a model whose interesting states were never visited. That gap
is now closed, by delegating to `quint_ci.py` where it exists and falling back
to an inline, fail-closed parse where it does not.

Both follow two artifacts that already do the right thing and are the models
for it:

- **`sonus-auris-api-server.rs/formal/review-procedure/model.py:235-257`** —
  after exhausting the reachable state set, it does not stop at "all invariants
  hold". It asserts that specific interesting states and action classes were
  actually visited: `require(any(state.status == DELETED for state in seen),
  "no legal erasure path is reachable")`, `"pin-versus-expiry safety state was
  not explored"`, `"in-flight mirror resolution paths were not explored"`,
  `"late mirror completion rejection was not explored"`, `"fenced
  mirror-abandonment erasure path was not explored"`. Five separate
  reachability obligations, each of which fails the run on its own. This is the
  best artifact in the estate on this point.
- **`flags-2-env/scripts/formal-check.sh:183-186`** — counts the proof
  obligations Z3 actually discharged and fails with `"no proof obligations were
  evaluated in $spec"` when the count is zero. A solver that was handed nothing
  to prove exits 0, and that exit code is worthless.

Both are the same insight: **the absence of a failure is not a result unless
you also know the checker had something to fail on.**

---

## Register: this repository

### `capture_resume.qnt`

| Property | Status | Evidence |
| --- | --- | --- |
| `capture_resume_safety` conjunct 2, `not(emitted_while_interrupted)` | HONESTLY STRUCTURAL | Guard-enforced by `not(watchdog_stands_down(s))` on every emitting `tick` branch, and by `interruption_begin` killing the stream that `capture_error_emits` needs. Negation test in the model: drop the guard from `tick_stall_detected`, refuted at depth 5. |
| `no_request_survives_into_interruption` | FALSIFIABLE — refuted at depth 6 | Defect invariant. Trace in `ASYNC_MODELS.md`. Witness `request_survives_interruption_reached`. |
| `watchdog_makes_progress`, `resume_latch_has_an_owner`, `recording_intent_is_live`, `interruption_is_bounded`, `rate_limit_defers_rather_than_absorbs` | FALSIFIABLE | Each is a declared defect invariant with a counterexample witness in the manifest. |
| `seamless_interruption_reached` | FIXED | Was satisfiable after one step. Now requires `interruption_completed`; reachable at depth 5. |

### `realtime_connection.qnt`

`realtime_connection_safety` is a set of monotone-identity and ceiling facts
that restate `domain_bounds`. It is structural in the same sense as the
conjuncts above, and it is honest about it: the manifest calls it "the
regression guard: everything the shipped implementation already gets right",
and all seven genuinely interesting properties are declared defect invariants
with witnesses. No change was needed here beyond correcting the manifest's
count of `defect_invariants` from five to seven.

### `segment_lifecycle.qnt`

| Property | Status | Evidence |
| --- | --- | --- |
| `no_plaintext_egress` | HONESTLY STRUCTURAL — **and widely misquoted** | `network_sent: true` occurs exactly once in the model, on the same line as `network_sent_encrypted: true`. Plaintext egress is not representable, so the invariant is the literal `true`. It is not a proof that the uploader encrypts. See `README.md`, "What property 1 does and does not say", and the negation test at the definition site. |

A sixth witness, `ciphertext_egress_reached`, was added so the egress path is
at least shown to be exercised: without it, `no_plaintext_egress` was evaluated
only in states where `network_sent` is trivially false. It does not make the
invariant falsifiable — nothing can, short of adding the plaintext-egress
action — but it removes the second, quieter form of vacuity.

The remaining nine conjuncts of `segment_lifecycle_safety` are real properties
of the transition relation and are covered by the other witnesses in `fm.toml`.

### Manifests

`capture_resume.fm.toml` and `realtime_connection.fm.toml` already separate
`invariants` (expected to pass) from `defect_invariants` (expected to fail).
That separation is the convention. `fm.toml` (segment lifecycle) has no
`defect_invariants` because it has no known-failing invariants — not because
the key was forgotten.

A must-pass `invariants` list that contains a known-failing property is a
manifest bug, not an expected red. It makes the check a guaranteed failure that
names many properties at once, so a real regression in any of the others is
invisible.

---

## Estate register: `desktop.app.rs`

These models live in another repository and have no manifest of their own, so
the findings are recorded here and annotated at their definition sites.

| Property | Status | Evidence |
| --- | --- | --- |
| `passwordless_mfa.qnt` `passwordless_only` | HONESTLY STRUCTURAL, now with a negation test | `password_used` was assigned `false` in four places and `true` in none: the property that names the model could not fail. An `accept_password_first_factor` transition was added, gated by `PASSWORD_GRANT_ENABLED = false` (the shipped Supabase configuration). Flipping that constant must refute `passwordless_only` at depth 2 and `password_attempts_are_rejected` with it. |
| `plaintext_retention.qnt` `configuration_is_bounded`, `recording_requires_live_sweeper`, `sweeper_is_capture_independent`, `foreign_files_are_confined` | HONESTLY STRUCTURAL | Four of the nine conjuncts of `plaintext_retention_safety` read fields no action writes. Each is now labelled STRUCTURAL at its definition site with what guarantees it in production and the negation test that would refute it. They were not made falsifiable: `sweeper_dies` and an unconfined `after_sweep` are behaviour changes, not conjunct fixes, and adding them would turn a must-pass aggregate red for reasons unrelated to the property being audited. |

---

## What this file does not claim

Nothing in this repository has been run. The toolchain was unavailable when
these models and runners were written; `formal/CHECKERS.md` and the
`status = "written-by-inspection-never-executed"` keys in the manifests say so
in each place. The depths quoted above are derived by hand from the transition
relations and must be confirmed by an actual `quint verify` run before they are
quoted anywhere else.

That caveat is itself an instance of the rule: an unexecuted checker has
discharged no obligations, and its silence is not a pass.
