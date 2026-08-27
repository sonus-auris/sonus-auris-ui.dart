"""Executable reference model for the durable segment-index commit path.

A faithful transliteration -- deliberately NOT an improved version -- of:

  * `AppController._replaceSegment`      (lib/src/app/app_controller.dart)
  * `AppController._drainUploads`        (same file)
  * `AppController._onSegmentClosed`     (same file)
  * `AppController._enforceRetention`    (same file)
  * `SegmentIndex.loadSegments` / `saveSegments` / `upsertSegment` /
    `enforceDeviceRetention` / `dropCloudExpiredRecords`
                                         (lib/src/services/segment_index.dart)
  * `SegmentUploadStateMachine`          (lib/src/services/segment_upload_state_machine.dart)
  * `SegmentIndexCommit`                 (same file) -- the pure half of the
    guarded commit; `Controller.commit_segment_mutation` below is the
    serialised half, `AppController._commitSegmentMutation`.

It exists for the same reason `formal/playback_reference_model.py` exists: the
Quint model cannot be executed here (no quint binary, no network) and the Dart
cannot be run either (no Flutter SDK), so this is the only checker that runs.

Run it with `python3 formal/check_upload_commit_reference.py`. If it fails, the
bug is in the Dart -- fix the Dart and mirror the fix here, never the other way
round.

HOW THE INTERLEAVING IS MODELLED
--------------------------------
Dart is single-threaded: two `async` flows can only interleave at an `await`.
Every flow below is a Python generator whose `yield` points are exactly the
`await`s of the Dart it transliterates, and `interleave()` schedules them
round-robin at random. Nothing interleaves inside a step, which is precisely
the Dart guarantee.

The two modes are the two versions of the production code:

  MODE_BLIND_SPLICE     -- `_replaceSegment` splices into the pre-`await`
                           `_segments.value` snapshot and overwrites the whole
                           index file; the drain never touches the generation
                           fields. This is production before the fix.
  MODE_GENERATION_GUARD -- every durable read-modify-write runs inside one
                           serialised critical section that re-reads the index
                           after the `await`, and the upload drain commits
                           through `SegmentUploadStateMachine.begin/succeed/
                           fail`, with `invalidateForLocalDeletion` applied
                           where retention intersects an in-flight attempt.
                           This is production after the fix.
"""

from dataclasses import dataclass, replace
from typing import Callable, Dict, List, Optional, Set, Tuple

MODE_BLIND_SPLICE = "blind-splice"
MODE_GENERATION_GUARD = "generation-guarded"

PENDING = "pending"
UPLOADING = "uploading"
UPLOADED = "uploaded"
FAILED = "failed"
LOCAL_ONLY = "localOnly"

RETRYABLE = (PENDING, UPLOADING, FAILED)

RETENTION_EXPIRED_PREFIX = "Local plaintext expired before backup completed"


# ------------------------------------------------------------------- model

@dataclass(frozen=True)
class Segment:
    """The `RecordingSegment` fields this commit path reads or writes."""
    id: str
    started_at: int
    local_path: Optional[str] = None
    upload_status: str = PENDING
    remote_key: Optional[str] = None
    uploaded_at: Optional[int] = None
    permanent_remote_key: Optional[str] = None
    error: Optional[str] = None
    next_upload_generation: int = 1
    active_upload_generation: int = 0
    acknowledged_upload_generation: int = 0

    @property
    def is_local(self) -> bool:
        return self.local_path is not None and self.local_path != ""

    @property
    def is_uploaded(self) -> bool:
        return (self.upload_status == UPLOADED
                and self.remote_key is not None
                and self.remote_key.strip() != "")

    @property
    def is_permanently_saved(self) -> bool:
        return (self.permanent_remote_key is not None
                and self.permanent_remote_key.strip() != "")

    def copy_with(self, **kw) -> "Segment":
        return replace(self, **kw)


# ------------------------------------------- SegmentUploadStateMachine port

def _at_least(value: int, minimum: int) -> int:
    return minimum if value < minimum else value


def _next_generation(segment: Segment) -> int:
    generation = _at_least(segment.next_upload_generation, 1)
    generation = _at_least(generation, segment.active_upload_generation + 1)
    generation = _at_least(generation, segment.acknowledged_upload_generation + 1)
    return generation


def can_begin(segment: Segment) -> bool:
    return segment.is_local and segment.upload_status in RETRYABLE


def begin(segment: Segment) -> Segment:
    if not can_begin(segment):
        raise ValueError(
            "Upload attempts require local plaintext in a retryable state.")
    generation = _next_generation(segment)
    return segment.copy_with(
        upload_status=UPLOADING,
        next_upload_generation=generation + 1,
        active_upload_generation=generation,
        error=None,
    )


