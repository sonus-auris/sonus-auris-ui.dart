# Checkers: property × engine × status

The one place that says which property has how many independent engines behind
it. If you read nothing else in this directory, read "The matrix".

Runner: [`scripts/verify-all.sh`](scripts/verify-all.sh) ·
Second engine: [`TLC.md`](TLC.md) ·
Models: [`README.md`](README.md), [`ASYNC_MODELS.md`](ASYNC_MODELS.md) ·
Anti-vacuity rule: [`VACUITY.md`](VACUITY.md)

Read `VACUITY.md` before quoting any row below as a result. Several properties
in this directory are honestly structural — true by construction rather than
checked — and are marked as such there.

## Read this before reading the tables

**The direct TLA+ playback checker and the CPython engines have produced
results; the Quint-derived rows below have not.** Quint and Apalache still
require package-registry dependencies that were unavailable when those models
were authored. The models themselves carry the same caveat —
[`ASYNC_MODELS.md`](ASYNC_MODELS.md) says outright that neither async model has
been typechecked, and expects the `temporal` definitions to be the first thing
that fails.

The hand-written [`tlc/playback_session.tla`](tlc/playback_session.tla) has a
different boundary: it was written from the Dart and checked directly with the
pinned TLA+ 1.8.0 jar. It is not evidence that the sibling Quint model is valid,
and it is not a proof of source-to-model equivalence.

The Python engines need nothing but CPython, so they run. Four of them now do,
and their results are real:

| Engine | Reads | Result |
| --- | --- | --- |
| `retention_journal_model.py` | its own crash-recovery abstraction | **PASS** — 12 states, 72 transitions, 166 obligations |
| `upload_generation_model.py` | a transliteration of **production Dart** | **PASS** — 167 states, 1571 transitions, 5218 obligations, 4/5 mutants killed |
| `concurrent_retention_model.py` | the two-worker race around the segment index | **PASS** — five configurations, four of them unsafe on purpose |
| `check_client_span_contract.py` | the shared span vectors, the Dart model, and PostgreSQL | **PASS** — 13/13 vectors, 12/12 Dart-parity comparisons |

`formal/scripts/verify-all.sh upload-gen | concurrency | span-contract` runs
them individually; `all` includes them in the matrix.

What was actually executed:

| Artefact | What ran | Result |
| --- | --- | --- |
| `scripts/check-tlc.sh` | `bash -n`, then `check-tlc.sh list` | syntax OK; the 31-row plan builds from the three real manifests |
| `scripts/verify-all.sh` | `bash -n`, then `verify-all.sh list` | syntax OK; manifest parsing and tool probing work |
| `fm.toml`, `realtime_connection.fm.toml`, `capture_resume.fm.toml`, `scripts/tla2tools.lock` | `python3 -c "import tomllib; tomllib.load(...)"` | parse OK |
| `tlc/*.fairness.tla` | nothing — SANY was not available | **unparsed** |
| `tlc/playback_session.tla` via `scripts/check-playback-session-tlc.sh` | exhaustive safety, 14 reachability witnesses, 4 negation tests | **PASS** — 60,959 generated states, 5,079 distinct states, depth 14; all witnesses and negations refuted as expected |

The fairness modules are the least-checked artefact here. They name compiled
TLA+ operators (`dial_from_timer`, `join_reply`, the seven watchdog tick
branches) whose survival through `quint compile --target=tlaplus` is an
assumption; see "Compatibility hazards" in [`TLC.md`](TLC.md).

## The engines

| Engine | Class | Reads | Independent of Apalache because |
| --- | --- | --- | --- |
| **Apalache** via `quint verify` | symbolic, SMT-based, bounded to `max_steps` | the `.qnt` models | — (this is the baseline) |
| **TLC** via [`scripts/check-tlc.sh`](scripts/check-tlc.sh) | explicit-state, enumerates the reachable graph | TLA+ compiled from the same `.qnt` | different algorithm, no shared solver, no step bound, different failure mode — and it takes fairness from its configuration, which is what the temporal properties need |
| **playback TLC** via [`scripts/check-playback-session-tlc.sh`](scripts/check-playback-session-tlc.sh) | explicit-state, bounded finite model | hand-written TLA+ derived from the Dart playback policy | independent of the unexecuted Quint sibling; source-to-model equivalence remains an explicit gap |
| **retention journal** via `retention_journal_model.py` | hand-written Python enumeration | its own crash-recovery abstraction | different tool, different model — but of a different thing |

