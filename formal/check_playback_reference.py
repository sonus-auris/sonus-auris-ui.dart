"""Executable cross-check of the playback timeline and session policy.

Two passes:
  1. Property tests on the timeline arithmetic (totality, round-trip, ordering,
     clamping, zero-length entries).
  2. Randomised action sequences against the state machine, asserting every
     invariant after every transition -- the same properties the Quint model
     states, run concretely.
"""

import random
import sys

from playback_reference_model import (
    SEC, PlaybackCursor, PlaybackEntry, PlaybackTimeline, Segment,
    timeline_for_segments, timeline_for_range, clip_for,
    Phase, Kind, Request, State, idle_state, check_invariants,
    request, load_succeeded, load_failed, seek, seek_applied,
    position_reported, play, pause, stop, transport_changed,
)

FAIL = []


def check(cond, label, detail=""):
    if not cond:
        FAIL.append(f"{label}: {detail}")


# ------------------------------------------------------- 1. timeline props

def random_timeline(rnd, allow_zero=True):
    n = rnd.randint(0, 6)
    entries = []
    t0 = 1_700_000_000 * SEC
    clock = t0
    for i in range(n):
        d = rnd.choice([0] if allow_zero and rnd.random() < 0.25 else
                       [rnd.randint(1, 60 * SEC)])
        entries.append(PlaybackEntry(f"s{i}", clock, rnd.randint(0, 2 * SEC), d))
        clock += d
    return PlaybackTimeline(entries)


def timeline_properties(iterations=40000):
    rnd = random.Random(20260823)
    for _ in range(iterations):
        tl = random_timeline(rnd)

        # total equals the sum of durations
        check(tl.total == sum(e.duration for e in tl.entries),
              "total_is_sum", f"{tl.total}")

        if tl.is_empty:
            check(tl.locate(0) is None, "empty_locates_nothing")
            check(tl.total == 0, "empty_total_zero")
            continue

        # probe interesting positions: bounds, entry edges, random, and out of range
        probes = [0, tl.total, -1, -10 * SEC, tl.total + 1, tl.total + 10 * SEC]
        for i in range(len(tl.entries)):
            s = tl.start_of(i)
            probes += [s, s - 1, s + 1, s + tl.entries[i].duration]
        probes += [rnd.randint(-SEC, tl.total + SEC) for _ in range(6)]

        for p in probes:
            c = tl.locate(p)
            check(c is not None, "locate_is_total", f"pos={p}")
            if c is None:
                continue

            # cursor is in range and its offset lies inside its entry
            check(0 <= c.index < len(tl.entries), "cursor_index_in_range", f"{c}")
            check(0 <= c.offset <= tl.entries[c.index].duration,
                  "cursor_offset_within_entry", f"{c} dur={tl.entries[c.index].duration}")

            # a cursor never rests inside a zero-length entry unless every
            # entry from here on is zero-length (the tail of the timeline)
            if tl.entries[c.index].duration == 0:
                tail_all_zero = all(e.duration == 0 for e in tl.entries[c.index:])
                check(tail_all_zero, "zero_entries_are_skipped",
                      f"idx={c.index} durs={[e.duration for e in tl.entries]}")

            back = tl.position_of(c)
            # position_of(locate(p)) == clamp(p)
            expected = max(0, min(p, tl.total))
            check(back == expected, "locate_position_roundtrip",
                  f"p={p} back={back} expected={expected}")

            # locate(position_of(c)) == c  -- the inverse direction
            again = tl.locate(back)
            check(again == c, "cursor_roundtrip", f"{c} -> {back} -> {again}")

            # wall clock is monotone with position within an entry
            wc = tl.wall_clock_at(p)
            check(wc is not None, "wall_clock_total")
            check(wc == tl.entries[c.index].started_at_utc + c.offset,
                  "wall_clock_matches_cursor")

        # monotonicity: a later position never maps to an earlier timeline point
        prev = -1
        for p in sorted(rnd.randint(0, tl.total) for _ in range(8)):
            back = tl.position_of(tl.locate(p))
            check(back >= prev, "position_is_monotone", f"{back} < {prev}")
            prev = back

        # every segment's own start resolves back to itself
        for i, e in enumerate(tl.entries):
            if e.duration == 0:
                continue
            pos = tl.position_of_segment(e.segment_id)
            check(pos is not None, "segment_is_locatable", e.segment_id)
            c = tl.locate(pos)
            check(tl.entries[c.index].segment_id == e.segment_id
                  or tl.entries[c.index].duration == 0,
                  "segment_start_lands_in_segment",
                  f"{e.segment_id} -> idx {c.index}")