def succeed(current: Segment, generation: int, remote_key: str,
            uploaded_at: int) -> Segment:
    key = remote_key.strip()
    if generation <= 0:
        raise ValueError("generation must be positive")
    if key == "":
        raise ValueError("remoteKey must not be empty")
    if current.active_upload_generation != generation:
        return current
    return current.copy_with(
        upload_status=UPLOADED,
        remote_key=key,
        uploaded_at=uploaded_at,
        active_upload_generation=0,
        acknowledged_upload_generation=generation,
        next_upload_generation=_at_least(current.next_upload_generation,
                                         generation + 1),
        error=None,
    )


def fail(current: Segment, generation: int, error: Optional[str]) -> Segment:
    if generation <= 0:
        raise ValueError("generation must be positive")
    if current.active_upload_generation != generation:
        return current
    return current.copy_with(
        upload_status=FAILED,
        active_upload_generation=0,
        next_upload_generation=_at_least(current.next_upload_generation,
                                         generation + 1),
        error=error,
    )


def invalidate_for_local_deletion(segment: Segment) -> Segment:
    invalidated = segment.active_upload_generation
    return segment.copy_with(
        active_upload_generation=0,
        next_upload_generation=(
            _at_least(segment.next_upload_generation, 1) if invalidated <= 0
            else _at_least(segment.next_upload_generation, invalidated + 1)),
    )


def restart(segment: Segment) -> Segment:
    return invalidate_for_local_deletion(segment)


def project(segment: Segment) -> Dict[str, object]:
    return {
        "status": segment.upload_status,
        "isLocal": segment.is_local,
        "hasVerifiedRemote": segment.is_uploaded,
        "nextGeneration": segment.next_upload_generation,
        "activeGeneration": segment.active_upload_generation,
        "acknowledgedGeneration": segment.acknowledged_upload_generation,
    }


# ------------------------------------------------------------------- world

def _sorted(segments: List[Segment]) -> List[Segment]:
    # SegmentIndex.saveSegments sorts by startedAtUtc; id breaks ties so the
    # model is deterministic where Dart's sort is merely stable.
    return sorted(segments, key=lambda s: (s.started_at, s.id))


def _index_of(segments: List[Segment], segment_id: str) -> int:
    for i, s in enumerate(segments):
        if s.id == segment_id:
            return i
    return -1


@dataclass
class Violation:
    prop: str
    detail: str
    trace: Tuple[str, ...]

    def __str__(self) -> str:
        return f"{self.prop}: {self.detail}"


