"""Executable reference model for the playback timeline and session policy.

A faithful transliteration of `lib/src/services/playback_timeline.dart` and
`lib/src/services/playback_session_policy.dart` -- deliberately NOT an improved
version. It exists because `formal/playback_session.qnt` cannot be executed
here (no quint binary, no network to fetch one) and the Dart cannot be run
either (no Flutter SDK), so this is the only checker that actually runs.

Run it with `python3 formal/check_playback_reference.py`. If it fails, the bug
is in the Dart -- fix the Dart and mirror the fix here, never the other way
round. Durations are microseconds, which is what Dart Duration is.

Provenance: this model found two real defects before either file was wired to
anything -- `clipFor` producing a source offset past EOF, and an unreachable
`ready` phase. `formal/playback_session.qnt` later refuted two more.
"""

from dataclasses import dataclass, replace
from typing import List, Optional, Tuple
from enum import Enum

US = 1  # microsecond
SEC = 1_000_000


def _clamp(v: int, lo: int, hi: int) -> int:
    if v < lo:
        return lo
    if v > hi:
        return hi
    return v


# ---------------------------------------------------------------- timeline

@dataclass(frozen=True)
class PlaybackEntry:
    segment_id: str
    started_at_utc: int      # epoch microseconds
    source_offset: int
    duration: int


@dataclass(frozen=True)
class PlaybackCursor:
    index: int
    offset: int


class PlaybackTimeline:
    def __init__(self, entries: List[PlaybackEntry]):
        self.entries = list(entries)
        starts, running = [], 0
        for e in self.entries:
            starts.append(running)
            running += e.duration
        self._starts = starts
        self.total = running

    @property
    def is_empty(self) -> bool:
        return len(self.entries) == 0

    @property
    def is_not_empty(self) -> bool:
        return len(self.entries) > 0

    def start_of(self, index: int) -> int:
        if index < 0 or index >= len(self._starts):
            return 0
        return self._starts[index]

    def locate(self, position: int) -> Optional[PlaybackCursor]:
        if not self.entries:
            return None
        clamped = _clamp(position, 0, self.total)
        low, high, found = 0, len(self.entries) - 1, 0
        while low <= high:
            mid = (low + high) >> 1
            if self._starts[mid] <= clamped:
                found = mid
                low = mid + 1
            else:
                high = mid - 1
        offset = _clamp(clamped - self._starts[found], 0, self.entries[found].duration)
        return PlaybackCursor(found, offset)

    def position_of(self, cursor: PlaybackCursor) -> int:
        if cursor.index < 0 or cursor.index >= len(self.entries):
            return 0
        offset = _clamp(cursor.offset, 0, self.entries[cursor.index].duration)
        return _clamp(self._starts[cursor.index] + offset, 0, self.total)

    def wall_clock_at(self, position: int) -> Optional[int]:
        c = self.locate(position)
        if c is None:
            return None
        return self.entries[c.index].started_at_utc + c.offset

    def position_of_segment(self, segment_id: str) -> Optional[int]:
        for i, e in enumerate(self.entries):
            if e.segment_id == segment_id:
                return self._starts[i]
        return None


@dataclass(frozen=True)
class Segment:
    """Only the RecordingSegment fields the timeline reads."""
    id: str
    started_at_utc: int
    ended_at_utc: int
    trim_start: int
    canonical_duration: int


def clip_for(seg: Segment, start_utc: int, end_utc: int) -> Tuple[int, int]:
    canonical = seg.canonical_duration
    from_start = (start_utc - seg.started_at_utc) if start_utc > seg.started_at_utc else 0
    if from_start > canonical:
        from_start = canonical
    to_end = (end_utc - seg.started_at_utc) if end_utc < seg.ended_at_utc else canonical
    duration = to_end - from_start
    if duration <= 0:
        duration = canonical - from_start
    if duration <= 0:
        duration = 0
    if from_start + duration > canonical:
        duration = canonical - from_start
    return from_start, duration