There **is now** a checker that reads production Dart, and it found things.

[`upload_generation_model.py`](upload_generation_model.py) is a line-for-line
transliteration of `lib/src/services/segment_upload_state_machine.dart`,
enumerated exhaustively over a three-generation domain. It is the analogue of
`sonus-auris-api-server.rs`'s Stateright model — an independent re-encoding of
the source, not another reader of the same `.qnt` — which is what lets it catch
a *modelling* mistake. It caught one immediately:

> `fm.toml` records `crash_model = "restart clears volatile upload state and
> preserves persisted index/tombstone state"`. **It does not.**
> `RecordingSegment.toJson`/`fromJson` round-trip `activeUploadGeneration`
> verbatim, and nothing in `lib/` calls `SegmentUploadStateMachine.restart`. A
> restart *reloads* the active generation.

Both Quint engines inherit that assumption from the manifest, so agreement
between them says nothing about it. Worth holding on to while reading the rest
of this document: the remaining rows still rest on the manifests being accurate
readings of the Dart, and one of them was not.

A second finding came out of the same run, and unlike the first it was a live
defect rather than a stale comment. `fromJson` normalised
`nextUploadGeneration` upward past both other counters but never constrained
`activeUploadGeneration` against `acknowledgedUploadGeneration`. A torn write or
a downgrade therefore admitted a segment whose live attempt was *older* than its
last acknowledged one, and `succeed()` — whose only guard is
`activeUploadGeneration == generation` — would regress a durable
acknowledgement. Same shape as AUDIT-2026-08-22 F2: one of two equally
corruptible fields defended and the other not.

**Fixed.** `fromJson` now drops an active generation that does not exceed the
acknowledged one, and the scenario reports `FIXED` across all 24 corrupt
persisted states. The clamp is deliberately narrow rather than "clear it on
every load": `loadSegments()` also runs mid-process inside
`_commitSegmentMutation`, and clearing a genuinely live generation there would
make the in-flight upload's `succeed()` stutter and silently drop a completed
upload. Removing the clamp makes the scenario reproduce again, which is how its
load-bearingness was confirmed rather than assumed.

`sonus-auris-ui.dart` does **not** carry this fix. Running the same model there
reports `fromjson_active_clamp: ABSENT` and the scenario reproduces.

The gap that remains is narrower but real: this is a *transliteration*, not the
Dart itself, and it goes stale if the Dart moves and the Python does not.
`--check-refinement` is a syntactic tripwire over the eleven guards and clamps
the model depends on, not a proof of equivalence. `VACUITY.md` should carry it
as such. `[adapters.dart] remaining_claims` still holds the ITF replay work that
would close it properly.

### `concurrent_retention_model.py` — the upload/retention race

Neither `segment_lifecycle.qnt` nor the sequential model above can express two
workers holding stale snapshots of the same persisted list, which is where
AUDIT-2026-08-22 **F1** lived. This model enumerates every interleaving of the
upload drain and the retention pass over one segment, for five repair
configurations.

| Configuration | Verdict | Counterexample |
| --- | --- | --- |
| `unguarded` — the original defect | **unsafe** | remote key lost |
| `generation_guard` — route uploads through `begin`/`succeed`/`fail` | **unsafe** | remote key lost |
| `reread` — retention re-reads the index just before writing | **unsafe** | remote key lost |
| `lease` — serialise the two workers | **unsafe** | stale row resurrects deleted audio |
| `production` — guard + re-read + mutex, i.e. what ships today | safe | — |

**F1 is fixed in the working tree**, and every partial repair is not. That is
the finding: each of the three half-measures fails, and for a *different*
reason, so none of them is a safe place to stop.

`generation_guard` fails because retention is not an upload transition.
`succeed`'s guard never runs on that path, and retention's whole-list
`saveSegments` overwrites the acknowledged `remoteKey` regardless of
generation. F1's own prescribed fix — *"route every upload transition through
begin/succeed/fail"* — is exactly this row, and taken literally it was not
enough.

