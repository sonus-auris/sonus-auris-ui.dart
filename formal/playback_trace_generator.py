"""Generate ITF traces from the playback reference model, for replay through
the production Dart.

Every `formal/*.fm.toml` in this repo lists a variant of
`replay-manifest-generated-ITF-through-the-production-X` under
`remaining_claims`, and `formal/CHECKERS.md` says the quiet part out loud: a
wrong reading of the Dart is invisible to every checker in the directory. The
models and the code are two parallel universes with nothing joining them.

This closes that. The reference model walks its own state space and writes each
run as an ITF trace carrying Quint's model-based-testing metadata
(`mbt::actionTaken`, `mbt::nondetPicks`). `test/playback_refinement_test.dart`
reads those traces and drives the *production* `PlaybackSessionPolicy` through
the same actions, asserting the real Dart state matches the model's recorded
state after every single step.

That turns the model from a parallel artifact into a check on the code: if
someone edits `playback_session_policy.dart` so it no longer refines the model,
the Dart test goes red, naming the trace, the step and the field.

Output: formal/traces/playback_session/*.itf.json

Usage:
    python3 formal/playback_trace_generator.py            # write the corpus
    python3 formal/playback_trace_generator.py --check    # verify it is current
"""

import argparse
import json
import os
import random
import sys

from playback_reference_model import (
    SEC, PlaybackEntry, PlaybackTimeline,
    Phase, Kind, Request, idle_state,
    request, load_succeeded, load_failed, seek, seek_applied,
    position_reported, play, pause, stop, transport_changed,
)

OUT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "traces", "playback_session")

# ---------------------------------------------------------------------------
# Timeline catalogue.
#
# Traces reference a timeline by id rather than serialising durations, and the
# Dart driver rebuilds the identical timeline from the same table. Keeping the
# catalogue small and named is what makes a trace readable by a human trying to
# understand a counterexample.
# ---------------------------------------------------------------------------

T0 = 1_700_000_000 * SEC


def _uniform(n, seconds=60):
    return PlaybackTimeline([
        PlaybackEntry(f"s{i}", T0 + i * seconds * SEC, 0, seconds * SEC)
        for i in range(n)
    ])


TIMELINES = {
    "empty": PlaybackTimeline([]),
    "single60": _uniform(1),
    "triple60": _uniform(3),
    "uneven": PlaybackTimeline([
        PlaybackEntry("a", T0, 0, 30 * SEC),
        PlaybackEntry("b", T0 + 30 * SEC, 0, 90 * SEC),
        PlaybackEntry("c", T0 + 120 * SEC, 0, 10 * SEC),
    ]),
    # An overlap-trimmed timeline: the source offset is non-zero, which is what
    # the recorder actually produces. The cursor offset must stay relative to
    # the entry, not the file.
    "trimmed": PlaybackTimeline([
        PlaybackEntry("t0", T0, 2 * SEC, 58 * SEC),
        PlaybackEntry("t1", T0 + 58 * SEC, 2 * SEC, 58 * SEC),
    ]),
}


# ---------------------------------------------------------------------------
# Recording
# ---------------------------------------------------------------------------

def _micros(value):
    """ITF encodes integers outside the safe-double range as {"#bigint": "..."}.
    Durations in microseconds exceed 2^53 for nothing we generate, but the
    convention is what Quint's own traces use, so follow it."""
    return {"#bigint": str(value)}


def _state_record(state, timeline_id):
    return {
        "phase": state.phase.value,
        "generation": state.generation,
        "position": _micros(state.position),
        "pendingSeek": None if state.pending_seek is None
        else _micros(state.pending_seek),
        "seekToken": state.seek_token,
        "error": state.error,
        "timelineId": timeline_id,
        "timelineTotal": _micros(state.timeline.total),
        "timelineLength": len(state.timeline.entries),
        "requestKind": None if state.request is None else state.request.kind.value,
        "requestSegmentId": None if state.request is None
        else state.request.segment_id,
    }


