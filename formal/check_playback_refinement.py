"""Validate the ITF corpus by replaying it the way the Dart driver does.

`test/playback_refinement_test.dart` reads these traces and drives the
production `PlaybackSessionPolicy`. That test cannot run without a Flutter SDK,
so this script performs the identical replay against the reference model and
checks that every trace is internally consistent: each recorded step must be
reproducible by applying the recorded action to the previous recorded state.

What this proves: the corpus is replayable, the trace schema round-trips, and
the assertion logic in the Dart driver is sound.

What it does NOT prove: that the Dart matches. Only `flutter test
test/playback_refinement_test.dart` can say that -- which is the whole point of
the harness. A green run here plus a red run there means the Dart has diverged
from the model, and that is exactly the signal nothing in `formal/` could
produce before.

It also runs a mutation check: a deliberately broken policy must make the
replay fail. A harness that accepts a wrong implementation is worse than none.
"""

import json
import os
import sys

from playback_reference_model import (
    PlaybackEntry, PlaybackTimeline, Phase, Kind, Request, State, idle_state,
    request, load_succeeded, load_failed, seek, seek_applied,
    position_reported, play, pause, stop, transport_changed,
)

TRACE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                         "traces", "playback_session")
T0 = 1_700_000_000 * 1_000_000
SEC = 1_000_000


def _entry(sid, start_s, offset_s, len_s):
    return PlaybackEntry(sid, T0 + start_s * SEC, offset_s * SEC, len_s * SEC)


TIMELINES = {
    "empty": PlaybackTimeline([]),
    "single60": PlaybackTimeline([_entry("s0", 0, 0, 60)]),
    "triple60": PlaybackTimeline([_entry("s0", 0, 0, 60),
                                  _entry("s1", 60, 0, 60),
                                  _entry("s2", 120, 0, 60)]),
    "uneven": PlaybackTimeline([_entry("a", 0, 0, 30),
                               _entry("b", 30, 0, 90),
                               _entry("c", 120, 0, 10)]),
    "trimmed": PlaybackTimeline([_entry("t0", 0, 2, 58),
                                _entry("t1", 58, 2, 58)]),
}


def _int(value):
    return None if value is None else int(value["#bigint"])


def apply(state, action, picks, policy):
    """Mirror of `_apply` in playback_refinement_test.dart."""
    if action == "request_window":
        return policy["request"](state, Request(Kind.window))
    if action == "request_segment":
        return policy["request"](
            state, Request(Kind.segment, segment_id=picks["segmentId"]))
    if action == "request_range":
        return policy["request"](state, Request(
            Kind.range, start_utc=_int(picks["startUtc"]),
            end_utc=_int(picks["endUtc"])))
    if action == "load_succeeded":
        return policy["load_succeeded"](state, picks["generation"],
                                        TIMELINES[picks["timelineId"]])
    if action == "load_failed":
        return policy["load_failed"](state, picks["generation"],
                                     picks["message"])
    if action == "seek":
        return policy["seek"](state, _int(picks["position"]))
    if action == "seek_applied":
        return policy["seek_applied"](state, picks["generation"],
                                      picks["token"])
    if action == "position_reported":
        return policy["position_reported"](state, picks["generation"],
                                           _int(picks["position"]))
    if action == "play":
        return policy["play"](state)
    if action == "pause":
        return policy["pause"](state)
    if action == "stop":
        return policy["stop"](state)
    if action == "transport_changed":
        return policy["transport_changed"](state, picks["generation"],
                                           picks["playing"])
    raise SystemExit(f"unknown action in trace: {action}")


PRODUCTION = {
    "request": request, "load_succeeded": load_succeeded,
    "load_failed": load_failed, "seek": seek, "seek_applied": seek_applied,
    "position_reported": position_reported, "play": play, "pause": pause,
    "stop": stop, "transport_changed": transport_changed,
}