`reread` fails because it only narrows the window, to the gap between the
re-read and the write. A narrower race is still a race, and this one destroys
recorded audio.

`lease` fails for a reason the earlier version of this model could not see, and
it is worth spelling out because it is the least obvious of the three. The
mutex is not held across the upload's network call, and it must not be —
`_commitSegmentMutation` is called twice, once to claim the attempt and once to
record the result, with the PUT in between and outside the lock, because
holding the index mutex for the length of a transfer would stall retention
entirely. So a whole retention pass can run in that gap. Serialising makes each
write *atomic*, not *fresh*: the upload then commits the row it snapshotted
before the PUT, resurrecting the index's claim to plaintext that retention
deleted in the meantime. Every later read hands out a path to a file that is
not there.

Only recomputing the row from a read taken *inside* the critical section closes
that, which is what `SegmentIndexCommit` plus `_withSegmentIndex` does, and why
`production` is the only safe row.

The counterexamples, which differ by row:

```
remote key lost   u_read → u_network_returns → r_read → u_commit
                          → r_delete_file → r_commit

stale row (lease) u_read → u_network_returns → r_read → r_delete_file
                          → r_commit → u_commit
```

One invariant is deliberately scoped rather than absolute.
`index-does-not-claim-deleted-audio` is not asserted while retention is between
deleting the bytes and persisting the index: that state is legitimate, it is
the crash-consistency gap the durable tombstone exists to explain, and
`retention_journal_model.py` checks it properly under `journal-before-delete`.
Asserting over it here would report a well-understood window as a concurrency
defect.

`formal/scripts/verify-all.sh concurrency`, or
`python3 formal/concurrent_retention_model.py --trace generation_guard` for a
trace on its own.

Scope, stated plainly: one segment, two workers, three steps each — the
smallest system that exhibits lost-update. A defect needing two segments or a
third worker is out of scope, and cloud-retention expiry is excluded so that
"the remote key disappeared" has exactly one possible cause.

## The matrix

Status legend: **WRITTEN** = the artefact exists and has never been run.
**PASS** = the named checker completed on the stated finite model and bounds.
**expected FAIL** = a `defect_invariants` entry; a counterexample is the
deliverable, and a pass means a fix landed. **N/A** = the engine cannot express
it.

### `playback_session.tla` — generation-guarded playback

The direct TLA+ model is documented in
[`PLAYBACK_SESSION.md`](PLAYBACK_SESSION.md), and its exact bounds and executed
counts are recorded in [`playback_session.fm.toml`](playback_session.fm.toml).

| Obligation set | TLC result | Boundary |
| --- | --- | --- |
| 13-conjunct `PlaybackSessionSafety` | **PASS** | 60,959 generated / 5,079 distinct states; complete graph depth 14 |
| 14 reachability witnesses | **PASS** | every witness produced its expected counterexample in 2–7 states |
| 4 guard-removal negations | **PASS** | every mutation refuted the invariant it protects in 3–7 states |

This is exhaustive only within three generations, two seek tokens, four
timelines, and six probe positions. The sibling `playback_session.qnt` remains
unexecuted and is not counted as a second engine.

### `segment_lifecycle.qnt` — encrypted segment lifecycle

| Property | Apalache | TLC | Engines |
| --- | --- | --- | --- |
| `segment_lifecycle_safety` (aggregate) | WRITTEN | WRITTEN | **2** |
| `domain_bounds` | WRITTEN | WRITTEN | **2** |
| `no_plaintext_egress` | WRITTEN | WRITTEN | **2** |
| `uploaded_requires_verified_remote` | WRITTEN | WRITTEN | **2** |
| `permanent_copy_requires_verified_upload` | WRITTEN | WRITTEN | **2** |
| `deletion_is_crash_consistent` | WRITTEN | WRITTEN | **2** |
| `free_space_deletion_requires_backup` | WRITTEN | WRITTEN | **2** |
| `expired_unbacked_plaintext_is_recorded` | WRITTEN | WRITTEN | **2** |
| `hard_retention_ceiling` | WRITTEN | WRITTEN | **2** |
| `generation_binding` | WRITTEN | WRITTEN | **2** |
| *crash recovery converges* | N/A — not stated as a property | N/A — not stated | **0 in Quint; 1 in the Python procedure** |