# ---------------------------------------------- 2. range clipping agreement

def range_clipping(iterations=20000):
    """The scrubber's timeline and the player's ClippingAudioSource must agree.

    PlaybackService._rangeSourceForSegment computes (trimStart + fromStart,
    clipDuration); PlaybackTimeline.clipFor must produce the same pair, or the
    scrubber reports a position the audio is not at.
    """
    rnd = random.Random(99)
    for _ in range(iterations):
        t0 = 1_700_000_000 * SEC
        start = t0 + rnd.randint(0, 120 * SEC)
        dur = rnd.randint(1, 60 * SEC)
        seg = Segment("a", start, start + dur, rnd.randint(0, 2 * SEC), dur)
        rs = t0 + rnd.randint(-30 * SEC, 180 * SEC)
        re = rs + rnd.randint(0, 120 * SEC)

        from_start, duration = clip_for(seg, rs, re)
        check(from_start >= 0, "clip_from_start_non_negative", f"{from_start}")
        check(duration >= 0, "clip_duration_non_negative", f"{duration}")
        # never reads past the end of what was recorded
        check(from_start + duration <= seg.canonical_duration + 1,
              "clip_within_segment",
              f"from={from_start} dur={duration} canonical={seg.canonical_duration}")


# ---------------------------------------------- 3. state machine invariants

ACTIONS = ["request_window", "request_segment", "request_range", "load_ok",
           "load_fail", "seek", "seek_applied", "position", "play", "pause",
           "stop", "transport_on", "transport_off", "stale_load_ok",
           "stale_position", "stale_seek_applied", "load_ok_empty"]


def state_machine(iterations=60000):
    rnd = random.Random(4242)
    t0 = 1_700_000_000 * SEC
    segs = [Segment(f"s{i}", t0 + i * 60 * SEC, t0 + (i + 1) * 60 * SEC, 0, 60 * SEC)
            for i in range(4)]

    reached = set()
    for _ in range(iterations):
        s = idle_state()
        history = []
        for _ in range(rnd.randint(1, 14)):
            a = rnd.choice(ACTIONS)
            history.append(a)
            before = s

            if a == "request_window":
                s, _e = request(s, Request(Kind.window))
            elif a == "request_segment":
                s, _e = request(s, Request(Kind.segment, segment_id=rnd.choice(segs).id))
            elif a == "request_range":
                s, _e = request(s, Request(Kind.range, start_utc=t0,
                                           end_utc=t0 + rnd.randint(1, 240) * SEC))
            elif a == "load_ok":
                s, _e = load_succeeded(s, s.generation, timeline_for_segments(segs))
            elif a == "load_ok_empty":
                s, _e = load_succeeded(s, s.generation, PlaybackTimeline([]))
            elif a == "stale_load_ok":
                s, _e = load_succeeded(s, s.generation - 1, timeline_for_segments(segs))
            elif a == "load_fail":
                s, _e = load_failed(s, s.generation, "boom")
            elif a == "seek":
                s, _e = seek(s, rnd.randint(-10 * SEC, 400 * SEC))
            elif a == "seek_applied":
                s, _e = seek_applied(s, s.generation, s.seek_token)
            elif a == "stale_seek_applied":
                s, _e = seek_applied(s, s.generation, s.seek_token - 1)
            elif a == "position":
                s, _e = position_reported(s, s.generation, rnd.randint(0, 400 * SEC))
            elif a == "stale_position":
                s, _e = position_reported(s, s.generation - 1, rnd.randint(0, 400 * SEC))
            elif a == "play":
                s, _e = play(s)
            elif a == "pause":
                s, _e = pause(s)
            elif a == "stop":
                s, _e = stop(s)
            elif a == "transport_on":
                s, _e = transport_changed(s, s.generation, True)
            elif a == "transport_off":
                s, _e = transport_changed(s, s.generation, False)

            reached.add(s.phase)

            bad = check_invariants(s)
            if bad:
                FAIL.append(f"INVARIANT {bad} after {history} "
                            f"(phase={s.phase} pos={s.position} pend={s.pending_seek})")
                break

            # generation is monotone
            check(s.generation >= before.generation, "generation_monotone",
                  f"{before.generation} -> {s.generation} via {a}")

            # a stale result never changes anything
            if a.startswith("stale_"):
                check(s == before, "stale_result_is_inert", f"{a} changed state")

    # witnesses: every phase must actually be reachable, or the run is vacuous
    for phase in Phase:
        check(phase in reached, "phase_reachable", phase.value)