class TraceBuilder:
    """Applies actions to the reference model while recording each step."""

    def __init__(self, name, description):
        self.name = name
        self.description = description
        self.state = idle_state()
        self.timeline_id = "empty"
        self.states = [dict(_state_record(self.state, self.timeline_id),
                            **{"#meta": {"index": 0},
                               "mbt::actionTaken": "init",
                               "mbt::nondetPicks": {}})]
        self.effects_seen = []

    def step(self, action, picks, transition, timeline_id=None):
        self.state, effects = transition
        if timeline_id is not None:
            self.timeline_id = timeline_id
        self.effects_seen.extend(e.name for e in effects)
        record = _state_record(self.state, self.timeline_id)
        record["#meta"] = {"index": len(self.states)}
        record["mbt::actionTaken"] = action
        record["mbt::nondetPicks"] = picks
        # The effects the model expects the service to perform. The Dart driver
        # asserts on these too -- a policy that reaches the right state by the
        # wrong route (say, silently dropping a SeekEffect) is still wrong.
        record["effects"] = [
            {"name": e.name, "generation": e.generation, "token": e.token,
             "position": None if e.position is None else _micros(e.position),
             "index": None if e.cursor is None else e.cursor.index,
             "offset": None if e.cursor is None else _micros(e.cursor.offset)}
            for e in effects
        ]
        self.states.append(record)
        return self

    # -- the actions, each mirroring one PlaybackSessionPolicy method --------

    def request_window(self):
        return self.step("request_window", {},
                         request(self.state, Request(Kind.window)))

    def request_segment(self, segment_id):
        return self.step("request_segment", {"segmentId": segment_id},
                         request(self.state,
                                 Request(Kind.segment, segment_id=segment_id)))

    def request_range(self, start_s, end_s):
        return self.step(
            "request_range",
            {"startUtc": _micros(T0 + start_s * SEC),
             "endUtc": _micros(T0 + end_s * SEC)},
            request(self.state, Request(Kind.range,
                                        start_utc=T0 + start_s * SEC,
                                        end_utc=T0 + end_s * SEC)))

    def load_succeeded(self, timeline_id, generation=None):
        gen = self.state.generation if generation is None else generation
        tl = TIMELINES[timeline_id]
        before = self.state
        transition = load_succeeded(self.state, gen, tl)
        # A dropped load must not change the recorded timeline either.
        installed = timeline_id if transition[0] is not before else self.timeline_id
        if transition[0].timeline.is_empty:
            installed = self.timeline_id if transition[0].phase is not Phase.failed \
                else "empty"
        return self.step("load_succeeded",
                         {"generation": gen, "timelineId": timeline_id},
                         transition, timeline_id=installed)

    def load_failed(self, message, generation=None):
        gen = self.state.generation if generation is None else generation
        transition = load_failed(self.state, gen, message)
        tid = "empty" if transition[0].timeline.is_empty else self.timeline_id
        return self.step("load_failed",
                         {"generation": gen, "message": message},
                         transition, timeline_id=tid)

    def seek(self, seconds):
        return self.step("seek", {"position": _micros(seconds * SEC)},
                         seek(self.state, seconds * SEC))

    def seek_applied(self, generation=None, token=None):
        gen = self.state.generation if generation is None else generation
        tok = self.state.seek_token if token is None else token
        return self.step("seek_applied", {"generation": gen, "token": tok},
                         seek_applied(self.state, gen, tok))

    def position_reported(self, seconds, generation=None):
        gen = self.state.generation if generation is None else generation
        return self.step("position_reported",
                         {"generation": gen,
                          "position": _micros(seconds * SEC)},
                         position_reported(self.state, gen, seconds * SEC))

    def play(self):
        return self.step("play", {}, play(self.state))

    def pause(self):
        return self.step("pause", {}, pause(self.state))

    def stop(self):
        transition = stop(self.state)
        tid = "empty" if transition[0].timeline.is_empty else self.timeline_id
        return self.step("stop", {}, transition, timeline_id=tid)

    def transport_changed(self, playing, generation=None):
        gen = self.state.generation if generation is None else generation
        return self.step("transport_changed",
                         {"generation": gen, "playing": playing},
                         transport_changed(self.state, gen, playing))

    def build(self):
        return {
            "#meta": {
                "format": "ITF",
                "format-description":
                    "https://apalache.informal.systems/docs/adr/015adr-trace.html",
                "source": "formal/playback_trace_generator.py",
                "model": "playback-session-v1",
                "description": self.description,
                "name": self.name,
                "varTypes": {
                    "phase": "Str", "generation": "Int", "position": "Int",
                    "pendingSeek": "Int | None", "seekToken": "Int",
                    "error": "Str | None", "timelineId": "Str",
                    "timelineTotal": "Int", "timelineLength": "Int",
                    "requestKind": "Str | None",
                    "requestSegmentId": "Str | None",
                },
            },
            "vars": ["phase", "generation", "position", "pendingSeek",
                     "seekToken", "error", "timelineId", "timelineTotal",
                     "timelineLength", "requestKind", "requestSegmentId"],
            "states": self.states,
        }