`README.md` says "Unbounded liveness is not claimed" and that crash recovery
"requires the explicit assumption that the app eventually restarts and is
allowed to complete the retained journal". That assumption **is** a fairness
constraint, and convergence **is** a temporal property — so it is exactly the
kind of thing TLC could check and Apalache alone could not. It is not stated in
the module, so no engine checks it today; `retention_journal_model.py` checks a
`recovery-converges` obligation over its own separate abstraction, which is
weaker and unrelated. `fm.toml`'s `cross_check.tlc_only_note` records this as
the obvious next model change.

### `realtime_connection.qnt` — epoch-guarded realtime connection

| Property | Apalache | TLC | Expected | Engines |
| --- | --- | --- | --- | --- |
| `realtime_connection_safety` | WRITTEN | WRITTEN | pass | **2** |
| `domain_bounds` | WRITTEN | WRITTEN | pass | **2** |
| `epoch_isolation` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `single_live_channel` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `single_flight_open` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `backoff_respected` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `join_handshake_bounded` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `single_backoff_advance` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `close_resets_backoff` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `eventually_joined` (temporal) | bounded, no fairness | **TLC only** | **FAIL** | **1** |
| `no_permanently_leaked_channel` (temporal) | bounded, no fairness | **TLC only** | **FAIL** | **1** |

### `upload_generation_model.py` — production upload generations

Executed, so unlike the Quint tables above these are real results.

| Property | Result |
| --- | --- |
| `domain-bounds` | **PASS** |
| `generation-binding` | **PASS** |
| `uploaded-requires-verified-remote` | **PASS** |
| `upload-authority-requires-local-plaintext` | **PASS** |
| `uploading-has-authority` | **PASS** |
| `late-result-stutters` | **PASS** |
| `projection-is-content-free` | **PASS** |
| *corrupt-index-regresses-acknowledgement* | **FIXED** — see below |

Mutation outcomes, which are what say whether the table above means anything:
`succeed_ignores_generation`, `fail_ignores_generation`,
`begin_reuses_generation` and `delete_skips_invalidate` are all **killed**.
`invalidate_does_not_advance` **survives**, and is declared `equivalent` rather
than reported as a pass: the clamp it removes is redundant given `fromJson`'s
normalisation, so no reachable state distinguishes it. The equivalence argument
and a source tripwire pinning the normalisation it depends on are both in the
model. Read `VACUITY.md` before quoting any of this.

`production_wiring` reports whether the machine is on the hot path at all. It
currently reports **wired**, via `SegmentIndexCommit` in `app_controller.dart`.
It has not always: while F1 stood, every property in this table was a property
of dormant code, and the check exists so that a green run can never again be
quoted without that caveat attached.

### `check_client_span_contract.py` — client span wire contract

Executed. `formal/contracts/client_span.v1.json` holds 13 vectors replayed
through two independent implementations: PostgreSQL carrying
`supabase/migrations/20260823120000_client_telemetry_tracing.sql`, and
`lib/src/models/client_telemetry_span.dart`.

| Half | Result |
| --- | --- |
| vector structure and outcome coverage | **PASS** |
| Dart parity (12 comparable vectors) | **PASS** |
| PostgreSQL replay (13 vectors) | **PASS** with `SONUS_TELEMETRY_DSN` set |

The asymmetry this exists to catch is one-directional. Dart being *stricter*
than the database wastes a span. Dart being *laxer* is an outage: the REST
outbox posts in batches, so one span the database rejects fails the insert for
every good span travelling with it. `unknown-kind` is exempt from parity
because `kind` is a Dart enum and the bad value is unrepresentable.

The database half is skipped, never silently passed, when no DSN is set; the
Dart-parity half always runs.

### `capture_resume.qnt` — capture resume non-absorption

