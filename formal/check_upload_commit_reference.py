"""Executable cross-check of the durable segment-index commit path.

Four passes:

  1. Unit agreement with `SegmentUploadStateMachine` (the port must behave
     exactly like the Dart, or nothing below means anything).
  2. Named regression scenarios -- one per property, each a concrete
     interleaving of the production flows.
  3. Randomised interleavings of upload drain / segment closure / retention /
     record drop across every `await` in those flows.
  4. Refutation: the pre-fix logic (`--mode blind-splice`) must still break all
     four properties. A checker that passes on both versions is a decoy, and
     this repo already has one of those.

    python3 formal/check_upload_commit_reference.py                 # fixed
    python3 formal/check_upload_commit_reference.py --mode blind-splice

Properties
  P1 appended_segment_lost           a segment that was appended is never lost
                                     by a concurrent commit
  P2 tombstoned_segment_resurrected  an upload result never resurrects a
                                     segment retention deleted or tombstoned
  P3 stale_generation_commit         a stale generation's result never
                                     overwrites newer durable state
  P4 index_entry_lost                the index never loses an entry that no
                                     flow deleted
"""

import random
import sys

from upload_commit_reference_model import (
    MODE_BLIND_SPLICE, MODE_GENERATION_GUARD,
    PENDING, UPLOADING, UPLOADED, FAILED,
    Controller, Segment, World, Deadlock, interleave,
    begin, can_begin, fail, invalidate_for_local_deletion, project, restart,
    succeed,
)

PROPERTIES = [
    "appended_segment_lost",
    "tombstoned_segment_resurrected",
    "stale_generation_commit",
    "index_entry_lost",
]

FAIL = []


def check(cond, label, detail=""):
    if not cond:
        FAIL.append(f"{label}: {detail}")


def props(world):
    return {v.prop for v in world.violations}


def distinct(world):
    seen, out = set(), []
    for v in world.violations:
        key = (v.prop, v.detail)
        if key in seen:
            continue
        seen.add(key)
        out.append(v)
    return out


# ------------------------------------------------------------------ drive

def drive(world, flows, plan, max_steps=2000):
    """Advance named flows in the given order, then round-robin to the end."""
    gens = dict(flows)
    order = [n for n, _ in flows]
    done = set()

    def step(name):
        if name in done:
            return
        try:
            label = next(gens[name])
        except StopIteration:
            done.add(name)
            world.trace.append(f"{name}:done")
            world.check(f"{name}:done")
            return
        world.trace.append(f"{name}/{label}")
        world.check(f"{name}/{label}")

    for name in plan:
        step(name)
    steps = 0
    while len(done) < len(order):
        steps += 1
        if steps > max_steps:
            raise Deadlock(f"stuck: {[n for n in order if n not in done]}")
        for name in order:
            step(name)


def world_with(segments):
    w = World()
    w.durable = {s.id: s for s in segments}
    w.published = sorted(segments, key=lambda s: (s.started_at, s.id))
    for s in segments:
        w.created.add(s.id)
        w.rev[s.id] = 1
    return w


def local(sid, started, status=PENDING, **kw):
    return Segment(id=sid, started_at=started, local_path=f"/private/{sid}.wav",
                   upload_status=status, **kw)


# ------------------------------------------------ 1. state machine agreement

def state_machine_agreement():
    s = local("segment-1", 0)
    check(can_begin(s), "can_begin_pending")
    first = begin(s)
    check(first.active_upload_generation == 1, "begin_allocates_1",
          str(first.active_upload_generation))
    check(first.next_upload_generation == 2, "begin_advances_next")
    check(first.upload_status == UPLOADING, "begin_marks_uploading")

    restarted = restart(first)
    check(restarted.active_upload_generation == 0, "restart_clears_active")
    check(restarted.next_upload_generation == 2, "restart_keeps_next")

    second = begin(restarted)
    check(second.active_upload_generation == 2, "retry_advances_generation")

    stale_ok = succeed(second, 1, "stale/object", 1)
    stale_no = fail(second, 1, "late failure")
    check(stale_ok == second, "stale_success_stutters")
    check(stale_no == second, "stale_failure_stutters")

    done = succeed(second, 2, "verified/object", 2)
    check(done.upload_status == UPLOADED, "succeed_marks_uploaded")
    check(done.active_upload_generation == 0, "succeed_clears_active")
    check(done.acknowledged_upload_generation == 2, "succeed_acknowledges")
    check(done.is_uploaded, "succeed_is_verified")

    deleted = invalidate_for_local_deletion(first.copy_with(local_path=None))
    check(not deleted.is_local, "invalidated_is_not_local")
    check(deleted.active_upload_generation == 0, "invalidated_clears_active")
    check(deleted.next_upload_generation == 2, "invalidated_advances_next")
    check(not can_begin(deleted), "invalidated_cannot_begin")
    late = succeed(deleted, 1, "late/object", 3)
    check(late == deleted, "late_success_after_deletion_stutters")
    check(late.remote_key is None, "late_success_writes_no_remote_key")

    check(project(first) == {
        "status": "uploading", "isLocal": True, "hasVerifiedRemote": False,
        "nextGeneration": 2, "activeGeneration": 1,
        "acknowledgedGeneration": 0,
    }, "projection_is_stable", str(project(first)))