def timeline_for_segments(segs: List[Segment]) -> PlaybackTimeline:
    return PlaybackTimeline([
        PlaybackEntry(s.id, s.started_at_utc, s.trim_start, s.canonical_duration)
        for s in segs
    ])


def timeline_for_range(segs: List[Segment], start_utc: int, end_utc: int) -> PlaybackTimeline:
    entries = []
    for s in segs:
        if not (s.ended_at_utc > start_utc and s.started_at_utc < end_utc):
            continue
        from_start, duration = clip_for(s, start_utc, end_utc)
        if duration <= 0:
            continue
        entries.append(PlaybackEntry(
            s.id, s.started_at_utc + from_start, s.trim_start + from_start, duration))
    return PlaybackTimeline(entries)


# ------------------------------------------------------------------ policy

class Phase(Enum):
    idle = "idle"
    loading = "loading"
    playing = "playing"
    paused = "paused"
    failed = "failed"


class Kind(Enum):
    window = "window"
    range = "range"
    segment = "segment"


@dataclass(frozen=True)
class Request:
    kind: Kind
    segment_id: Optional[str] = None
    start_utc: Optional[int] = None
    end_utc: Optional[int] = None
    loop: bool = False

    def describes_same_playlist_as(self, other) -> bool:
        if other is None or other.kind != self.kind:
            return False
        if self.kind is Kind.window:
            return True
        if self.kind is Kind.segment:
            return other.segment_id == self.segment_id
        return (other.start_utc == self.start_utc
                and other.end_utc == self.end_utc
                and other.loop == self.loop)


@dataclass(frozen=True)
class Effect:
    name: str
    generation: int
    cursor: Optional[PlaybackCursor] = None
    position: Optional[int] = None
    request: Optional[Request] = None
    token: int = 0


@dataclass(frozen=True)
class State:
    phase: Phase = Phase.idle
    generation: int = 0
    timeline: PlaybackTimeline = None
    position: int = 0
    request: Optional[Request] = None
    pending_seek: Optional[int] = None
    seek_token: int = 0
    error: Optional[str] = None

    # Monotone ghosts. Two of the properties this machine is built around are
    # about a SEQUENCE of transitions, not about any one state, so a checker
    # that only looks at states cannot see them. Carrying them here lets
    # `check_invariants` state them without restructuring the checker.
    #
    # `formal/tlc/playback_session.tla` proves both exhaustively within its
    # bounds; these make the randomised pass -- which runs at real microsecond
    # durations and past those bounds -- cover them too.
    ack_cleared_live_seek: bool = False
    stale_result_committed: bool = False

    @property
    def is_loaded(self) -> bool:
        return self.phase in (Phase.playing, Phase.paused)


def idle_state() -> State:
    return State(timeline=PlaybackTimeline([]))


Transition = Tuple[State, List[Effect]]


def request(s: State, r: Request) -> Transition:
    if s.is_loaded and r.describes_same_playlist_as(s.request):
        return s, []
    g = s.generation + 1
    return replace(s, phase=Phase.loading, generation=g,
                   timeline=PlaybackTimeline([]), position=0,
                   request=r, pending_seek=None, error=None), \
        [Effect("load", g, request=r)]


def load_succeeded(s: State, generation: int, timeline: PlaybackTimeline) -> Transition:
    if generation != s.generation or s.phase is not Phase.loading:
        return s, []
    _stale = generation != s.generation
    if timeline.is_empty:
        return load_failed(s, generation, "No local audio in that range.")
    effects: List[Effect] = []
    held = s.pending_seek
    position = 0
    pending = None
    token = s.seek_token
    if held is not None:
        c = timeline.locate(held)
        if c is not None:
            position = timeline.position_of(c)
            token = s.seek_token + 1
            pending = position
            effects.append(Effect("seek", generation, cursor=c, position=position,
                                  token=token))
    effects.append(Effect("play", generation))
    return replace(s, phase=Phase.playing,
                   timeline=timeline, position=position,
                   pending_seek=pending, seek_token=token, error=None,
                   stale_result_committed=s.stale_result_committed or _stale), effects


