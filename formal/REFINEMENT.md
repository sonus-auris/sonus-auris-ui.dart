# Model→code refinement for the playback session

`formal/` has had a standing gap that `CHECKERS.md` states plainly: a wrong
reading of the Dart is invisible to every checker in the directory. The models
describe a machine; the code implements one; nothing has ever checked that they
are the same machine. Every `fm.toml` in the repo carries a variant of
`replay-manifest-generated-ITF-through-the-production-X` under
`remaining_claims`, and none of them has been implemented.

This is that adapter, for the playback session.

## The loop

```
playback_session_policy.dart          the production state machine
        │
        │  faithful transliteration (hand-maintained)
        ▼
formal/playback_reference_model.py    executable model
        │
        │  walks its own state space, records every step
        ▼
formal/playback_trace_generator.py  ──▶  formal/traces/playback_session/*.itf.json
        │
        │  replayed step-by-step against the REAL policy
        ▼
test/playback_refinement_test.dart    ◀── the join
```

Each trace is ITF (the Apalache/Quint trace format) carrying Quint's
model-based-testing metadata — `mbt::actionTaken` and `mbt::nondetPicks` — so
the Dart driver knows which transition to apply and with what arguments. After
every step it asserts the production state matches the recorded state field by
field, **and** that the emitted effects match. That second half matters: a
policy that arrives at the right state while silently dropping a `SeekEffect`
would otherwise pass.

## Files

| Path | What it is |
|---|---|
| `formal/playback_trace_generator.py` | Walks the reference model, writes the corpus. Deterministic — same seed, same bytes. |
| `formal/traces/playback_session/*.itf.json` | 62 traces, 572 steps. 14 directed + 48 randomised. |
| `formal/check_playback_refinement.py` | Replays the corpus the way the Dart driver does, plus a mutation guard. Runs without any Dart toolchain. |
| `test/playback_refinement_test.dart` | The actual refinement check, against the production policy. |

## Running it

```bash
python3 formal/playback_trace_generator.py           # regenerate the corpus
python3 formal/playback_trace_generator.py --check   # CI: is the corpus current?
python3 formal/check_playback_refinement.py          # corpus + driver logic
flutter test test/playback_refinement_test.dart      # the real refinement check
```

Only the last line answers "does the Dart match". The first three are what can
run without a Flutter SDK, which is why they exist.

## Non-vacuity

A harness that accepts a wrong implementation is worse than none, so
`check_playback_refinement.py` re-runs the corpus against two deliberately
broken policies and fails if either replays cleanly:

```
mutation guard -- a broken policy is caught by:
  seek_ack_ignores_token (DEFECT 4): 3 trace(s), e.g. drag_across_a_reload.itf.json
  empty_load_plays (DEFECT 3): 12 trace(s), e.g. empty_load_is_a_failure.itf.json
```

Those are the two defects the Quint model refuted against the first draft of
the policy. Reintroducing either now breaks the corpus replay *and* the Dart
test, and the failure names the trace and the step.

The generator refuses to write a corpus that does not exercise every action,
every phase and every effect kind — coverage that shrinks silently is the other
way this kind of harness rots.

## Four traces are named after the defects they pin

| Trace | Pins |
|---|---|
| `empty_load_is_a_failure` | An empty playlist landing in `playing` — a trap where every seek and position report is discarded. |
| `drag_stale_ack` | A late acknowledgement clearing the latch for a live seek — the scrubber snapping back under the user's finger. |
| `long_drag_acks_out_of_order` | The same, with four outstanding seeks and shuffled acks. |
| `stop_beats_inflight_load` | A load in flight installing itself after teardown. |

## Wiring it into CI

`.github/workflows/formal-methods.yml`, in the `async-models` job, after the
existing model steps:

```yaml
      - name: Refinement corpus is current
        run: python3 formal/playback_trace_generator.py --check

      - name: Replay the corpus against the reference model
        run: python3 formal/check_playback_refinement.py

      - name: Replay the corpus against the production policy
        run: flutter test test/playback_refinement_test.dart
```

Add `formal/traces/**` and `test/playback_refinement_test.dart` to both
`paths:` filters, or an edit to the corpus will not trigger the workflow that
validates it.

## Manifest

`formal/playback_session.fm.toml` should move
`replay-manifest-generated-ITF-through-the-production-PlaybackSessionPolicy`
from `remaining_claims` to `implemented_claims`, and `[adapters.dart]` should
change from `status = "no-adapter-yet-model-is-the-only-checker"` to
`strategy = "json-lines-itf-driver"`, `status = "itf-replay-against-production-policy"`,
with `targets = ["lib/src/services/playback_session_policy.dart",
"test/playback_refinement_test.dart"]`.

## The honest caveat

This proves the Dart policy refines the *model*. It does not prove the model is
a correct reading of the Dart — that correspondence is hand-maintained, and a
transliteration error would produce a confidently green result over the wrong
machine. The mitigation is that the model is small, it lives next to the code
it mirrors, and both defects it has caught so far were real. Treat a green run
as "the code does what the model says", not "the code is correct".

It also says nothing about `PlaybackService`, the `just_audio` engine, or the
UI. The policy is pure; everything downstream of it is still only covered by
ordinary tests.
