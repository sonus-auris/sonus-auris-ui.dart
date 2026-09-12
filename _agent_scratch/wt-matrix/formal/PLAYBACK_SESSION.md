# The playback session

What this covers, what checks it, what the checks establish, and what they
do not. `formal/tlc/playback_session.tla` is the authority on the properties
themselves; this file is the argument for why they are the right ones and what
running them found.

## Three models of one machine

| model | engine | status |
|---|---|---|
| `formal/playback_session.qnt` | Quint / Apalache | **never executed** — quint installs from npm, which this environment cannot reach |
| `formal/playback_reference_model.py` + `check_playback_reference.py` | concrete, randomised | **executed** — real microsecond durations, real timeline arithmetic, `ClippingAudioSource` bounds |
| `formal/tlc/playback_session.tla` | TLC, exhaustive | **executed** — every ordering within the bounds, plus negation tests |

The two that run are complementary rather than redundant, and that is worth
being precise about, because "three models agree" is a much weaker claim than
it sounds if they all check the same thing.

* The **reference model** is concrete. It carries `Duration` as microseconds,
  builds real timelines from real segments, and checks that the scrubber's
  stitched position agrees with the `ClippingAudioSource` offsets the engine is
  actually given. It samples orderings randomly, so it reaches long sequences —
  but it cannot say it has seen them all.
* The **TLA+ module** is abstract. Durations are small integers and the
  timeline alphabet is four shapes. In exchange it is exhaustive over
  orderings within its bounds, and it can be mechanically mutated: turn a guard
  off and the property it protects must fail.

Neither subsumes the other. A defect in the arithmetic is the reference model's
to find; a defect in the ordering is TLC's.

### What the merge added

The reference model had the seek-token discipline in its transitions but not in
its invariant list, so a checker that only looks at one state at a time could
not see the two properties that are about a *sequence*. Both are now carried
there as monotone ghosts and asserted in `check_invariants`:

    seek_ack_matches_its_seek    an ack never clears a latch a NEWER seek needs
    no_stale_result_commits      nothing from a superseded generation is applied

Both were mutation-tested in place. Removing the `token != s.seek_token` check
refutes the first from a three-step sequence (`request_segment`, `seek`,
`stale_seek_applied`) and 700+ longer ones; removing the generation check in
`load_succeeded` refutes the second. A duplicated `loaded_has_a_timeline` was
also removed — harmless, but it made a count of "how many properties hold"
wrong.

## Why the Quint model never ran

`formal/playback_session.qnt` (1,029 lines) says so in its own header:

> VERIFICATION STATUS: this model has still never been typechecked, run, tested
> or verified.

That is honest and it is also the problem. Quint installs from npm, and the npm
registry is unreachable from the environment these models were authored in, so
the file had never been executed by any engine. A model that has never run is a
document, not evidence — and this one carried numbers ("refuted at depth 5")
derived from hand enumeration, which is exactly the kind of claim that goes
quietly wrong.

`formal/tlc/playback_session.tla` is a second, independent model of the same
machine, written from `playback_session_policy.dart` rather than from the
`.qnt`, and checked by the pinned `tla2tools.jar` — which needs only `java`, so
it runs where Quint cannot.

    formal/scripts/check-playback-session-tlc.sh          # all three passes
    formal/scripts/check-playback-session-tlc.sh list     # what would run

## What running it found

**Both defects the Quint model records are fixed in the Dart.**

| `.qnt` entry | what it says is missing | where the Dart has it now |
|---|---|---|
| DEFECT 1 `loaded_has_a_timeline` | no empty-timeline guard in `loadSucceeded`; a successful load of an empty playlist lands in `playing` over a zero-length timeline and becomes a trap | `playback_session_policy.dart:295` — `if (timeline.isEmpty) return loadFailed(state, generation, 'No local audio in that range.')` |
| DEFECT 2 `seek_ack_matches_its_seek` | a seek acknowledgement carries only a generation, so the first ack of a scrubber drag clears a latch a later seek still needs | `:381` allocates a monotone `seekToken`; `:404` matches on it as well as the generation |

Every line reference in the `.qnt` is 20–40 lines short of its target, for the
same reason: the Dart moved and nothing re-checked the model. Both entries are
annotated in place rather than deleted — the *shape* of a fixed defect is worth
keeping — and both properties are carried in the TLA+ module as **safety**
invariants that must hold.