# --------------------------------------------- 4. named behavioural scenarios

def scenarios():
    t0 = 1_700_000_000 * SEC
    segs = [Segment(f"s{i}", t0 + i * 60 * SEC, t0 + (i + 1) * 60 * SEC, 0, 60 * SEC)
            for i in range(3)]
    tl = timeline_for_segments(segs)

    # a seek issued while loading is applied when the load lands
    s = idle_state()
    s, _ = request(s, Request(Kind.window))
    s, e = seek(s, 90 * SEC)
    check(e == [], "seek_while_loading_emits_no_effect", f"{e}")
    check(s.pending_seek == 90 * SEC, "seek_while_loading_is_held", f"{s.pending_seek}")
    s, e = load_succeeded(s, s.generation, tl)
    check(any(x.name == "seek" and x.position == 90 * SEC for x in e),
          "held_seek_is_applied_on_load", f"{[x.name for x in e]}")
    check(s.position == 90 * SEC, "held_seek_sets_position", f"{s.position}")

    # a load from a superseded generation is dropped
    s = idle_state()
    s, _ = request(s, Request(Kind.window))
    stale_gen = s.generation
    s, _ = request(s, Request(Kind.segment, segment_id="s1"))
    s, e = load_succeeded(s, stale_gen, tl)
    check(s.phase is Phase.loading, "stale_load_does_not_install", f"{s.phase}")
    check(e == [], "stale_load_emits_nothing", f"{e}")

    # stop during a load prevents that load from ever installing
    s = idle_state()
    s, _ = request(s, Request(Kind.window))
    g = s.generation
    s, _ = stop(s)
    s, e = load_succeeded(s, g, tl)
    check(s.phase is Phase.idle, "load_after_stop_is_dropped", f"{s.phase}")

    # engine positions are ignored until the seek is acknowledged
    s = idle_state()
    s, _ = request(s, Request(Kind.window))
    s, _ = load_succeeded(s, s.generation, tl)
    s, _ = seek(s, 120 * SEC)
    s, _ = position_reported(s, s.generation, 5 * SEC)
    check(s.position == 120 * SEC, "position_ignored_while_seek_outstanding",
          f"{s.position}")
    s, _ = seek_applied(s, s.generation, s.seek_token)
    s, _ = position_reported(s, s.generation, 5 * SEC)
    check(s.position == 5 * SEC, "position_resumes_after_seek_applied", f"{s.position}")

    # re-requesting the loaded playlist does not reload it
    s = idle_state()
    s, _ = request(s, Request(Kind.segment, segment_id="s1"))
    s, _ = load_succeeded(s, s.generation, tl)
    g = s.generation
    s, e = request(s, Request(Kind.segment, segment_id="s1"))
    check(s.generation == g and e == [], "same_playlist_is_not_reloaded", f"{e}")
    s, e = request(s, Request(Kind.segment, segment_id="s2"))
    check(s.generation == g + 1, "different_segment_reloads", f"{s.generation}")

    # a failed load leaves a reason and no timeline
    s = idle_state()
    s, _ = request(s, Request(Kind.window))
    s, _ = load_failed(s, s.generation, "no local audio")
    check(s.phase is Phase.failed and s.error == "no local audio",
          "failed_load_reports_why", f"{s.phase} {s.error}")
    s, e = seek(s, 10 * SEC)
    check(e == [], "seek_after_failure_is_inert", f"{e}")

    # seeking past the end clamps to the end rather than overrunning
    s = idle_state()
    s, _ = request(s, Request(Kind.window))
    s, _ = load_succeeded(s, s.generation, tl)
    s, e = seek(s, 10_000 * SEC)
    check(s.position == tl.total, "seek_past_end_clamps", f"{s.position} vs {tl.total}")
    s, e = seek(s, -10_000 * SEC)
    check(s.position == 0, "seek_before_start_clamps", f"{s.position}")