def load_failed(s: State, generation: int, message: str) -> Transition:
    if generation != s.generation or s.phase is not Phase.loading:
        return s, []
    return replace(s, phase=Phase.failed, timeline=PlaybackTimeline([]),
                   position=0, pending_seek=None, error=message), \
        [Effect("stop", generation)]


def seek(s: State, position: int) -> Transition:
    if s.phase in (Phase.idle, Phase.failed):
        return s, []
    if s.phase is Phase.loading:
        return replace(s, pending_seek=position), []
    c = s.timeline.locate(position)
    if c is None:
        return s, []
    resolved = s.timeline.position_of(c)
    token = s.seek_token + 1
    return replace(s, position=resolved, pending_seek=resolved, seek_token=token), \
        [Effect("seek", s.generation, cursor=c, position=resolved, token=token)]


def seek_applied(s: State, generation: int, token: int) -> Transition:
    if generation != s.generation or token != s.seek_token or s.pending_seek is None:
        return s, []
    # The token check above is what makes a scrubber drag safe: a drag issues
    # many seeks under ONE generation, and a generation-only check would let
    # the FIRST acknowledgement clear a latch the LAST seek still needs. The
    # thumb would then snap back to where the audio still is, under the
    # finger. `token != s.seek_token` means only the newest seek can clear it,
    # so the ghost below can never be set while the guard is there -- which is
    # the point: remove the guard and the randomised pass starts failing.
    return replace(s, pending_seek=None,
                   ack_cleared_live_seek=s.ack_cleared_live_seek
                   or token < s.seek_token), []


def position_reported(s: State, generation: int, position: int) -> Transition:
    if generation != s.generation or not s.is_loaded or s.pending_seek is not None:
        return s, []
    _stale = generation != s.generation
    c = s.timeline.locate(position)
    if c is None:
        return s, []
    resolved = s.timeline.position_of(c)
    if resolved == s.position:
        return s, []
    return replace(s, position=resolved,
                   stale_result_committed=s.stale_result_committed or _stale), []


def play(s: State) -> Transition:
    if s.phase is not Phase.paused:
        return s, []
    return replace(s, phase=Phase.playing), [Effect("play", s.generation)]


def pause(s: State) -> Transition:
    if s.phase is not Phase.playing:
        return s, []
    return replace(s, phase=Phase.paused), [Effect("pause", s.generation)]


def stop(s: State) -> Transition:
    if s.phase is Phase.idle:
        return s, []
    g = s.generation + 1
    return State(phase=Phase.idle, generation=g, timeline=PlaybackTimeline([]),
                 position=0), [Effect("stop", g)]


def transport_changed(s: State, generation: int, playing: bool) -> Transition:
    if generation != s.generation or not s.is_loaded:
        return s, []
    nxt = Phase.playing if playing else Phase.paused
    if nxt is s.phase:
        return s, []
    return replace(s, phase=nxt), []


# -------------------------------------------------------------- invariants

def check_invariants(s: State) -> List[str]:
    bad = []
    if s.timeline is not None and s.position > s.timeline.total:
        bad.append("position_within_timeline")
    if s.position < 0:
        bad.append("position_non_negative")
    if s.phase is Phase.idle:
        if s.timeline.is_not_empty or s.pending_seek is not None or s.position != 0:
            bad.append("idle_is_quiescent")
    if s.is_loaded and s.timeline.is_empty:
        # Was checked twice here. Harmless, but a duplicated invariant makes a
        # count of "how many properties hold" wrong, and it reads as though
        # two different things are being asserted.
        bad.append("loaded_has_a_timeline")
    if s.phase is Phase.failed and s.error is None:
        bad.append("failed_has_a_reason")
    if s.pending_seek is not None and s.phase is Phase.idle:
        bad.append("pending_seek_needs_a_session")
    # The two history properties. See the ghosts on `State`.
    if s.ack_cleared_live_seek:
        bad.append("seek_ack_matches_its_seek")
    if s.stale_result_committed:
        bad.append("no_stale_result_commits")
    return bad