| Property | Apalache | TLC | Expected | Engines |
| --- | --- | --- | --- | --- |
| `capture_resume_safety` | WRITTEN | WRITTEN | pass | **2** |
| `domain_bounds` | WRITTEN | WRITTEN | pass | **2** |
| `watchdog_makes_progress` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `resume_latch_has_an_owner` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `recording_intent_is_live` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `interruption_is_bounded` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `rate_limit_defers_rather_than_absorbs` | WRITTEN | WRITTEN | **FAIL** | **2** |
| `no_request_survives_into_interruption` | WRITTEN | WRITTEN | **FAIL** (depth 6) | **2** |
| `capture_eventually_recovers` (temporal) | bounded, no fairness | **TLC only** | **FAIL** | **1** |
| `resume_latch_eventually_clears` (temporal) | bounded, no fairness | **TLC only** | **FAIL** | **1** |
| `interruption_eventually_ends` (temporal) | bounded, no fairness | **TLC only** | **FAIL** | **1** |

## What "TLC only" means here, precisely

It does **not** mean Apalache cannot look at these at all: `quint verify
--temporal` drives Apalache's bounded lasso encoding, and both manifests already
list them under `[verification] temporal`. It means something narrower and more
important.

A temporal property is vacuous without a fairness constraint — without one the
checker reports the trivial counterexample in which the system stutters forever.
Both manifests say the fairness they need **is not expressed in the module**:

> "weak fairness on `dial_from_timer` and `join_reply` is assumed and is NOT yet
> expressed in the module"

> "weak fairness on the tick branches and on `restart_start_succeeds` is assumed
> and is NOT yet expressed in the module"

TLC takes fairness from its **configuration**, so it can be supplied without
touching the `.qnt` — which this change was not permitted to do. That is the
mechanism: [`tlc/realtime_connection.fairness.tla`](tlc/realtime_connection.fairness.tla)
and [`tlc/capture_resume.fairness.tla`](tlc/capture_resume.fairness.tla) wrap
the compiled module and state it. There is no equivalent hook on the
quint-to-Apalache path.

**These five rows have one engine, and the fairness they rest on has never been
parsed.** They are the least-supported claims in this document. Read
`ASYNC_MODELS.md`'s warning — "treat the first temporal run as an experiment,
and add fairness before reading anything into the result" — as still fully in
force, with the fairness now written but unverified.

`interruption_eventually_ends` is the one worth the most attention: it is the
formal statement of the iOS defect that `capture_resume_coordinator.dart:9-12`
documents in prose, and it genuinely **cannot** be written as a state invariant.
`interruption_is_bounded` is a bounded-tick surrogate for it, not a substitute.

## What agreement between the two engines does and does not prove

The long form is in [`TLC.md`](TLC.md). The short form:

**Proves.** The property holds on the model under two unrelated checking
algorithms, with no shared solver, and — for TLC — with no step bound at all.
Rules out an Apalache encoding artefact, a solver-specific result, and a
property that a checker silently could not see.

**Does not prove.** Anything about the Dart. Both engines read the same `.qnt`,
so a wrong reading of `supabase_telemetry_realtime_client.dart` or
`capture_resume_coordinator.dart` is invisible to both. Nor does it validate the
`quint compile --target=tlaplus` step, which is a common-mode dependency of the
pair. Nor the bounds. Nor the compressed tick scales in `[assumptions]` — "six
1s ticks compressed to three" is a modelling choice no checker evaluates.

For a **defect** invariant, agreement means only that the *model* admits the
defective trace. Whether the shipped Dart admits it is a question for a test,
and `[adapters.dart] implemented_claims` is where the answer would be recorded.

## Running everything

```sh
formal/scripts/verify-all.sh list   # what exists, and what this machine can run
formal/scripts/verify-all.sh all    # every checker, then the matrix
STRICT=1 formal/scripts/verify-all.sh all   # a skip is a failure (release gate)
```

Individual engines: `verify-all.sh quint | apalache | tlc | playback-tlc |
retention`. A missing tool produces a named `SKIP` in the matrix, never a silent pass. That is
the one place this runner diverges from `flags-2-env`'s
`scripts/formal-check.sh`, which hard-fails because it always runs inside a nix
shell; the reasoning is in the header of `verify-all.sh`.

TLC needs `tla2tools.jar`, which is fetched and pinned rather than committed;
[`TLC.md`](TLC.md) says where it comes from and
[`scripts/tla2tools.lock`](scripts/tla2tools.lock) is the verified SHA-256 pin.
Both TLC runners fail closed when the jar is absent or does not match it.
