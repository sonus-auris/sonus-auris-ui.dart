// Bounded model of one playback session: request -> asynchronous playlist load
// -> play / pause / seek / stop, with the user free to tap another row, drag
// the scrubber or stop while a load is still in flight.
//
// This is NOT a transliteration of defective shipped code. Unlike
// capture_resume.qnt, the Dart was authored against these invariants rather
// than the other way round, so `invariants` carries the interesting properties
// and `defect_invariants` carries only what the model actually refuted. Two
// entries turned out to be refutable; both are real and both are named below.
//
// The organising discipline is the one that fixed the leaked presence socket
// in rust_device_presence_client.dart: a gate read before an `await` and acted
// on after it. Here every asynchronous result carries the `generation` it was
// issued under (playback_session_policy.dart:100-106), and a result from a
// superseded generation is dropped rather than applied. `stop` bumps the
// generation for exactly that reason (:410-412), which is the same shape as
// the epoch guard modelled in realtime_connection.qnt.
//
// VERIFICATION STATUS: this model has still never been typechecked, run,
// tested or verified. It was written without a working `quint` installation,
// from the syntax exercised by segment_lifecycle.qnt, realtime_connection.qnt
// and capture_resume.qnt alone. Every claim below is INTENDED behaviour until
// the commands in formal/ASYNC_MODELS.md have been run green. The refutation
// depths quoted beside each negation test were derived by an independent hand
// enumeration of the transition relation, not by Apalache, and must be
// confirmed by a real `quint verify` run before being quoted anywhere else.
//
// A SECOND MODEL OF THIS MACHINE HAS BEEN EXECUTED. formal/tlc/playback_session.tla
// is a hand-written TLA+ transcription, written from the Dart rather than from
// this file, and checked exhaustively by the pinned tla2tools jar (which needs
// only java, so it runs where quint cannot):
//
//     formal/scripts/check-playback-session-tlc.sh
//     formal/playback_session.fm.toml    <- the executed numbers
//
// Running it found that BOTH defects recorded below are FIXED in the shipped
// Dart, and that every line reference in this file is 20-40 lines short of its
// target. The two `defect_invariants` at the bottom are therefore stale: they
// describe code that no longer exists. They are annotated in place rather than
// deleted, because the shape of a defect that was fixed is worth keeping, and
// the TLA+ module carries both as SAFETY invariants with a switch that
// mechanically reintroduces the defect on demand (formal/VACUITY.md).
//
// DO NOT quote this file's claims as results. Nothing here has been run.
//
// Sources:
//   lib/src/services/playback_session_policy.dart
//   lib/src/services/playback_timeline.dart
module playback_session {
  // A stitched playlist, projected to at most two entries. `count == 0` is
  // `PlaybackTimeline.empty()`; `d0`/`d1` are the entry durations, so
  // `start(0) = 0`, `start(1) = d0` and `total = d0 + d1`
  // (playback_timeline.dart:249-265).
  type Timeline = {
    count: int,
    d0: int,
    d1: int,
  }

  // `PlaybackCursor` (playback_timeline.dart:42-64). `index == NO_CURSOR_INDEX`
  // encodes the `PlaybackCursor?` null that `locate` returns for an empty
  // timeline, and only for an empty timeline.
  type Cursor = {
    index: int,
    offset: int,
  }

  type State = {
    phase: int,
    generation: int,
    timeline: Timeline,
    position: int,
    request: int,
    has_pending_seek: bool,
    pending_seek: int,
    error: int,
    loads_in_flight: Set[int],
    seek_acks: int,
    stale_seek_acks: int,
    stopped_through: int,
    stale_commit: bool,
    late_install_after_stop: bool,
    ack_cleared_live_seek: bool,
    loaded_empty_timeline: bool,
    empty_timeline_refused_seek: bool,
    stale_result_dropped: bool,
    held_seek_applied: bool,
    held_seek_dropped: bool,
    position_report_suppressed: bool,
    same_request_ignored: bool,
  }

  // `PlaybackPhase` (playback_session_policy.dart:22-38), flat-encoded.
  pure val PHASE_IDLE = 0
  pure val PHASE_LOADING = 1
  pure val PHASE_PLAYING = 2
  pure val PHASE_PAUSED = 3
  pure val PHASE_FAILED = 4
  pure val PHASES: Set[int] = Set(0, 1, 2, 3, 4)

  // `PlaybackRequest.describesSamePlaylistAs` (:84-97) is projected to equality
  // of a playlist id. Two ids are enough: one to re-request (the no-op) and one
  // to supersede with.
  pure val REQUEST_NONE = 0
  pure val PLAYLISTS: Set[int] = Set(1, 2)

  // `String? error` projected to a code. `ERROR_NONE` is null.
  pure val ERROR_NONE = 0
  pure val ERROR_LOAD = 1

  // Three generations express issue -> supersede -> stop, which is the longest
  // ordering the stale-drop class needs: a generation and two successors.
  pure val MAX_GENERATION = 3
  pure val GENERATIONS: Set[int] = Set(1, 2, 3)

  // Two entries express a scrub landing in the second entry, a leading
  // zero-length entry being skipped, and the roundtrip. A third adds no new
  // shape to the mapping and multiplies the timeline alphabet.
  pure val MAX_ENTRIES = 2
  pure val MAX_ENTRY_DURATION = 2
  pure val MAX_TOTAL = 4
  pure val NO_CURSOR_INDEX = -1

  // Two outstanding seek acknowledgements: one is the healthy case, two is the
  // smallest number that can express an ack for a superseded seek arriving
  // while a newer seek is still in flight.
  pure val MAX_ACKS = 2

  // Probe positions for the timeline mapping properties. 5 is past the largest
  // representable `total` (4), so the clamp at playback_timeline.dart:105 is
  // exercised rather than assumed.
  pure val MAX_PROBE = 5
  pure val PROBE_POSITIONS: Set[int] = Set(0, 1, 2, 3, 4, 5)