class World:
    """The durable index file, the in-memory `_segments` subject, and ghosts."""

    def __init__(self) -> None:
        self.durable: Dict[str, Segment] = {}      # segments.v1.json
        self.published: List[Segment] = []         # _segments.value
        self.lock_holder: Optional[str] = None     # fixed mode only

        # Ghost state. None of it is readable by the transliterated code.
        self.rev: Dict[str, int] = {}      # durable revision, per segment id
        self.created: Set[str] = set()     # ids that were ever durable
        self.appended: Set[str] = set()    # ids appended by segment closure
        self.dropped: Set[str] = set()     # ids some flow deliberately removed
        self.plaintext_deleted: Set[str] = set()   # artifacts unlinked
        self.tombstoned: Set[str] = set()  # deletion is durable in the index
        self.committed_uploads: Set[str] = set()
        self.trace: List[str] = []
        self.violations: List[Violation] = []
        self.seen: Set[str] = set()        # witness labels, for vacuity checks

    # -- ghost helpers ----------------------------------------------------
    def witness(self, label: str) -> None:
        self.seen.add(label)

    def violate(self, prop: str, detail: str) -> None:
        self.violations.append(Violation(prop, detail, tuple(self.trace)))

    # -- SegmentIndex -----------------------------------------------------
    def load_segments(self) -> List[Segment]:
        return _sorted(list(self.durable.values()))

    def save_segments(self, segments: List[Segment], actor: str,
                      commit: Optional[Tuple[str, int, int]] = None) -> None:
        """`SegmentIndex.saveSegments` -- a whole-file overwrite.

        Every id absent from `segments` disappears from the index. That is
        faithful: the Dart serialises exactly the list it was handed.
        """
        new = {s.id: s for s in _sorted(segments)}

        if commit is not None:
            segment_id, generation, observed_rev = commit
            current = self.durable.get(segment_id)
            incoming = new.get(segment_id)
            if current is not None and incoming is not None and incoming != current:
                if self.rev.get(segment_id, 0) != observed_rev:
                    self.violate(
                        "stale_generation_commit",
                        f"{actor} committed {segment_id} from a snapshot at "
                        f"revision {observed_rev} while the durable index had "
                        f"advanced to revision {self.rev.get(segment_id, 0)}")
                elif current.active_upload_generation != generation:
                    self.violate(
                        "stale_generation_commit",
                        f"{actor} committed {segment_id} for generation "
                        f"{generation} while the active generation is "
                        f"{current.active_upload_generation}")

        for sid, seg in new.items():
            if self.durable.get(sid) != seg:
                self.rev[sid] = self.rev.get(sid, 0) + 1
            self.created.add(sid)
        for sid in self.durable:
            if sid not in new:
                self.rev[sid] = self.rev.get(sid, 0) + 1
        self.durable = new

    def apply_tombstone(self, segment: Segment, cutoff: int,
                        expired_before_backup: bool) -> Segment:
        """`SegmentIndex._applyTombstone`."""
        expired = expired_before_backup
        return segment.copy_with(
            local_path=None,
            upload_status=FAILED if expired else segment.upload_status,
            error=(f"{RETENTION_EXPIRED_PREFIX} at {cutoff}."
                   if expired else segment.error),
        )

    # -- properties -------------------------------------------------------
    def check(self, where: str) -> None:
        # P1: a segment the recorder appended is never lost by a concurrent
        #     commit.
        for sid in sorted(self.appended - self.dropped):
            if sid not in self.durable:
                self.violate(
                    "appended_segment_lost",
                    f"{sid} was appended by segment closure and is absent from "
                    f"the index after {where}")

        # P2: an upload result never resurrects a segment retention deleted or
        #     tombstoned.
        for sid in sorted(self.tombstoned):
            seg = self.durable.get(sid)
            if seg is not None and seg.is_local:
                self.violate(
                    "tombstoned_segment_resurrected",
                    f"{sid} was tombstoned (plaintext unlinked) yet the index "
                    f"names localPath={seg.local_path!r} after {where}")
        for sid in sorted(self.dropped):
            if sid in self.durable:
                self.violate(
                    "tombstoned_segment_resurrected",
                    f"{sid} was dropped from the index yet reappeared after "
                    f"{where}")

        # P4: the index never loses an entry that no flow deleted.
        for sid in sorted(self.created - self.dropped):
            if sid not in self.durable:
                self.violate(
                    "index_entry_lost",
                    f"{sid} was durable and no flow deleted it, yet it is "
                    f"absent from the index after {where}")

        # P3 (stale_generation_commit) is reported by `save_segments`, because
        # it is a property of a transition rather than of a state.


# -------------------------------------------------------------- controller