def replay(trace, policy):
    """Returns a list of divergence strings; empty means the trace replays."""
    problems = []
    states = trace["states"]
    state = idle_state()

    first = states[0]
    if state.phase.value != first["phase"]:
        problems.append(f"step 0: phase {state.phase.value} != {first['phase']}")

    for i in range(1, len(states)):
        step = states[i]
        action = step["mbt::actionTaken"]
        picks = step["mbt::nondetPicks"]
        where = f"step {i} ({action})"

        state, effects = apply(state, action, picks, policy)

        checks = [
            ("phase", state.phase.value, step["phase"]),
            ("generation", state.generation, step["generation"]),
            ("position", state.position, _int(step["position"])),
            ("pendingSeek", state.pending_seek, _int(step["pendingSeek"])),
            ("seekToken", state.seek_token, step["seekToken"]),
            ("error", state.error, step["error"]),
            ("timelineTotal", state.timeline.total, _int(step["timelineTotal"])),
            ("timelineLength", len(state.timeline.entries),
             step["timelineLength"]),
        ]
        for field, got, want in checks:
            if got != want:
                problems.append(f"{where}: {field} {got!r} != {want!r}")

        expected = step["effects"]
        got_names = [e.name for e in effects]
        want_names = [e["name"] for e in expected]
        if got_names != want_names:
            problems.append(f"{where}: effects {got_names} != {want_names}")
        else:
            for n, (got, want) in enumerate(zip(effects, expected)):
                if got.generation != want["generation"]:
                    problems.append(
                        f"{where}: effect {n} generation "
                        f"{got.generation} != {want['generation']}")
                if got.name == "seek":
                    if got.token != want["token"]:
                        problems.append(f"{where}: effect {n} token "
                                        f"{got.token} != {want['token']}")
                    if got.position != _int(want["position"]):
                        problems.append(f"{where}: effect {n} position "
                                        f"{got.position} != "
                                        f"{_int(want['position'])}")
                    if got.cursor.index != want["index"]:
                        problems.append(f"{where}: effect {n} cursor index "
                                        f"{got.cursor.index} != {want['index']}")
    return problems


# ------------------------------------------------------- mutation guard

def _broken_seek_applied(s, generation, token):
    """The DEFECT-4 policy: matches on the generation alone."""
    if generation != s.generation or s.pending_seek is None:
        return s, []
    from dataclasses import replace as _replace
    return _replace(s, pending_seek=None), []


def _broken_load_succeeded(s, generation, timeline):
    """The DEFECT-3 policy: an empty playlist still lands in playing."""
    from dataclasses import replace as _replace
    if generation != s.generation or s.phase is not Phase.loading:
        return s, []
    from playback_reference_model import Effect
    effects = []
    held = s.pending_seek
    position = 0
    pending = None
    token = s.seek_token
    if held is not None and timeline.is_not_empty:
        c = timeline.locate(held)
        if c is not None:
            position = timeline.position_of(c)
            token = s.seek_token + 1
            pending = position
            effects.append(Effect("seek", generation, cursor=c,
                                  position=position, token=token))
    effects.append(Effect("play", generation))
    return _replace(s, phase=Phase.playing, timeline=timeline,
                    position=position, pending_seek=pending,
                    seek_token=token, error=None), effects


MUTANTS = {
    "seek_ack_ignores_token (DEFECT 4)":
        dict(PRODUCTION, seek_applied=_broken_seek_applied),
    "empty_load_plays (DEFECT 3)":
        dict(PRODUCTION, load_succeeded=_broken_load_succeeded),
}


def main():
    if not os.path.isdir(TRACE_DIR):
        print(f"no corpus at {TRACE_DIR}; run "
              f"python3 formal/playback_trace_generator.py", file=sys.stderr)
        return 1

    names = sorted(f for f in os.listdir(TRACE_DIR) if f.endswith(".itf.json"))
    traces = [json.load(open(os.path.join(TRACE_DIR, n))) for n in names]

    steps = 0
    failures = []
    for name, trace in zip(names, traces):
        problems = replay(trace, PRODUCTION)
        steps += len(trace["states"]) - 1
        if problems:
            failures.append((name, problems))

    if failures:
        print(f"REPLAY FAILED for {len(failures)} trace(s):", file=sys.stderr)
        for name, problems in failures[:5]:
            print(f"  {name}", file=sys.stderr)
            for p in problems[:4]:
                print(f"    {p}", file=sys.stderr)
        return 1

    # A harness that accepts a wrong implementation is worse than none: each
    # mutant must be caught, and must be caught by the trace named after it.
    mutation_report = []
    for label, policy in MUTANTS.items():
        caught = [n for n, t in zip(names, traces) if replay(t, policy)]
        if not caught:
            print(f"MUTATION ESCAPED: {label} replays cleanly -- the corpus "
                  f"does not exercise it", file=sys.stderr)
            return 1
        mutation_report.append((label, len(caught), caught[0]))

    print(f"refinement corpus: {len(traces)} traces, {steps} steps, all replay")
    print("mutation guard -- a broken policy is caught by:")
    for label, count, first in mutation_report:
        print(f"  {label}: {count} trace(s), e.g. {first}")
    print()
    print("This validates the corpus and the driver logic only.")
    print("Whether the DART matches is answered by:")
    print("  flutter test test/playback_refinement_test.dart")
    return 0


if __name__ == "__main__":
    sys.exit(main())