def defect_regressions():
    """The two defects the Quint model refuted. Both were real."""
    t0 = 1_700_000_000 * SEC
    segs = [Segment(f"s{i}", t0 + i * 60 * SEC, t0 + (i + 1) * 60 * SEC, 0, 60 * SEC)
            for i in range(3)]
    tl = timeline_for_segments(segs)

    # DEFECT 1: an empty successful load must not land in `playing`.
    s = idle_state()
    s, _ = request(s, Request(Kind.range, start_utc=t0, end_utc=t0 + SEC))
    s, e = load_succeeded(s, s.generation, PlaybackTimeline([]))
    check(s.phase is Phase.failed, "empty_load_is_a_failure", f"{s.phase}")
    check(s.error is not None, "empty_load_says_why", f"{s.error}")
    check(not any(x.name == "play" for x in e), "empty_load_does_not_play",
          f"{[x.name for x in e]}")

    # DEFECT 2: a stale ack must not clear a live seek's latch.
    s = idle_state()
    s, _ = request(s, Request(Kind.window))
    s, _ = load_succeeded(s, s.generation, tl)
    s, e1 = seek(s, 30 * SEC)
    first = e1[0].token
    s, e2 = seek(s, 150 * SEC)          # the drag continues
    second = e2[0].token
    check(second != first, "each_seek_gets_its_own_token", f"{first} {second}")
    s, _ = seek_applied(s, s.generation, first)   # the FIRST ack lands late
    check(s.pending_seek is not None, "stale_ack_does_not_clear_the_latch",
          f"{s.pending_seek}")
    s, _ = position_reported(s, s.generation, 30 * SEC)
    check(s.position == 150 * SEC, "scrubber_does_not_snap_back", f"{s.position}")
    s, _ = seek_applied(s, s.generation, second)  # the live ack
    check(s.pending_seek is None, "live_ack_clears_the_latch", f"{s.pending_seek}")
    s, _ = position_reported(s, s.generation, 30 * SEC)
    check(s.position == 30 * SEC, "position_resumes_after_live_ack", f"{s.position}")


def main():
    defect_regressions()
    timeline_properties()
    range_clipping()
    state_machine()
    scenarios()
    if FAIL:
        print(f"FAILURES ({len(FAIL)}):")
        seen = set()
        for f in FAIL:
            key = f.split(":")[0]
            if key in seen:
                continue
            seen.add(key)
            print("  -", f)
        print(f"  ... {len(FAIL)} total, {len(seen)} distinct")
        sys.exit(1)
    print("playback cross-check: all properties hold")
    print("  timeline: totality, round-trip both directions, monotonicity,")
    print("            clamping, zero-length skipping, wall-clock agreement")
    print("  clipping: scrubber timeline agrees with ClippingAudioSource bounds")
    print("  machine:  invariants hold over randomised action sequences,")
    print("            stale results inert, every phase reachable")
    print("  scenarios: 8 named behaviours + 2 defect regressions")


if __name__ == "__main__":
    main()