# ------------------------------------------------ 2. named scenarios (P1-P4)

def scenario_p1_appended_segment_lost(mode):
    """A segment closed while an upload result is in flight.

    The drain snapshots `_segments.value` before its `await saveSegments`; the
    recorder appends `segment-b` to the index during that await; the drain then
    writes its snapshot over the whole file.
    """
    a = local("segment-a", 0)
    b = local("segment-b", 10)
    w = world_with([a])
    c = Controller(w, mode)
    flows = [
        ("drain", c.drain_uploads({"segment-a": (True, "remote/a")})),
        ("close", c.on_segment_closed(b)),
    ]
    # drain gets as far as its in-flight PUT, the closure lands the append,
    # then the drain commits.
    plan = (["drain"] * 6 + ["close"] * 4 + ["drain"] * 4)
    drive(w, flows, plan)
    return w


def scenario_p2_tombstoned_segment_resurrected(mode):
    """Retention unlinks the plaintext while the PUT is in flight."""
    a = local("segment-a", 0)
    w = world_with([a])
    c = Controller(w, mode)
    flows = [
        ("drain", c.drain_uploads({"segment-a": (True, "remote/a")})),
        ("retention", c.enforce_retention({"segment-a"})),
    ]
    plan = (["drain"] * 6 + ["retention"] * 8 + ["drain"] * 4)
    drive(w, flows, plan)
    return w


def scenario_p3_stale_generation_commit(mode):
    """The result of an attempt whose authority was revoked mid-flight."""
    a = local("segment-a", 0)
    b = local("segment-b", 10)
    w = world_with([a])
    c = Controller(w, mode)
    flows = [
        ("drain", c.drain_uploads({"segment-a": (False, "network unreachable")})),
        ("retention", c.enforce_retention({"segment-a"})),
        ("close", c.on_segment_closed(b)),
    ]
    plan = (["drain"] * 6 + ["retention"] * 4 + ["close"] * 3
            + ["retention"] * 4 + ["drain"] * 4)
    drive(w, flows, plan)
    return w


def scenario_p4_index_entry_lost(mode):
    """A non-upload commit (permanent save) overwriting a concurrent append.

    `_replaceSegment` is also the permanent-save commit path. The entry it
    loses here was never touched by the upload drain and nothing deleted it.
    """
    a = local("segment-a", 0, status=UPLOADED, remote_key="remote/a")
    b = local("segment-b", 10)
    w = world_with([a])
    c = Controller(w, mode)
    saved = a.copy_with(permanent_remote_key="permanent/a")
    flows = [
        ("save", c.replace_segment(saved, "_savePermanently")),
        ("close", c.on_segment_closed(b)),
    ]
    plan = (["close"] * 4 + ["save"] * 3 + ["close"] * 3 + ["save"] * 3)
    drive(w, flows, plan)
    return w


SCENARIOS = [
    ("appended_segment_lost", scenario_p1_appended_segment_lost),
    ("tombstoned_segment_resurrected", scenario_p2_tombstoned_segment_resurrected),
    ("stale_generation_commit", scenario_p3_stale_generation_commit),
    ("index_entry_lost", scenario_p4_index_entry_lost),
]


def scenarios(mode):
    for prop, build in SCENARIOS:
        w = build(mode)
        if mode == MODE_BLIND_SPLICE:
            check(prop in props(w), f"scenario_refutes_{prop}",
                  f"expected {prop}, got {sorted(props(w))}")
            continue
        check(not w.violations, f"scenario_holds_{prop}",
              "; ".join(str(v) for v in distinct(w)))

    if mode != MODE_GENERATION_GUARD:
        return

    # Outcome assertions -- passing must mean the right thing happened, not
    # merely that nothing was checked.
    w = scenario_p1_appended_segment_lost(mode)
    check("segment-b" in w.durable, "p1_append_survives", sorted(w.durable))
    check(w.durable["segment-a"].is_uploaded, "p1_upload_still_commits",
          str(w.durable["segment-a"]))

    w = scenario_p2_tombstoned_segment_resurrected(mode)
    a = w.durable["segment-a"]
    check(not a.is_local, "p2_plaintext_stays_deleted", str(a))
    check(a.remote_key is None, "p2_late_success_is_dropped", str(a))
    check(a.active_upload_generation == 0, "p2_no_active_authority", str(a))

    w = scenario_p3_stale_generation_commit(mode)
    a = w.durable["segment-a"]
    check(not a.is_local, "p3_plaintext_stays_deleted", str(a))
    check("segment-b" in w.durable, "p3_append_survives", sorted(w.durable))
    check(a.next_upload_generation > a.acknowledged_upload_generation,
          "p3_generations_are_monotone", str(a))

    w = scenario_p4_index_entry_lost(mode)
    check("segment-b" in w.durable, "p4_append_survives", sorted(w.durable))
    check(w.durable["segment-a"].is_permanently_saved, "p4_save_still_commits",
          str(w.durable["segment-a"]))