class Controller:
    """`AppController`, restricted to the flows that write the index."""

    def __init__(self, world: World, mode: str) -> None:
        self.world = world
        self.mode = mode
        self.pending_commit: Optional[Tuple[str, int, int]] = None

    @property
    def guarded(self) -> bool:
        return self.mode == MODE_GENERATION_GUARD

    # -- the serialised critical section (fixed mode only) ----------------
    def _acquire(self, who: str):
        w = self.world
        while w.lock_holder is not None:
            yield f"blocked({who} behind {w.lock_holder})"
        w.lock_holder = who

    def _release(self) -> None:
        self.world.lock_holder = None

    # -- AppController._replaceSegment ------------------------------------
    def replace_segment(self, segment: Segment, actor: str = "_replaceSegment"):
        if self.guarded:
            return self.commit_segment_mutation(
                segment.id, lambda current: segment, actor)
        return self._replace_segment_blind(segment, actor)

    def _replace_segment_blind(self, segment: Segment, actor: str):
        """Production before the fix.

        ```dart
        Future<void> _replaceSegment(RecordingSegment segment) async {
          final segments = [..._segments.value];      // pre-await snapshot
          final index = segments.indexWhere((item) => item.id == segment.id);
          if (index == -1) { segments.add(segment); } else { segments[index] = segment; }
          segments.sort(...);
          await _segmentIndex.saveSegments(segments); // whole-file overwrite
          _segments.add(segments);
        }
        ```
        """
        w = self.world
        segments = list(w.published)
        index = _index_of(segments, segment.id)
        if index == -1:
            segments.append(segment)
        else:
            segments[index] = segment
        segments = _sorted(segments)
        commit, self.pending_commit = self.pending_commit, None
        yield f"{actor}:await saveSegments"
        w.save_segments(segments, actor, commit)
        w.published = segments

    def commit_segment_mutation(
            self, segment_id: str,
            mutate: Callable[[Optional[Segment]], Optional[Segment]],
            actor: str = "_commitSegmentMutation"):
        """Production after the fix.

        Runs inside the index lock, re-reads the index AFTER the await, and
        lets `mutate` drop the commit by returning null.
        """
        w = self.world
        yield from self._acquire(actor)
        try:
            yield f"{actor}:await loadSegments"
            segments = w.load_segments()
            index = _index_of(segments, segment_id)
            current = None if index == -1 else segments[index]
            nxt = mutate(current)
            if nxt is None:
                w.published = segments
                self.pending_commit = None
                return
            if index == -1:
                segments.append(nxt)
            else:
                segments[index] = nxt
            segments = _sorted(segments)
            commit, self.pending_commit = self.pending_commit, None
            yield f"{actor}:await saveSegments"
            w.save_segments(segments, actor, commit)
            w.published = segments
        finally:
            self._release()

    # -- AppController._onSegmentClosed -----------------------------------
    def on_segment_closed(self, segment: Segment):
        w = self.world
        yield "_onSegmentClosed:await _attachGeoTag"
        tagged = segment
        if self.guarded:
            yield from self.commit_segment_mutation(
                tagged.id, lambda current: tagged, "_onSegmentClosed")
        else:
            # SegmentIndex.upsertSegment: load, splice, save -- with an await
            # between the read and the write.
            yield "upsertSegment:await loadSegments"
            segments = w.load_segments()
            index = _index_of(segments, tagged.id)
            if index == -1:
                segments.append(tagged)
            else:
                segments[index] = tagged
            yield "upsertSegment:await saveSegments"
            w.save_segments(segments, "upsertSegment")
        w.appended.add(tagged.id)
        w.witness("segment_appended")
        yield "_onSegmentClosed:await spectralSidecar"
        yield "_onSegmentClosed:await loadSegments"
        w.published = w.load_segments()

    # -- AppController._drainUploads --------------------------------------
    def drain_uploads(self, results: Dict[str, Tuple[bool, str]]):
        """`results` maps segment id -> (isSuccess, remoteKeyOrError)."""
        w = self.world
        yield "_drainUploads:await _refreshTransferStatus"
        yield "_drainUploads:await _ensureFreshSupabaseToken"
        yield "_drainUploads:await loadSegments"
        segments = w.load_segments()
        pending = [s for s in segments
                   if s.local_path is not None and s.upload_status in RETRYABLE]
        pending = sorted(pending, key=lambda s: (s.started_at, s.id))
        for segment in pending:
            if self.guarded:
                yield from self._attempt_guarded(segment, results)
            else:
                yield from self._attempt_blind(segment, results)

    def _attempt_blind(self, segment: Segment,
                       results: Dict[str, Tuple[bool, str]]):
        """Production before the fix: no generation is ever allocated."""
        w = self.world
        if segment.local_path is None:
            return
        uploading = segment.copy_with(upload_status=UPLOADING, error=None)
        yield from self.replace_segment(uploading, "_drainUploads:begin")
        generation = uploading.active_upload_generation      # always 0
        observed_rev = w.rev.get(segment.id, 0)
        w.witness("upload_attempt_started")
        yield "_drainUploads:await PUT"
        ok, payload = results.get(segment.id, (True, f"remote/{segment.id}"))
        yield "_drainUploads:await PUT/result"
        if ok:
            updated = uploading.copy_with(
                upload_status=UPLOADED, remote_key=payload,
                uploaded_at=1, error=None)
        else:
            updated = uploading.copy_with(upload_status=FAILED, error=payload)
        self.pending_commit = (segment.id, generation, observed_rev)
        w.committed_uploads.add(segment.id)
        w.witness("upload_result_committed")
        yield from self.replace_segment(updated, "_drainUploads:commit")

    def _attempt_guarded(self, segment: Segment,
                         results: Dict[str, Tuple[bool, str]]):
        """Production after the fix: begin / succeed / fail."""
        w = self.world
        begun: List[Optional[Segment]] = [None]

        def start(current: Optional[Segment]) -> Optional[Segment]:
            if current is None or not can_begin(current):
                return None
            started = begin(current)
            begun[0] = started
            return started

        yield from self.commit_segment_mutation(
            segment.id, start, "_drainUploads:begin")
        attempt = begun[0]
        if attempt is None or attempt.local_path is None:
            w.witness("upload_attempt_dropped")
            return
        generation = attempt.active_upload_generation
        w.witness("upload_attempt_started")
        yield "_drainUploads:await PUT"
        ok, payload = results.get(segment.id, (True, f"remote/{segment.id}"))
        yield "_drainUploads:await PUT/result"

        def commit(current: Optional[Segment]) -> Optional[Segment]:
            if current is None:
                return None
            self.pending_commit = (segment.id, generation,
                                   w.rev.get(segment.id, 0))
            if ok and payload.strip() != "":
                return succeed(current, generation, payload, 1)
            return fail(current, generation,
                        payload if not ok else "Upload returned no remote key")

        w.committed_uploads.add(segment.id)
        w.witness("upload_result_committed")
        yield from self.commit_segment_mutation(
            segment.id, commit, "_drainUploads:commit")

    # -- AppController._enforceRetention ----------------------------------
    def enforce_retention(self, expiring: Set[str], cutoff: int = 100):
        if self.guarded:
            return self._enforce_retention_guarded(expiring, cutoff)
        return self._enforce_retention_blind(expiring, cutoff)

    def _enforce_retention_blind(self, expiring: Set[str], cutoff: int):
        w = self.world
        yield "_enforceRetention:await loadSegments"
        segments = w.load_segments()
        yield from self._device_retention(segments, expiring, cutoff,
                                          "enforceDeviceRetention")

    def _enforce_retention_guarded(self, expiring: Set[str], cutoff: int):
        w = self.world
        yield from self._acquire("_enforceRetention")
        try:
            yield "_enforceRetention:await loadSegments"
            segments = w.load_segments()
            # Invalidate in-flight upload authority BEFORE local deletion
            # becomes durable.
            guarded = [invalidate_for_local_deletion(s)
                       if (s.is_local and s.id in expiring) else s
                       for s in segments]
            if guarded != segments:
                w.witness("retention_invalidated_generation")
            yield "_enforceRetention:await saveSegments(invalidated)"
            w.save_segments(guarded, "_enforceRetention:invalidate")
            yield from self._device_retention(guarded, expiring, cutoff,
                                              "enforceDeviceRetention")
        finally:
            self._release()

    def _device_retention(self, segments: List[Segment], expiring: Set[str],
                          cutoff: int, actor: str):
        """`SegmentIndex.enforceDeviceRetention`."""
        w = self.world
        updated: List[Segment] = []
        completed: List[str] = []
        for segment in segments:
            if segment.local_path is None or segment.id not in expiring:
                updated.append(segment)
                continue
            expired_before_backup = (not segment.is_uploaded
                                     and not segment.is_permanently_saved)
            yield f"{actor}:await tombstonePersisted"
            yield f"{actor}:await artifactsDeleted"
            w.plaintext_deleted.add(segment.id)
            updated.append(w.apply_tombstone(segment, cutoff,
                                             expired_before_backup))
            completed.append(segment.id)
        yield f"{actor}:await saveSegments"
        w.save_segments(updated, actor)
        for sid in completed:
            w.tombstoned.add(sid)
            w.witness("retention_tombstoned")
        w.published = updated

    # -- SegmentIndex.dropCloudExpiredRecords -----------------------------
    def drop_cloud_expired(self, ids: Set[str]):
        w = self.world
        if self.guarded:
            yield from self._acquire("_dropCloudExpired")
        try:
            yield "dropCloudExpiredRecords:await loadSegments"
            segments = w.load_segments()
            retained = [s for s in segments if s.id not in ids]
            removed = {s.id for s in segments if s.id in ids}
            yield "dropCloudExpiredRecords:await saveSegments"
            w.dropped |= removed
            w.appended -= removed
            w.save_segments(retained, "dropCloudExpiredRecords")
            w.published = retained
            if removed:
                w.witness("records_dropped")
        finally:
            if self.guarded:
                self._release()


# --------------------------------------------------------------- scheduler

class Deadlock(Exception):
    pass


def interleave(world: World, flows: List[Tuple[str, object]], rnd,
               max_steps: int = 4000) -> None:
    """Run generators round-robin at random, checking after every step."""
    live = list(flows)
    steps = 0
    while live:
        steps += 1
        if steps > max_steps:
            raise Deadlock(f"no flow finished within {max_steps} steps; "
                           f"live={[n for n, _ in live]}")
        i = rnd.randrange(len(live))
        name, gen = live[i]
        try:
            label = next(gen)
        except StopIteration:
            live.pop(i)
            world.trace.append(f"{name}:done")
            world.check(f"{name}:done")
            continue
        world.trace.append(f"{name}/{label}")
        world.check(f"{name}/{label}")