That promotion is only worth something with a way to refute them on demand. A
fixed defect whose counterexample can no longer be produced is
indistinguishable from a defect that was never modelled, which is the whole
subject of `formal/VACUITY.md`. So each guard is a `CONSTANT` switch, and the
runner's `negations` pass turns each one off in turn and requires the invariant
it protects to fail:

    empty_load_guard_removed        LoadedHasATimeline        refuted, 3 states
    seek_token_guard_removed        SeekAckMatchesItsSeek     refuted, 6 states
    generation_guard_removed        NoStaleResultCommits      refuted, 4 states
    stop_and_phase_guards_removed   StopPreventsLateInstall   refuted, 4 states

The `seek_token_guard_removed` counterexample is exactly the drag the comment
at `policy:398-401` describes:

    RequestNew(1)
    LoadSucceededNoSeek(1, one-entry timeline)
    SeekOnLoaded(0)      acks = {(g1,t1)}   pend = 0   stok = 1
    SeekOnLoaded(0)      acks = {(g1,t1),(g1,t2)}      stok = 2
    SeekApplied(g1,t1)   pend cleared while (g1,t2) is still outstanding

With the guard on, that acknowledgement does not match and is dropped.

## A finding about the guards themselves

Every switch was also run alone against the whole safety conjunction:

    GenerationGuard      off  ->  VIOLATED
    EmptyLoadGuard       off  ->  VIOLATED
    SeekTokenGuard       off  ->  VIOLATED
    StopBumpsGeneration  off  ->  held
    LoadPhaseGuard       off  ->  held
    both of the last two off  ->  VIOLATED

The generation bump in `stop` (`policy:462`) and the `phase != loading` half of
the load guards (`:284`, `:339`) are **individually removable without refuting
any modelled property**. Only together do they matter.

That is defence in depth and it is deliberate. It is also a trap for a future
refactor: delete either one, run every check, see green — and be right. Delete
the second and a load still in flight can install itself after the stop that
voided it, leaving an engine advancing with nothing pointing at it. Neither
should be touched without the other, and that sentence is now in the module
beside both switches.

## The three passes, and why they differ

| pass | what it checks | `VIEW` | why |
|---|---|---|---|
| `safety` | `PlaybackSessionSafety`, 13 conjuncts | `Core` | the nine ghosts are monotone and gate nothing, so projecting them out of the dedup key cannot hide a reachable core state — and it keeps the graph at 5,079 distinct states |
| `witnesses` | 14, each expected to be **refuted** | none | a ghost projected out of the dedup key *can* hide a state that differs from a seen one only in that ghost, which is the very state a witness is trying to reach |
| `negations` | 4, one per guard | none | same reason |

Deadlock checking is off, and that is a modelling decision rather than an
oversight: running out of generations is a bound in the module, not a state the
app can be in, so a deadlock report here would name the bound.

## Executed numbers

    safety      60,959 states generated, 5,079 distinct, complete graph depth 14,
                no error found. All 13 conjuncts held.
    witnesses   14/14 refuted, counterexamples of 2-5 states.
    negations   4/4 refuted, at depths 3-6.

Exhaustive **within** the bounds — 3 generations, 2 seek tokens, 4 timelines,
6 probe positions — and silent outside them. Each bound is justified at its
definition in the module; the short version is that each is the smallest value
that can still express the situation the properties are about, and one of them
(the leading zero-length timeline entry) exists specifically so the
tie-resolves-to-the-later-index rule at `playback_timeline.dart:108-109` is
checked rather than assumed.

## What this does NOT establish

**Nothing about the Dart.** TLC checks the TLA+ module. The module was written
from the Dart by hand, so a transcription error is possible and would not be
caught here. The Dart-level evidence is `test/playback_session_policy_test.dart`
and `test/playback_timeline_test.dart`, neither of which is driven from this
model.

**Nothing about agreement with the Quint model.** Agreement is evidence when
two independent engines check the same claim. The `.qnt` has never run, so
there is no agreement to report there — only a drift report in one direction.
Where they disagree, this module follows the Dart.

Agreement with the **reference model** is real but narrow: the two were written
independently from the same Dart and hold the same six state-shape properties,
plus the two history properties the merge added. They do not overlap on
arithmetic (only the reference model has it) or on exhaustiveness (only this
module has it), so agreement covers the intersection and not more.

**Nothing outside the bounds.** A defect that needs four generations, or three
outstanding seeks, or a five-entry timeline, is outside what was checked.

## Next

1. Run `quint verify formal/playback_session.qnt` somewhere with npm, and
   reconcile. Disagreement is a question, not a failure.
2. Generate a trace corpus from this module and replay it against the real
   `PlaybackSessionPolicy` in Dart. That is the step that would make any of this
   evidence about the shipped code rather than about the model.