  pure val EMPTY_TIMELINE: Timeline = { count: 0, d0: 0, d1: 0 }
  pure val NO_CURSOR: Cursor = { index: NO_CURSOR_INDEX, offset: 0 }

  // The timeline alphabet an engine may hand back. The empty one is included
  // deliberately: `PlaybackTimeline.forRange` returns it whenever every
  // candidate segment clips to zero duration (playback_timeline.dart:202), and
  // `forSegments([])` returns it too, so a *successful* empty load is a
  // representable result and not a modelling invention.
  // One entry of length 2.
  pure val TL_SINGLE: Timeline = { count: 1, d0: 2, d1: 0 }
  // Two entries, total 3: a scrub can land in either.
  pure val TL_PAIR: Timeline = { count: 2, d0: 1, d1: 2 }
  // A leading ZERO-LENGTH entry, total 2: `locate` must skip it, which is the
  // tie-resolves-to-the-later-index rule at playback_timeline.dart:108-109.
  pure val TL_LEADING_ZERO: Timeline = { count: 2, d0: 0, d1: 2 }

  pure val TIMELINES: Set[Timeline] = Set(
    EMPTY_TIMELINE,
    TL_SINGLE,
    TL_PAIR,
    TL_LEADING_ZERO,
  )

  // ---------------------------------------------------------------------------
  // Model switches
  //
  // Each is set to the value the shipped Dart has. They exist so the negation
  // tests VACUITY.md requires are mechanical rather than prose: flipping one
  // enables the matching mutant action below, and the invariant it protects
  // must then be refuted at the depth recorded beside it. This is the
  // `PASSWORD_GRANT_ENABLED` pattern from desktop.app.rs/passwordless_mfa.qnt.
  // ---------------------------------------------------------------------------

  // The `generation != state.generation` early return, present on all five
  // asynchronous entry points: :263, :308, :359, :378, :436.
  pure val GENERATION_GUARD_ENABLED = true

  // `stop` allocating a fresh generation (:417), and the `state.phase !=
  // PlaybackPhase.loading` half of the load guards (:264, :309). Both must be
  // removed together to admit a late install, which is the finding recorded
  // under `stop_prevents_late_install`.
  pure val STOP_BUMPS_GENERATION = true
  pure val LOAD_PHASE_GUARD_ENABLED = true

  var s: State

  // ---------------------------------------------------------------------------
  // The pure timeline mapping (playback_timeline.dart)
  // ---------------------------------------------------------------------------

  pure def clamp_at(value: int, low: int, high: int): int =
    if (value < low) low else (if (value > high) high else value)

  pure def tl_is_empty(tl: Timeline): bool = tl.count == 0

  pure def tl_total(tl: Timeline): int =
    if (tl.count == 0) 0 else (if (tl.count == 1) tl.d0 else tl.d0 + tl.d1)

  // `_starts` (playback_timeline.dart:249-257) for a two-entry timeline.
  pure def tl_start_of(tl: Timeline, index: int): int =
    if (index <= 0) 0 else tl.d0

  pure def tl_duration_of(tl: Timeline, index: int): int =
    if (index <= 0) tl.d0 else tl.d1

  // The binary search at playback_timeline.dart:110-121: the greatest index
  // whose start is <= the clamped position. Ties resolve to the LATER index,
  // which is what "zero-length entries are skipped" means (:101-102).
  pure def tl_found_index(tl: Timeline, position: int): int =
    if (tl.count < 2)
      0
    else
      (if (tl.d0 <= clamp_at(position, 0, tl_total(tl))) 1 else 0)

  // `PlaybackTimeline.locate` (:103-129). Null for an empty timeline and for
  // nothing else -- the position is clamped into range rather than rejected,
  // which is the decision the comment at :96-99 defends.
  pure def tl_locate(tl: Timeline, position: int): Cursor =
    if (tl_is_empty(tl))
      NO_CURSOR
    else
      {
        index: tl_found_index(tl, position),
        offset: clamp_at(
          clamp_at(position, 0, tl_total(tl))
            - tl_start_of(tl, tl_found_index(tl, position)),
          0,
          tl_duration_of(tl, tl_found_index(tl, position)),
        ),
      }

  // `PlaybackTimeline.positionOf` (:133-143).
  pure def tl_position_of(tl: Timeline, cursor: Cursor): int =
    if (cursor.index < 0 or cursor.index >= tl.count)
      0
    else
      clamp_at(
        tl_start_of(tl, cursor.index)
          + clamp_at(cursor.offset, 0, tl_duration_of(tl, cursor.index)),
        0,
        tl_total(tl),
      )

  // What `seek` and `positionReported` both compute: locate, then position.
  pure def tl_resolve(tl: Timeline, position: int): int =
    tl_position_of(tl, tl_locate(tl, position))

  // `PlaybackSessionState.isLoaded` (:177-178).
  pure def session_is_loaded(snapshot: State): bool =
    snapshot.phase == PHASE_PLAYING or snapshot.phase == PHASE_PAUSED

  // Acknowledgements that were outstanding under a generation that has since
  // been superseded. They still arrive; they are dropped on arrival.
  pure def retire_acks(snapshot: State): int =
    clamp_at(snapshot.stale_seek_acks + snapshot.seek_acks, 0, MAX_ACKS)

  // ---------------------------------------------------------------------------
  // Init
  // ---------------------------------------------------------------------------