# ---------------------------------------------------------------------------
# Directed traces -- the behaviours a human would name
# ---------------------------------------------------------------------------

def directed():
    traces = []

    traces.append(
        TraceBuilder("happy_path",
                     "load, play, scrub, pause, resume, stop")
        .request_window().load_succeeded("triple60")
        .seek(90).seek_applied().position_reported(95)
        .pause().play().stop().build())

    traces.append(
        TraceBuilder("held_seek_applied_on_load",
                     "a scrub during loading is held and applied on arrival")
        .request_window().seek(120).load_succeeded("triple60")
        .seek_applied().position_reported(121).build())

    traces.append(
        TraceBuilder("stale_load_dropped",
                     "a load superseded by a newer request never installs")
        .request_window().request_segment("s1")
        .load_succeeded("triple60", generation=1)
        .load_succeeded("single60").build())

    traces.append(
        TraceBuilder("stop_beats_inflight_load",
                     "stop during a load prevents that load coming back")
        .request_window().stop()
        .load_succeeded("triple60", generation=1).build())

    traces.append(
        TraceBuilder("empty_load_is_a_failure",
                     "DEFECT 3: an empty playlist must not land in playing")
        .request_range(0, 1).load_succeeded("empty")
        .seek(10).build())

    traces.append(
        TraceBuilder("drag_stale_ack",
                     "DEFECT 4: a late ack for an earlier seek must not clear "
                     "the latch for a live one")
        .request_window().load_succeeded("triple60")
        .seek(30).seek(150).seek_applied(token=1)
        .position_reported(30).seek_applied(token=2)
        .position_reported(30).build())

    traces.append(
        TraceBuilder("long_drag_acks_out_of_order",
                     "a four-seek drag whose acks arrive shuffled: only the "
                     "newest token may clear the latch")
        .request_window().load_succeeded("uneven")
        .seek(10).seek(40).seek(80).seek(120)
        .seek_applied(token=2).position_reported(10)
        .seek_applied(token=1).position_reported(10)
        .seek_applied(token=3).position_reported(10)
        .seek_applied(token=4).position_reported(45).build())

    traces.append(
        TraceBuilder("drag_across_a_reload",
                     "a drag interrupted by a new request: the old tokens must "
                     "not survive into the new session")
        .request_window().load_succeeded("triple60")
        .seek(30).seek(90)
        .request_segment("s2").seek(15)
        .load_succeeded("single60")
        .seek_applied(token=2).seek_applied().build())

    traces.append(
        TraceBuilder("same_playlist_not_reloaded",
                     "tapping the row that is already playing is not a reload")
        .request_segment("s1").load_succeeded("triple60")
        .request_segment("s1").request_segment("s2").build())

    traces.append(
        TraceBuilder("clamping",
                     "seeks past either end clamp instead of overrunning")
        .request_window().load_succeeded("uneven")
        .seek(100000).seek_applied().seek(-5000).build())

    traces.append(
        TraceBuilder("trimmed_entries",
                     "overlap-trimmed entries: cursor offsets stay relative to "
                     "the entry, not the file")
        .request_window().load_succeeded("trimmed")
        .seek(58).seek_applied().position_reported(60).build())

    traces.append(
        TraceBuilder("failed_then_recovered",
                     "a failed load is inert until a new request")
        .request_window().load_failed("no local audio")
        .seek(10).play().pause()
        .request_segment("s0").load_succeeded("single60").build())

    traces.append(
        TraceBuilder("transport_ends_playlist",
                     "the engine halting on its own reads as paused")
        .request_window().load_succeeded("single60")
        .transport_changed(False).transport_changed(True)
        .transport_changed(False, generation=0).build())

    traces.append(
        TraceBuilder("stale_position_ignored",
                     "a position from a superseded generation is dropped")
        .request_window().load_succeeded("triple60")
        .position_reported(30).position_reported(90, generation=0)
        .build())

    return traces


# ---------------------------------------------------------------------------
# Randomised traces -- coverage the directed ones do not think of
# ---------------------------------------------------------------------------

RANDOM_ACTIONS = [
    "request_window", "request_segment", "request_range", "load_succeeded",
    "load_succeeded_empty", "load_failed", "seek", "seek_applied",
    "position_reported", "play", "pause", "stop", "transport_changed",
    "stale_load", "stale_position", "stale_ack",
]