# ------------------------------------------------- 3. randomised interleaving

def randomised(mode, iterations=4000, seed=20260823):
    rnd = random.Random(seed)
    broken = 0
    witnesses = set()
    for run in range(iterations):
        n = rnd.randint(1, 3)
        existing = [
            local(f"segment-{i}", i * 10,
                  status=rnd.choice([PENDING, UPLOADING, FAILED]))
            for i in range(n)
        ]
        w = world_with(existing)
        c = Controller(w, mode)
        ids = [s.id for s in existing]

        results = {}
        for sid in ids:
            results[sid] = ((True, f"remote/{sid}") if rnd.random() < 0.6
                            else (False, "network unreachable"))
        expiring = {sid for sid in ids if rnd.random() < 0.5}

        flows = [("drain", c.drain_uploads(results))]
        for k in range(rnd.randint(0, 2)):
            flows.append((f"close{k}",
                          c.on_segment_closed(local(f"new-{run}-{k}",
                                                    100 + k * 10))))
        for k in range(rnd.randint(0, 2)):
            flows.append((f"retention{k}", c.enforce_retention(expiring)))
        if rnd.random() < 0.25 and ids:
            flows.append(("drop", c.drop_cloud_expired({ids[0]})))
        rnd.shuffle(flows)

        try:
            interleave(w, flows, rnd)
        except Deadlock as error:
            FAIL.append(f"deadlock[{mode}]: {error}")
            break

        witnesses |= w.seen
        if w.violations:
            broken += 1
            if mode == MODE_GENERATION_GUARD:
                v = distinct(w)[0]
                FAIL.append(
                    f"INVARIANT {v.prop} -- {v.detail}\n      trace: "
                    + "\n             ".join(v.trace[-14:]))
                break

    required = {"segment_appended", "upload_attempt_started",
                "upload_result_committed", "retention_tombstoned",
                "records_dropped"}
    if mode == MODE_GENERATION_GUARD:
        required |= {"retention_invalidated_generation",
                     "upload_attempt_dropped"}
    for label in sorted(required):
        check(label in witnesses, "witness_reachable", label)
    return broken


# --------------------------------------------------------- 4. refutation

def refutation():
    """The pre-fix logic must still break every property.

    Without this, a checker that stopped exercising the interleaving would go
    on printing a green tick forever -- exactly the failure mode of
    `.github/workflows/formal-dart-upload-refinement.yml`.
    """
    broken = set()
    for prop, build in SCENARIOS:
        w = build(MODE_BLIND_SPLICE)
        broken |= props(w)
    for prop in PROPERTIES:
        check(prop in broken, "pre_fix_is_refuted",
              f"{prop} was NOT refuted by the pre-fix model")


def report(mode, broken):
    if FAIL:
        print(f"FAILURES ({len(FAIL)}) in mode {mode}:")
        seen = set()
        for f in FAIL:
            key = f.split(":")[0].split(" --")[0]
            if key in seen:
                continue
            seen.add(key)
            print("  -", f)
        print(f"  ... {len(FAIL)} total, {len(seen)} distinct")
        sys.exit(1)
    print(f"upload-commit cross-check ({mode}): all properties hold")
    print("  machine:   begin/succeed/fail/invalidateForLocalDeletion agree")
    print("             with lib/src/services/segment_upload_state_machine.dart")
    print("  scenarios: 4 named regressions, one per property, each a concrete")
    print("             interleaving of drain / closure / retention")
    print("  random:    4000 interleavings of the production flows across every")
    print("             await, invariants checked after every step")
    print("  refutation: the pre-fix logic still breaks all four properties")


def main():
    mode = MODE_GENERATION_GUARD
    if "--mode" in sys.argv:
        mode = sys.argv[sys.argv.index("--mode") + 1]
    if mode not in (MODE_BLIND_SPLICE, MODE_GENERATION_GUARD):
        print(f"unknown mode {mode}")
        sys.exit(2)

    state_machine_agreement()
    scenarios(mode)
    broken = randomised(mode)

    if mode == MODE_BLIND_SPLICE:
        print(f"mode {mode}: {broken}/4000 randomised interleavings violated "
              f"at least one property")
        print("named scenario counterexamples:")
        for prop, build in SCENARIOS:
            w = build(MODE_BLIND_SPLICE)
            for v in [x for x in distinct(w) if x.prop == prop][:1]:
                print(f"  [{v.prop}] {v.detail}")
                for line in v.trace[-10:]:
                    print(f"      {line}")
        if FAIL:
            print(f"UNEXPECTED FAILURES: {FAIL}")
            sys.exit(2)
        print("FAILED: the pre-fix commit path loses durable state "
              f"({broken} of 4000 interleavings)")
        sys.exit(1)

    refutation()
    report(mode, broken)


if __name__ == "__main__":
    main()