  // `PlaybackSessionState.idle()` (playback_session_policy.dart:147-154).
  action init: bool = {
    s' = {
      phase: PHASE_IDLE,
      generation: 0,
      timeline: EMPTY_TIMELINE,
      position: 0,
      request: REQUEST_NONE,
      has_pending_seek: false,
      pending_seek: 0,
      error: ERROR_NONE,
      loads_in_flight: Set(),
      seek_acks: 0,
      stale_seek_acks: 0,
      stopped_through: 0,
      stale_commit: false,
      late_install_after_stop: false,
      ack_cleared_live_seek: false,
      loaded_empty_timeline: false,
      empty_timeline_refused_seek: false,
      stale_result_dropped: false,
      held_seek_applied: false,
      held_seek_dropped: false,
      position_report_suppressed: false,
      same_request_ignored: false,
    }
  }

  // ---------------------------------------------------------------------------
  // Transitions. One action per production construct, named after it.
  //
  // A transition the policy refuses by returning the state unchanged is
  // modelled as a DISABLED action -- `idle` supplies the stutter step, so a
  // guarded no-op and a disabled action are the same thing here. The refusals
  // that carry a ghost (the stale drops, the same-playlist re-request, the
  // suppressed position report, the seek refused by an empty timeline) are
  // modelled as ENABLED actions instead, because a witness has to be able to
  // fire on them.
  // ---------------------------------------------------------------------------

  // `PlaybackSessionPolicy.request` (:235-255), the branch that rebuilds.
  // The generation is allocated BEFORE the load is issued, which is what makes
  // the load single-flight: the in-flight one is superseded, not raced.
  action request_new_playlist(playlist: int): bool = all {
    s.generation < MAX_GENERATION,
    or {
      not(session_is_loaded(s)),
      s.request != playlist,
    },
    s' = {
      ...s,
      phase: PHASE_LOADING,
      generation: s.generation + 1,
      timeline: EMPTY_TIMELINE,
      position: 0,
      request: playlist,
      has_pending_seek: false,
      pending_seek: 0,
      error: ERROR_NONE,
      loads_in_flight: s.loads_in_flight.union(Set(s.generation + 1)),
      seek_acks: 0,
      stale_seek_acks: retire_acks(s),
      held_seek_dropped: s.held_seek_dropped or s.has_pending_seek,
    },
  }

  // The early return at :239-241. Tapping the row that is already playing does
  // not restart it. Note this is gated on `isLoaded`, so re-requesting the
  // playlist that is still LOADING does supersede it.
  action request_same_playlist_ignored(playlist: int): bool = all {
    session_is_loaded(s),
    s.request == playlist,
    s' = { ...s, same_request_ignored: true },
  }

  // `loadSucceeded` (:258-301) with nothing held: position zero, phase playing.
  action load_succeeded_without_seek(generation: int, incoming: Timeline): bool = all {
    generation == s.generation,
    s.phase == PHASE_LOADING,
    s.loads_in_flight.contains(generation),
    not(tl_is_empty(incoming)),
    not(s.has_pending_seek),
    s' = {
      ...s,
      phase: PHASE_PLAYING,
      timeline: incoming,
      position: 0,
      error: ERROR_NONE,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
    },
  }

  // `loadSucceeded` (:271-284) with a seek held across the load. The user
  // dragged the scrubber while it was loading and lands where they let go: the
  // held target is located in the new timeline and a SeekEffect is issued, so
  // `pendingSeek` survives as an OUTSTANDING ACK rather than a held target.
  //
  // Note the asymmetry with `seek`: `pendingSeek` keeps the RAW held value
  // (:273, :296) while `position` gets the resolved one (:277), where `seek`
  // stores the resolved value in both (:348). Benign -- nothing reads
  // `pendingSeek` except for null-ness -- but recorded because an adapter
  // comparing the field verbatim would see it.
  action load_succeeded_applies_held_seek(generation: int, incoming: Timeline): bool = all {
    generation == s.generation,
    s.phase == PHASE_LOADING,
    s.loads_in_flight.contains(generation),
    not(tl_is_empty(incoming)),
    s.has_pending_seek,
    s.seek_acks < MAX_ACKS,
    s' = {
      ...s,
      phase: PHASE_PLAYING,
      timeline: incoming,
      position: tl_resolve(incoming, s.pending_seek),
      error: ERROR_NONE,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
      seek_acks: s.seek_acks + 1,
      held_seek_applied: true,
    },
  }

  // DEFECT 1. `loadSucceeded` has NO empty-timeline guard: :291-300 installs
  // `phase: PlaybackPhase.playing` for whatever timeline it was handed, and
  // the `timeline.isNotEmpty` test at :274 governs only whether the held seek
  // is applied. A successful load of an empty playlist therefore lands in
  // `playing` with `total == 0`.
  //
  // The `else` branch inside :274-281 -- `cursor == null` for a NON-empty
  // timeline -- is unreachable, and `timeline_mapping_is_total` is the reason
  // why; it is not modelled as its own action for that reason.
  action load_succeeded_empty_timeline(generation: int): bool = all {
    generation == s.generation,
    s.phase == PHASE_LOADING,
    s.loads_in_flight.contains(generation),
    s' = {
      ...s,
      phase: PHASE_PLAYING,
      timeline: EMPTY_TIMELINE,
      position: 0,
      has_pending_seek: false,
      pending_seek: 0,
      error: ERROR_NONE,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
      loaded_empty_timeline: true,
      held_seek_dropped: s.held_seek_dropped or s.has_pending_seek,
    },
  }

  // The early return at :263-266. A result from a superseded generation, or
  // one that arrives when the session is no longer loading, changes nothing.
  action load_succeeded_stale(generation: int): bool = all {
    GENERATION_GUARD_ENABLED,
    s.loads_in_flight.contains(generation),
    or {
      generation != s.generation,
      s.phase != PHASE_LOADING,
    },
    s' = {
      ...s,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
      stale_result_dropped: true,
    },
  }

  // `loadFailed` (:303-322).
  action load_failed(generation: int): bool = all {
    generation == s.generation,
    s.phase == PHASE_LOADING,
    s.loads_in_flight.contains(generation),
    s' = {
      ...s,
      phase: PHASE_FAILED,
      timeline: EMPTY_TIMELINE,
      position: 0,
      has_pending_seek: false,
      pending_seek: 0,
      error: ERROR_LOAD,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
      held_seek_dropped: s.held_seek_dropped or s.has_pending_seek,
    },
  }

  // The early return at :308-311, the failure twin of `load_succeeded_stale`.
  action load_failed_stale(generation: int): bool = all {
    GENERATION_GUARD_ENABLED,
    s.loads_in_flight.contains(generation),
    or {
      generation != s.generation,
      s.phase != PHASE_LOADING,
    },
    s' = {
      ...s,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
      stale_result_dropped: true,
    },
  }

  // `seek` while loading (:336-342). The target is HELD, deliberately without
  // an effect: there is no playlist to seek in yet. Holding it is what makes
  // this different from dropping the gesture, and it is the reason
  // `pendingSeek` can be set with no acknowledgement outstanding.
  action seek_held_while_loading(position: int): bool = all {
    s.phase == PHASE_LOADING,
    s' = { ...s, has_pending_seek: true, pending_seek: position },
  }

  // `seek` on a loaded session (:344-350). Sets `position` AND `pendingSeek`
  // to the resolved target and issues a SeekEffect, so the scrubber moves at
  // once and reported positions are ignored until the engine acknowledges.
  action seek_resolves_on_timeline(position: int): bool = all {
    session_is_loaded(s),
    not(tl_is_empty(s.timeline)),
    s.seek_acks < MAX_ACKS,
    s' = {
      ...s,
      position: tl_resolve(s.timeline, position),
      has_pending_seek: true,
      pending_seek: tl_resolve(s.timeline, position),
      seek_acks: s.seek_acks + 1,
    },
  }

  // `seek` returning unchanged when `locate` gives null (:345). Reachable only
  // in DEFECT 1's state: a loaded session whose timeline is empty. It is what
  // makes that state a trap -- the scrubber is present, `canSeek` is true
  // (:184), and every gesture is silently discarded.
  action seek_ignored_without_timeline: bool = all {
    session_is_loaded(s),
    tl_is_empty(s.timeline),
    s' = { ...s, empty_timeline_refused_seek: true },
  }

  // `seekApplied` (:355-369). Acknowledgement only: it clears `pendingSeek`,
  // which re-opens `positionReported`.
  //
  // DEFECT 2. The acknowledgement carries a GENERATION, not a seek identity,
  // and `seek` does not allocate a generation -- so when two seeks are issued
  // under one generation (a scrubber drag is a stream of them), the FIRST
  // acknowledgement to arrive clears the latch that the SECOND, still
  // outstanding, seek is relying on. `positionReported` re-opens while the
  // engine is still at the pre-seek point, which is exactly the snap-back the
  // comment at :169-173 says this mechanism prevents.
  action seek_applied: bool = all {
    s.seek_acks > 0,
    s.has_pending_seek,
    s' = {
      ...s,
      has_pending_seek: false,
      pending_seek: 0,
      seek_acks: s.seek_acks - 1,
      ack_cleared_live_seek: s.ack_cleared_live_seek or (s.seek_acks >= 2),
    },
  }

  // The `state.pendingSeek == null` half of the early return at :359. This is
  // the tail of DEFECT 2: the acknowledgement for the seek that is actually
  // live arrives second and does nothing, because an earlier one already
  // consumed the latch.
  action seek_applied_ignored: bool = all {
    s.seek_acks > 0,
    not(s.has_pending_seek),
    s' = { ...s, seek_acks: s.seek_acks - 1 },
  }

  // The `generation != state.generation` half of the early return at :359.
  action seek_applied_stale: bool = all {
    GENERATION_GUARD_ENABLED,
    s.stale_seek_acks > 0,
    s' = {
      ...s,
      stale_seek_acks: s.stale_seek_acks - 1,
      stale_result_dropped: true,
    },
  }

  // `positionReported` (:373-388). The `!state.isLoaded` half of the guard at
  // :379 is expressed as this action's `session_is_loaded` precondition, and
  // the `resolved == state.position` early return at :386 as the inequality.
  action position_reported(position: int): bool = all {
    session_is_loaded(s),
    not(s.has_pending_seek),
    not(tl_is_empty(s.timeline)),
    tl_resolve(s.timeline, position) != s.position,
    s' = { ...s, position: tl_resolve(s.timeline, position) },
  }

  // The `state.pendingSeek != null` half of the guard at :380. The engine is
  // still reporting the pre-seek position; applying it would snap the scrubber
  // backwards under the user's finger.
  action position_reported_suppressed: bool = all {
    session_is_loaded(s),
    s.has_pending_seek,
    s' = { ...s, position_report_suppressed: true },
  }

  // The `generation != state.generation` half of the guard at :378.
  action position_reported_stale(generation: int): bool = all {
    GENERATION_GUARD_ENABLED,
    generation >= 1,
    generation < s.generation,
    s' = { ...s, stale_result_dropped: true },
  }

  // `play` (:390-398) and `pause` (:400-408).
  action play: bool = all {
    s.phase == PHASE_PAUSED,
    s' = { ...s, phase: PHASE_PLAYING },
  }

  action pause: bool = all {
    s.phase == PHASE_PLAYING,
    s' = { ...s, phase: PHASE_PAUSED },
  }

  // `transportChanged` (:431-442): the engine started or stopped advancing on
  // its own. In STATE these coincide with `play`/`pause`; they differ only in
  // effects -- `play`/`pause` command the engine, `transportChanged` reports
  // it and issues nothing. Both are modelled so an adapter has a name for the
  // distinction.
  action transport_changed_to_playing: bool = all {
    s.phase == PHASE_PAUSED,
    s' = { ...s, phase: PHASE_PLAYING },
  }

  action transport_changed_to_paused: bool = all {
    s.phase == PHASE_PLAYING,
    s' = { ...s, phase: PHASE_PAUSED },
  }

  // `stop` (:413-427). Allocates a fresh generation so a load still in flight
  // cannot install itself afterwards, and rebuilds the state from scratch
  // rather than copying it -- so `request` and `error` are cleared too.
  action stop: bool = all {
    s.phase != PHASE_IDLE,
    s.generation < MAX_GENERATION,
    s' = {
      ...s,
      phase: PHASE_IDLE,
      generation: s.generation + 1,
      timeline: EMPTY_TIMELINE,
      position: 0,
      request: REQUEST_NONE,
      has_pending_seek: false,
      pending_seek: 0,
      error: ERROR_NONE,
      seek_acks: 0,
      stale_seek_acks: retire_acks(s),
      stopped_through: s.generation,
      held_seek_dropped: s.held_seek_dropped or s.has_pending_seek,
    },
  }

  action idle: bool = s' = s

  // ---------------------------------------------------------------------------
  // Mutant actions. DISABLED under the shipped switch values above.
  //
  // These are the negation tests, mechanised. Each is the state a guard is
  // load-bearing against; with the switch at its shipped value the action can
  // never fire, and the invariant it would refute is honestly structural.
  // ---------------------------------------------------------------------------

  // NEGATION TEST for `no_stale_result_commits`: set GENERATION_GUARD_ENABLED
  // to false (i.e. delete the `generation != state.generation` early return at
  // playback_session_policy.dart:263). Refuted at depth 3:
  //   request_new_playlist(1); request_new_playlist(2);
  //   load_succeeded_stale_commits(1, {count: 1, d0: 2, d1: 0}, 1)
  action load_succeeded_stale_commits(generation: int, incoming: Timeline, playlist: int): bool = all {
    not(GENERATION_GUARD_ENABLED),
    s.loads_in_flight.contains(generation),
    generation != s.generation,
    s' = {
      ...s,
      phase: PHASE_PLAYING,
      timeline: incoming,
      position: 0,
      request: playlist,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
      stale_commit: true,
    },
  }

  // NEGATION TEST for the first conjunct of `stop_prevents_late_install`: set
  // STOP_BUMPS_GENERATION and
  // LOAD_PHASE_GUARD_ENABLED to false (delete the fresh generation at :417 AND
  // the `state.phase != PlaybackPhase.loading` test at :264). BOTH are needed
  // -- either one alone still refuses the install, which is why this is
  // defence in depth rather than a single guard. Refuted at depth 3:
  //   request_new_playlist(1); stop; load_succeeded_after_stop_commits(1, ..., 1)
  action load_succeeded_after_stop_commits(generation: int, incoming: Timeline, playlist: int): bool = all {
    not(STOP_BUMPS_GENERATION),
    not(LOAD_PHASE_GUARD_ENABLED),
    s.phase == PHASE_IDLE,
    s.loads_in_flight.contains(generation),
    generation <= s.stopped_through,
    s' = {
      ...s,
      phase: PHASE_PLAYING,
      timeline: incoming,
      position: 0,
      request: playlist,
      loads_in_flight: s.loads_in_flight.filter(g => g != generation),
      late_install_after_stop: true,
    },
  }

  action step: bool = {
    nondet generation = GENERATIONS.oneOf()
    nondet incoming = TIMELINES.oneOf()
    nondet position = PROBE_POSITIONS.oneOf()
    nondet playlist = PLAYLISTS.oneOf()
    any {
      request_new_playlist(playlist),
      request_same_playlist_ignored(playlist),
      load_succeeded_without_seek(generation, incoming),
      load_succeeded_applies_held_seek(generation, incoming),
      load_succeeded_empty_timeline(generation),
      load_succeeded_stale(generation),
      load_failed(generation),
      load_failed_stale(generation),
      seek_held_while_loading(position),
      seek_resolves_on_timeline(position),
      seek_ignored_without_timeline,
      seek_applied,
      seek_applied_ignored,
      seek_applied_stale,
      position_reported(position),
      position_reported_suppressed,
      position_reported_stale(generation),
      play,
      pause,
      transport_changed_to_playing,
      transport_changed_to_paused,
      stop,
      load_succeeded_stale_commits(generation, incoming, playlist),
      load_succeeded_after_stop_commits(generation, incoming, playlist),
      idle,
    }
  }

  // ---------------------------------------------------------------------------
  // Derived views
  // ---------------------------------------------------------------------------

  // Loads that can still install themselves: those issued under the generation
  // that is current. Everything else in `loads_in_flight` is already dead and
  // will be dropped on arrival.
  val live_loads = s.loads_in_flight.filter(g => g == s.generation).size()

  // Loads issued before the last `stop` and not yet resolved. The window in
  // which a late completion would install a timeline into a torn-down session.
  val loads_outliving_a_stop =
    s.loads_in_flight.filter(g => g <= s.stopped_through).size()

  // ---------------------------------------------------------------------------
  // Invariants expected to HOLD
  // ---------------------------------------------------------------------------

  val domain_bounds = and {
    PHASES.contains(s.phase),
    s.generation >= 0,
    s.generation <= MAX_GENERATION,
    s.position >= 0,
    s.position <= MAX_TOTAL,
    s.pending_seek >= 0,
    s.pending_seek <= MAX_PROBE,
    s.request == REQUEST_NONE or PLAYLISTS.contains(s.request),
    s.error == ERROR_NONE or s.error == ERROR_LOAD,
    s.timeline.count >= 0,
    s.timeline.count <= MAX_ENTRIES,
    s.timeline.d0 >= 0,
    s.timeline.d0 <= MAX_ENTRY_DURATION,
    s.timeline.d1 >= 0,
    s.timeline.d1 <= MAX_ENTRY_DURATION,
    s.loads_in_flight.forall(g => GENERATIONS.contains(g)),
    s.loads_in_flight.forall(g => g <= s.generation),
    s.seek_acks >= 0,
    s.seek_acks <= MAX_ACKS,
    s.stale_seek_acks >= 0,
    s.stale_seek_acks <= MAX_ACKS,
    s.stopped_through >= 0,
    s.stopped_through <= MAX_GENERATION,
    s.stopped_through == 0 or s.stopped_through < s.generation,
    not(s.has_pending_seek).implies(s.pending_seek == 0),
    // A loading session always knows what it asked for, and only a torn-down
    // session has no request at all.
    (s.phase == PHASE_LOADING).implies(s.request != REQUEST_NONE),
    (s.request == REQUEST_NONE).implies(s.phase == PHASE_IDLE),
  }

  // The reported position is never outside `[0, total]`.
  //
  // STRUCTURAL, guard-enforced: every write to `position` goes through
  // `tl_position_of`, whose outer clamp is playback_timeline.dart:142, and the
  // only action that changes the timeline (a load) sets `position` in the same
  // step. NEGATION TEST: delete the outer clamp from `tl_position_of` and let
  // `load_succeeded_applies_held_seek` install `s.pending_seek` verbatim;
  // refuted at depth 3 by holding a seek at 5 across a load whose total is 2.
  //
  // What it catches in production: a timeline that shortens under a position
  // that was resolved against the old one -- the scrubber reporting a point
  // past the end of what is loaded, and `just_audio` being asked to seek there.
  val position_within_timeline = and {
    s.position >= 0,
    s.position <= tl_total(s.timeline),
  }

  // Idle implies an empty timeline, no pending seek, and zero position.
  //
  // STRUCTURAL: `stop` (:419-424) rebuilds the state from the primary
  // constructor rather than copying it, so every optional field returns to
  // null. NEGATION TEST: rewrite `stop` as a `copyWith` that sets only `phase`
  // and `generation`; refuted at depth 2 -- `request_new_playlist(1); stop`
  // already leaves the request behind.
  //
  // What it catches in production: a torn-down session still rendering a
  // scrubber over a playlist the engine no longer holds.
  val idle_is_quiescent = (s.phase == PHASE_IDLE).implies(and {
    tl_is_empty(s.timeline),
    not(s.has_pending_seek),
    s.position == 0,
    s.error == ERROR_NONE,
    s.request == REQUEST_NONE,
    s.seek_acks == 0,
  })

  // Failed implies an error, and an error implies failed.
  //
  // STRUCTURAL: `loadFailed` (:317) is the only writer of a non-null error,
  // and `request` (:251) and `loadSucceeded` (:297) both clear it explicitly.
  // NEGATION TEST: drop `error: null` from `request`; the second conjunct is
  // refuted at depth 3 (fail a load, then request again).
  //
  // What it catches in production: a stale failure banner surviving into a
  // session that has since loaded, or a `failed` phase with nothing to show.
  val failed_has_a_reason = and {
    (s.phase == PHASE_FAILED).implies(s.error != ERROR_NONE),
    (s.error != ERROR_NONE).implies(s.phase == PHASE_FAILED),
  }

  // No transition carrying a superseded generation changes state.
  //
  // STRUCTURAL, guard-enforced by the five `generation != state.generation`
  // early returns (:263, :308, :359, :378, :436). NEGATION TEST: set
  // GENERATION_GUARD_ENABLED = false, which enables
  // `load_succeeded_stale_commits`; refuted at depth 3.
  // Witness `stale_load_dropped_reached` proves the search actually visited
  // states in which a stale result arrived, so this is not vacuous in the
  // second, quieter sense VACUITY.md names.
  //
  // What it catches in production: the leaked-socket hazard of
  // rust_device_presence_client.dart:111-132 in its playback form -- a load
  // that passed the gate before the user tapped another row installing its
  // playlist over the one they actually asked for.
  val no_stale_result_commits = and {
    not(s.stale_commit),
    s.loads_in_flight.forall(g => g >= 1 and g <= s.generation),
  }

  // At most one load is outstanding; a new request supersedes rather than races.
  //
  // The middle conjunct is the real content: being in `loading` and having
  // exactly one installable load are the same thing. It is maintained by
  // `request` allocating the generation BEFORE issuing the load (:242-253) and
  // by `stop` allocating one on the way out (:417). NEGATION TEST: drop the
  // fresh generation from `stop` (:417) -- the load issued before it stays
  // live while the phase is idle. Refuted at depth 2:
  //   request_new_playlist(1); stop
  // A second, sharper one: move the allocation in `request` to AFTER the load
  // is issued (:242 below :253), and it is refuted at depth 1.
  // Note that `load_succeeded_after_stop_commits` does NOT refute this -- it
  // retires the load as it installs it -- which is why the negation test is
  // stated against `stop` directly.
  //
  // What it catches in production: two playlist builds in flight at once, the
  // slower one landing last and winning -- the playback equivalent of the two
  // sockets opened across the resolve await in rust_device_presence_client.
  val single_flight_load = and {
    live_loads <= 1,
    (s.phase == PHASE_LOADING) == (live_loads == 1),
    s.loads_in_flight.forall(g => g >= 1 and g <= s.generation),
  }

  // A `pendingSeek` never outlives the load it was held for.
  //
  // Conjunct 1 is maintained by `loadFailed` (:317), `stop` (:419-424) and
  // `request` (:250) all clearing it; conjunct 2 says a seek held during a
  // load is genuinely HELD -- `seek` while loading issues no effect (:337-342),
  // so no acknowledgement can be outstanding for it; conjunct 3 says a pending
  // seek in a loaded phase is an outstanding acknowledgement rather than a
  // held target. NEGATION TEST: drop `pendingSeek: null` from `loadFailed`
  // (:317); conjunct 1 is refuted at depth 3:
  //   request_new_playlist(1); seek_held_while_loading(0); load_failed(1)
  //
  // What it catches in production: a scrubber frozen against reported
  // positions forever, because a load that never landed left the latch set --
  // the same absorbing-latch shape as `_resumePending` in capture_resume.qnt.
  val held_seek_is_applied_or_dropped_with_its_load = and {
    (s.phase == PHASE_IDLE or s.phase == PHASE_FAILED)
      .implies(not(s.has_pending_seek)),
    (s.phase == PHASE_LOADING).implies(s.seek_acks == 0),
    (s.has_pending_seek and s.phase != PHASE_LOADING).implies(s.seek_acks >= 1),
  }

  // After `stop`, a load issued before it can never install a timeline.
  //
  // STRUCTURAL, and guarded twice over: `stop` allocates a fresh generation
  // (:417) AND `loadSucceeded` refuses to install unless the phase is still
  // `loading` (:264). Either guard alone suffices, which is why the ghost
  // conjunct needs BOTH removed: set STOP_BUMPS_GENERATION and
  // LOAD_PHASE_GUARD_ENABLED to false and it is refuted at depth 3:
  //   request_new_playlist(1); stop; load_succeeded_after_stop_commits(1, ..., 1)
  // Conjuncts 2 and 3 are weaker and fall to the generation bump alone: drop
  // it from `stop` and they are refuted at depth 2 by
  //   request_new_playlist(1); stop
  // Witness `stop_raced_load_reached` proves the race window is actually
  // entered, rather than the invariant holding because nothing ever stops
  // during a load.
  //
  // What it catches in production: the failure mode the comment at :410-412
  // names -- a torn-down session coming back to life around a player the
  // caller has already disposed.
  val stop_prevents_late_install = and {
    not(s.late_install_after_stop),
    (s.stopped_through > 0).implies(
      s.loads_in_flight.forall(g => (g <= s.stopped_through).implies(g < s.generation))
    ),
    (loads_outliving_a_stop > 0).implies((s.phase != PHASE_PLAYING) or (live_loads == 0)),
  }

  // The three claims playback_timeline.dart:11-12 names as belonging to this
  // model.
  //
  // STRUCTURAL: `locate` returns null exactly when `entries.isEmpty` (:104)
  // and clamps rather than rejects (:105). NEGATION TEST: make `tl_locate`
  // return NO_CURSOR when `position > tl_total(tl)` -- i.e. reject an
  // out-of-range scrub instead of clamping it, the decision the comment at
  // :96-99 explicitly defends. Refuted at depth 2 -- the first state with a
  // non-empty timeline -- by probe position 5:
  //   request_new_playlist(1); load_succeeded_without_seek(1, TL_SINGLE)
  //
  // What it catches in production: a seek refused because a reported position
  // rounded a millisecond past the end of the playlist.
  val timeline_mapping_is_total = PROBE_POSITIONS.forall(p => and {
    tl_is_empty(s.timeline) == (tl_locate(s.timeline, p).index == NO_CURSOR_INDEX),
    tl_is_empty(s.timeline) or and {
      tl_locate(s.timeline, p).index >= 0,
      tl_locate(s.timeline, p).index < s.timeline.count,
    },
  })

  // `locate(positionOf(c)) == c` for every cursor `locate` can produce
  // (playback_timeline.dart:131-132), stated in the direction that matters:
  // a position survives the round trip up to the clamp.
  //
  // STRUCTURAL. NEGATION TEST: make `tl_found_index` return 0 unconditionally
  // -- i.e. drop the binary search at :110-121 and always resolve into the
  // first entry. Refuted at depth 2 on TL_PAIR at probe position 2:
  //   request_new_playlist(1); load_succeeded_without_seek(1, TL_PAIR)
  //
  // What it catches in production: the scrubber and the player disagreeing
  // about where the playhead is, which is the whole failure mode the comment
  // at playback_timeline.dart:183-185 warns about.
  val mapping_roundtrips = PROBE_POSITIONS.forall(p =>
    tl_is_empty(s.timeline) or
      tl_position_of(s.timeline, tl_locate(s.timeline, p))
        == clamp_at(p, 0, tl_total(s.timeline))
  )

  // A cursor's offset is always inside its own entry, so
  // `entry.sourceOffset + cursor.offset` can never point past EOF.
  //
  // STRUCTURAL. NEGATION TEST: remove BOTH clamps from `tl_locate` (the
  // position clamp at :105 and the offset clamp at :123-127); refuted at
  // depth 2 by probe position 5 against TL_SINGLE, whose total is 2:
  //   request_new_playlist(1); load_succeeded_without_seek(1, TL_SINGLE)
  //
  // What it catches in production: `ClippingAudioSource` handed an offset past
  // the end of the file, which is the hazard clipFor's comment at :224-227
  // describes.
  val cursor_offset_within_entry = PROBE_POSITIONS.forall(p =>
    tl_is_empty(s.timeline) or and {
      tl_locate(s.timeline, p).offset >= 0,
      tl_locate(s.timeline, p).offset
        <= tl_duration_of(s.timeline, tl_locate(s.timeline, p).index),
    }
  )

  // The CI regression guard. Everything above, and nothing that is known to
  // fail: a must-pass aggregate containing a known-failing conjunct would name
  // many properties at once and hide a real regression in any of the others.
  val playback_session_safety = and {
    domain_bounds,
    position_within_timeline,
    idle_is_quiescent,
    failed_has_a_reason,
    no_stale_result_commits,
    single_flight_load,
    held_seek_is_applied_or_dropped_with_its_load,
    stop_prevents_late_install,
    timeline_mapping_is_total,
    mapping_roundtrips,
    cursor_offset_within_entry,
  }

  // ---------------------------------------------------------------------------
  // Defect invariants (each expected to produce a COUNTEREXAMPLE)
  // ---------------------------------------------------------------------------

  // DEFECT 1 - FIXED IN THE DART; THIS ENTRY IS STALE.
  //
  // The guard this entry says is absent is now at
  // playback_session_policy.dart:295 -- `if (timeline.isEmpty) return
  // loadFailed(state, generation, 'No local audio in that range.')`. Confirmed
  // by executing formal/tlc/playback_session.tla, where the same property is
  // `LoadedHasATimeline`, holds over the whole reachable state graph, and is
  // refuted on demand by setting `EmptyLoadGuard = FALSE`. The paragraph below
  // is kept because the SHAPE of the defect is worth keeping; its line
  // references are to a version of the file that no longer exists.
  //
  // a successful load of an EMPTY playlist lands in `playing`.
  // playback_session_policy.dart:258-301 has no empty-timeline guard: the
  // `timeline.isNotEmpty` test at :274 governs only the held seek, and :291-300
  // installs `phase: PlaybackPhase.playing` unconditionally. The result is a
  // session that reports `isLoaded`, `isPlaying` and `canSeek` over a timeline
  // whose `total` is zero: the scrubber is drawn, every gesture is discarded
  // at :345, every reported position is discarded at :384, and only `request`
  // or `stop` can leave. `PlaybackTimeline.forRange` produces exactly this
  // timeline when every candidate segment clips to zero duration (:202).
  // Refuted at depth 2: request_new_playlist(1); load_succeeded_empty_timeline(1).
  // Witnesses: `loaded_empty_timeline_reached`,
  // `empty_timeline_refuses_seek_reached`.
  val loaded_has_a_timeline =
    (s.phase == PHASE_PLAYING or s.phase == PHASE_PAUSED)
      .implies(not(tl_is_empty(s.timeline)))

  // DEFECT 2 - FIXED IN THE DART; THIS ENTRY IS STALE.
  //
  // `seek` now allocates a monotone `seekToken` (playback_session_policy.dart:381)
  // and `seekApplied` matches on it as well as the generation (:404), which is
  // exactly the seek identity this entry says is missing. Confirmed by
  // executing formal/tlc/playback_session.tla, where the same property is
  // `SeekAckMatchesItsSeek`, holds over the whole reachable state graph, and is
  // refuted on demand by setting `SeekTokenGuard = FALSE` -- producing the
  // drag-then-first-ack trace described below in six states. The paragraph
  // below is kept for the shape; its line references are stale.
  //
  // a seek acknowledgement identifies a generation, not a seek.
  // `seek` does not allocate a generation (playback_session_policy.dart:344-350)
  // and `seekApplied` matches on the generation alone (:359), so when two seeks
  // are outstanding under one generation the first acknowledgement to arrive
  // clears `pendingSeek` while the second seek is still in flight. That
  // re-opens `positionReported` (:380) against an engine that has not moved
  // yet, and the scrubber snaps back to the pre-seek position -- the exact
  // behaviour the field comment at :169-173 says the latch prevents.
  // Refuted at depth 5: request; load; seek; seek; seek_applied.
  // Witness: `stale_ack_cleared_live_seek_reached`.
  val seek_ack_matches_its_seek = not(s.ack_cleared_live_seek)

  // ---------------------------------------------------------------------------
  // Witnesses. Every one is a reachability obligation: a witness that never
  // fires fails the run (formal/VACUITY.md).
  // ---------------------------------------------------------------------------

  // Phase coverage. `idle_reached` deliberately requires a generation, so it
  // is a real teardown rather than a restatement of `init`. `loading_reached`
  // is honestly a depth-1 obligation -- it is listed for phase coverage, not
  // as evidence for any deep property.
  val idle_reached = (s.phase == PHASE_IDLE) and (s.generation > 0)
  val loading_reached = s.phase == PHASE_LOADING
  val playing_reached = (s.phase == PHASE_PLAYING) and not(tl_is_empty(s.timeline))
  val paused_reached = (s.phase == PHASE_PAUSED) and not(tl_is_empty(s.timeline))
  val failed_reached = s.phase == PHASE_FAILED

  // A seek held across a load and applied when it landed.
  val held_seek_applied_reached = s.held_seek_applied

  // A seek held across a load that failed, stopped or was superseded, and was
  // dropped with it. The other half of
  // `held_seek_is_applied_or_dropped_with_its_load`.
  val held_seek_dropped_reached = s.held_seek_dropped

  // An asynchronous result from a superseded generation actually arrived and
  // was dropped. Without this, `no_stale_result_commits` would be evaluated
  // only in states where no stale result was ever delivered.
  val stale_load_dropped_reached = s.stale_result_dropped

  // A stop racing an in-flight load: the session is torn down and the load it
  // issued is still outstanding.
  val stop_raced_load_reached = and {
    s.phase == PHASE_IDLE,
    s.stopped_through > 0,
    loads_outliving_a_stop >= 1,
  }

  // An engine position report suppressed by an outstanding seek.
  val position_report_suppressed_reached = s.position_report_suppressed

  // Re-requesting the playlist that is already loaded, and it being a no-op.
  val same_request_ignored_reached = s.same_request_ignored

  // DEFECT 1.
  val loaded_empty_timeline_reached = and {
    s.loaded_empty_timeline,
    session_is_loaded(s),
    tl_is_empty(s.timeline),
  }

  val empty_timeline_refuses_seek_reached = s.empty_timeline_refused_seek

  // DEFECT 2.
  val stale_ack_cleared_live_seek_reached = s.ack_cleared_live_seek
}