def randomised(count=48, seed=20260823):
    rnd = random.Random(seed)
    traces = []
    for n in range(count):
        b = TraceBuilder(f"random_{n:03d}", "randomised exploration")
        for _ in range(rnd.randint(3, 12)):
            a = rnd.choice(RANDOM_ACTIONS)
            if a == "request_window":
                b.request_window()
            elif a == "request_segment":
                b.request_segment(rnd.choice(["s0", "s1", "s2"]))
            elif a == "request_range":
                lo = rnd.randint(0, 100)
                b.request_range(lo, lo + rnd.randint(1, 120))
            elif a == "load_succeeded":
                b.load_succeeded(rnd.choice(
                    ["single60", "triple60", "uneven", "trimmed"]))
            elif a == "load_succeeded_empty":
                b.load_succeeded("empty")
            elif a == "load_failed":
                b.load_failed("synthetic failure")
            elif a == "seek":
                # A scrubber drag is a burst of seeks, not one. Generating them
                # singly would leave the token discipline barely exercised.
                for _ in range(rnd.randint(1, 4)):
                    b.seek(rnd.randint(-30, 300))
            elif a == "seek_applied":
                b.seek_applied()
            elif a == "position_reported":
                b.position_reported(rnd.randint(0, 300))
            elif a == "play":
                b.play()
            elif a == "pause":
                b.pause()
            elif a == "stop":
                b.stop()
            elif a == "transport_changed":
                b.transport_changed(rnd.random() < 0.5)
            elif a == "stale_load":
                b.load_succeeded("triple60",
                                 generation=max(0, b.state.generation - 1))
            elif a == "stale_position":
                b.position_reported(rnd.randint(0, 300),
                                    generation=max(0, b.state.generation - 1))
            elif a == "stale_ack":
                b.seek_applied(
                    token=max(0, b.state.seek_token - rnd.randint(1, 3)))
        traces.append(b.build())
    return traces


# ---------------------------------------------------------------------------
# Coverage -- a corpus that never exercises a transition proves nothing
# ---------------------------------------------------------------------------

REQUIRED_ACTIONS = {
    "request_window", "request_segment", "request_range", "load_succeeded",
    "load_failed", "seek", "seek_applied", "position_reported", "play",
    "pause", "stop", "transport_changed",
}
REQUIRED_PHASES = {p.value for p in Phase}
REQUIRED_EFFECTS = {"load", "seek", "play", "pause", "stop"}


def coverage(traces):
    actions, phases, effects = set(), set(), set()
    steps = 0
    for t in traces:
        for s in t["states"]:
            actions.add(s["mbt::actionTaken"])
            phases.add(s["phase"])
            for e in s.get("effects", []):
                effects.add(e["name"])
            steps += 1
    missing = []
    if REQUIRED_ACTIONS - actions:
        missing.append(f"actions {sorted(REQUIRED_ACTIONS - actions)}")
    if REQUIRED_PHASES - phases:
        missing.append(f"phases {sorted(REQUIRED_PHASES - phases)}")
    if REQUIRED_EFFECTS - effects:
        missing.append(f"effects {sorted(REQUIRED_EFFECTS - effects)}")
    return steps, missing


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true",
                        help="fail if the on-disk corpus differs")
    args = parser.parse_args()

    traces = directed() + randomised()
    steps, missing = coverage(traces)
    if missing:
        print("corpus does not exercise: " + "; ".join(missing), file=sys.stderr)
        return 1

    os.makedirs(OUT_DIR, exist_ok=True)
    stale = []
    for t in traces:
        path = os.path.join(OUT_DIR, f"{t['#meta']['name']}.itf.json")
        body = json.dumps(t, indent=2, sort_keys=True) + "\n"
        if args.check:
            if not os.path.exists(path) or open(path).read() != body:
                stale.append(os.path.basename(path))
        else:
            with open(path, "w") as fh:
                fh.write(body)

    if args.check:
        if stale:
            print(f"corpus is stale ({len(stale)}): {stale[:5]}", file=sys.stderr)
            print("regenerate with python3 formal/playback_trace_generator.py",
                  file=sys.stderr)
            return 1
        print(f"corpus is current: {len(traces)} traces, {steps} steps")
        return 0

    print(f"wrote {len(traces)} traces ({steps} steps) to {OUT_DIR}")
    print(f"  directed  {len(directed())}")
    print(f"  random    {len(randomised())}")
    print("  covers every action, every phase, every effect kind")
    print("Replay them through the production Dart with:")
    print("  flutter test test/playback_refinement_test.dart")
    return 0


if __name__ == "__main__":
    sys.exit(main())
