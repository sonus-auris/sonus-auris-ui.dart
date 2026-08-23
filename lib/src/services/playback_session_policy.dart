// The playback session as a pure state machine.
//
// Loading a playlist is asynchronous, and the user can tap another row, drag
// the scrubber, or stop while it is still in flight. That is the same shape of
// hazard that produced the leaked presence socket: a gate read before an
// `await` and acted on after it. The fix there is the discipline here --
// every asynchronous result carries the generation it was issued under, and a
// result from a superseded generation is dropped rather than applied.
//
// This file is pure: no player, no futures, no clock, no I/O. Transitions take
// a state and return a new state plus the effects the caller should execute.
// `PlaybackService` is the only thing that executes them, and it is thin by
// design so that everything worth reasoning about lives here.
//
// Formal model: formal/playback_session.qnt.
// House pattern: lib/src/services/segment_upload_state_machine.dart.

import 'playback_timeline.dart';

/// What the session is doing. Explicit rather than a set of booleans, so an
/// unreachable combination cannot be represented.
enum PlaybackPhase {
  /// Nothing loaded. The scrubber is absent.
  idle,

  /// A playlist is being built and handed to the engine. A seek issued now is
  /// held and applied once the load lands.
  loading,

  /// Loaded and advancing.
  playing,

  /// Loaded, was advancing, deliberately halted at a position.
  paused,

  /// The load failed. [PlaybackSessionState.error] says why.
  failed,
}

/// Which playlist the user asked for.
enum PlaybackRequestKind {
  /// Every local segment, oldest first.
  window,

  /// The segments overlapping a wall-clock range, clipped to it.
  range,

  /// One segment, on its own -- what tapping a row does.
  segment,
}

class PlaybackRequest {
  const PlaybackRequest.window()
    : kind = PlaybackRequestKind.window,
      segmentId = null,
      startUtc = null,
      endUtc = null,
      loop = false;

  const PlaybackRequest.range({
    required DateTime start,
    required DateTime end,
    this.loop = false,
  }) : kind = PlaybackRequestKind.range,
       segmentId = null,
       startUtc = start,
       endUtc = end;

  const PlaybackRequest.segment(String id)
    : kind = PlaybackRequestKind.segment,
      segmentId = id,
      startUtc = null,
      endUtc = null,
      loop = false;

  final PlaybackRequestKind kind;
  final String? segmentId;
  final DateTime? startUtc;
  final DateTime? endUtc;
  final bool loop;

  /// Two requests are equivalent when they would build the same playlist.
  /// Tapping the row that is already playing should not rebuild it.
  bool describesSamePlaylistAs(PlaybackRequest? other) {
    if (other == null) return false;
    if (other.kind != kind) return false;
    switch (kind) {
      case PlaybackRequestKind.window:
        return true;
      case PlaybackRequestKind.segment:
        return other.segmentId == segmentId;
      case PlaybackRequestKind.range:
        return other.startUtc == startUtc &&
            other.endUtc == endUtc &&
            other.loop == loop;
    }
  }
}

/// Something `PlaybackService` should do to the engine. Every effect carries
/// the generation it belongs to so a late completion identifies itself.
abstract class PlaybackEffect {
  const PlaybackEffect(this.generation);

  final int generation;
}

class LoadPlaylistEffect extends PlaybackEffect {
  const LoadPlaylistEffect(super.generation, this.request);

  final PlaybackRequest request;
}

class SeekEffect extends PlaybackEffect {
  const SeekEffect(
    super.generation,
    this.token,
    this.cursor,
    this.position,
  );

  /// Identifies this seek among the several a single scrubber drag issues
  /// under one generation. Without it the first acknowledgement to arrive
  /// clears the latch while a later seek is still in flight, and the scrubber
  /// snaps back under the user's finger to where the audio actually is.
  final int token;

  /// Where in the playlist to land.
  final PlaybackCursor cursor;

  /// The same point expressed on the stitched timeline, for the UI.
  final Duration position;
}

class PlayEffect extends PlaybackEffect {
  const PlayEffect(super.generation);
}

class PauseEffect extends PlaybackEffect {
  const PauseEffect(super.generation);
}

class StopEffect extends PlaybackEffect {
  const StopEffect(super.generation);
}

class PlaybackSessionState {
  const PlaybackSessionState({
    required this.phase,
    required this.generation,
    required this.timeline,
    required this.position,
    this.request,
    this.pendingSeek,
    this.seekToken = 0,
    this.error,
  });

  const PlaybackSessionState.idle()
    : phase = PlaybackPhase.idle,
      generation = 0,
      timeline = const PlaybackTimeline.empty(),
      position = Duration.zero,
      request = null,
      pendingSeek = null,
      seekToken = 0,
      error = null;

  final PlaybackPhase phase;

  /// Monotone. Incremented by every request and by [PlaybackSessionPolicy.stop];
  /// an asynchronous result carrying an older value is stale.
  final int generation;

  final PlaybackTimeline timeline;

  /// Position on the stitched timeline, never outside `[0, timeline.total]`.
  final Duration position;

  final PlaybackRequest? request;

  /// A seek that has been asked for but not yet confirmed applied -- either
  /// because the playlist is still loading, or because the engine has not
  /// acknowledged it. While it is set, engine-reported positions are ignored,
  /// so the scrubber does not snap back to where the audio still is.
  final Duration? pendingSeek;

  /// Token of the outstanding seek. Monotone within a session. An
  /// acknowledgement carrying an older token belongs to a seek that has since
  /// been superseded and must not clear the latch.
  final int seekToken;

  final String? error;

  bool get isLoaded =>
      phase == PlaybackPhase.playing || phase == PlaybackPhase.paused;

  bool get isPlaying => phase == PlaybackPhase.playing;

  /// True when the user may scrub. Loading counts: the seek is held and applied
  /// on arrival, which is better than a dead control.
  bool get canSeek => isLoaded || phase == PlaybackPhase.loading;

  PlaybackSessionState copyWith({
    PlaybackPhase? phase,
    int? generation,
    PlaybackTimeline? timeline,
    Duration? position,
    Object? request = _unset,
    Object? pendingSeek = _unset,
    int? seekToken,
    Object? error = _unset,
  }) {
    return PlaybackSessionState(
      phase: phase ?? this.phase,
      generation: generation ?? this.generation,
      timeline: timeline ?? this.timeline,
      position: position ?? this.position,
      request: identical(request, _unset)
          ? this.request
          : request as PlaybackRequest?,
      pendingSeek: identical(pendingSeek, _unset)
          ? this.pendingSeek
          : pendingSeek as Duration?,
      seekToken: seekToken ?? this.seekToken,
      error: identical(error, _unset) ? this.error : error as String?,
    );
  }

  static const _unset = Object();
}

/// A transition: the state that results, and what to do about it.
class PlaybackTransition {
  const PlaybackTransition(this.state, [this.effects = const <PlaybackEffect>[]]);

  final PlaybackSessionState state;

  /// What the caller should ask the engine to do. Empty does NOT mean "nothing
  /// happened": `seek` while loading and `seekApplied` both change state
  /// without producing an effect.
  final List<PlaybackEffect> effects;
}

/// Transitions for [PlaybackSessionState]. Every method is total: an input that
/// makes no sense in the current phase returns the state unchanged rather than
/// throwing, because these are driven by user gestures and engine callbacks and
/// neither can be relied on to arrive in order.
abstract final class PlaybackSessionPolicy {
  /// Ask for a playlist. Supersedes anything in flight.
  ///
  /// Re-requesting the playlist that is already loaded is a no-op rather than a
  /// reload, so tapping the playing row does not restart it. Use [play] or
  /// [pause] for transport.
  static PlaybackTransition request(
    PlaybackSessionState state,
    PlaybackRequest request,
  ) {
    if (state.isLoaded && request.describesSamePlaylistAs(state.request)) {
      return PlaybackTransition(state);
    }
    final generation = state.generation + 1;
    return PlaybackTransition(
      state.copyWith(
        phase: PlaybackPhase.loading,
        generation: generation,
        timeline: const PlaybackTimeline.empty(),
        position: Duration.zero,
        request: request,
        pendingSeek: null,
        error: null,
      ),
      <PlaybackEffect>[LoadPlaylistEffect(generation, request)],
    );
  }

  /// The engine accepted a playlist. Dropped if a newer request superseded it.
  static PlaybackTransition loadSucceeded(
    PlaybackSessionState state,
    int generation,
    PlaybackTimeline timeline,
  ) {
    if (generation != state.generation ||
        state.phase != PlaybackPhase.loading) {
      return PlaybackTransition(state);
    }

    // An empty playlist is a failed load, not a successful one. Without this
    // the session lands in `playing` over a zero-length timeline and becomes a
    // trap: `locate` returns null so every seek and every reported position is
    // discarded, the transport says it is playing, and only a new request or a
    // stop can leave. `PlaybackTimeline.forRange` returns empty whenever every
    // candidate segment clips to nothing, so this is reachable input, not a
    // hypothetical.
    if (timeline.isEmpty) {
      return loadFailed(state, generation, 'No local audio in that range.');
    }

    final effects = <PlaybackEffect>[];

    // A seek issued while loading is applied now rather than dropped -- the
    // user dragged the scrubber and is entitled to land where they let go.
    final held = state.pendingSeek;
    var position = Duration.zero;
    Duration? pendingSeek;
    var seekToken = state.seekToken;
    if (held != null) {
      final cursor = timeline.locate(held);
      if (cursor != null) {
        position = timeline.positionOf(cursor);
        seekToken = state.seekToken + 1;
        // The latch holds the *resolved* position, matching what `seek` stores,
        // so an adapter comparing the field verbatim sees one representation.
        pendingSeek = position;
        effects.add(SeekEffect(generation, seekToken, cursor, position));
      }
    }

    // A load always starts playing. There is no request that loads without
    // playing, so there is no phase for "loaded but never started" -- an
    // unreachable phase is a claim the model would satisfy vacuously.
    effects.add(PlayEffect(generation));

    return PlaybackTransition(
      state.copyWith(
        phase: PlaybackPhase.playing,
        timeline: timeline,
        position: position,
        pendingSeek: pendingSeek,
        seekToken: seekToken,
        error: null,
      ),
      effects,
    );
  }

  static PlaybackTransition loadFailed(
    PlaybackSessionState state,
    int generation,
    String message,
  ) {
    if (generation != state.generation ||
        state.phase != PlaybackPhase.loading) {
      return PlaybackTransition(state);
    }
    return PlaybackTransition(
      state.copyWith(
        phase: PlaybackPhase.failed,
        timeline: const PlaybackTimeline.empty(),
        position: Duration.zero,
        pendingSeek: null,
        error: message,
      ),
      <PlaybackEffect>[StopEffect(generation)],
    );
  }

  /// Scrub to a timeline position.
  ///
  /// While loading, the target is held rather than refused; [loadSucceeded]
  /// applies it. When there is nothing to seek in, this is a no-op.
  static PlaybackTransition seek(
    PlaybackSessionState state,
    Duration position,
  ) {
    if (state.phase == PlaybackPhase.idle ||
        state.phase == PlaybackPhase.failed) {
      return PlaybackTransition(state);
    }
    if (state.phase == PlaybackPhase.loading) {
      return PlaybackTransition(
        state.copyWith(pendingSeek: position),
        // Deliberately no effect: there is no playlist to seek in yet. The
        // held target is what makes this different from dropping the gesture.
        const <PlaybackEffect>[],
      );
    }
    final cursor = state.timeline.locate(position);
    if (cursor == null) return PlaybackTransition(state);
    final resolved = state.timeline.positionOf(cursor);
    final token = state.seekToken + 1;
    return PlaybackTransition(
      state.copyWith(
        position: resolved,
        pendingSeek: resolved,
        seekToken: token,
      ),
      <PlaybackEffect>[SeekEffect(state.generation, token, cursor, resolved)],
    );
  }

  /// The engine confirmed the seek landed. Until this arrives, reported
  /// positions are ignored.
  static PlaybackTransition seekApplied(
    PlaybackSessionState state,
    int generation,
    int token,
  ) {
    // The token check is what makes a scrubber drag safe. A drag issues many
    // seeks under one generation; without it the first acknowledgement clears
    // the latch, `positionReported` re-opens, and the thumb jumps back to where
    // the audio still is while the user is still dragging.
    if (generation != state.generation ||
        token != state.seekToken ||
        state.pendingSeek == null) {
      return PlaybackTransition(state);
    }
    // Acknowledgement only -- there is nothing further to ask the engine for.
    // The state change matters: it re-opens `positionReported`, which was being
    // ignored so the scrubber would not snap back to the pre-seek position.
    return PlaybackTransition(
      state.copyWith(pendingSeek: null),
      const <PlaybackEffect>[],
    );
  }

  /// A position reported by the engine. Ignored while loading, while a seek is
  /// outstanding, and from a superseded generation.
  static PlaybackTransition positionReported(
    PlaybackSessionState state,
    int generation,
    Duration position,
  ) {
    if (generation != state.generation ||
        !state.isLoaded ||
        state.pendingSeek != null) {
      return PlaybackTransition(state);
    }
    final cursor = state.timeline.locate(position);
    if (cursor == null) return PlaybackTransition(state);
    final resolved = state.timeline.positionOf(cursor);
    if (resolved == state.position) return PlaybackTransition(state);
    return PlaybackTransition(state.copyWith(position: resolved));
  }

  static PlaybackTransition play(PlaybackSessionState state) {
    if (state.phase != PlaybackPhase.paused) {
      return PlaybackTransition(state);
    }
    return PlaybackTransition(
      state.copyWith(phase: PlaybackPhase.playing),
      <PlaybackEffect>[PlayEffect(state.generation)],
    );
  }

  static PlaybackTransition pause(PlaybackSessionState state) {
    if (state.phase != PlaybackPhase.playing) {
      return PlaybackTransition(state);
    }
    return PlaybackTransition(
      state.copyWith(phase: PlaybackPhase.paused),
      <PlaybackEffect>[PauseEffect(state.generation)],
    );
  }

  /// Tear down. Bumps the generation so a load still in flight cannot install
  /// itself afterwards -- the failure mode that leaves a resource running with
  /// nothing pointing at it.
  static PlaybackTransition stop(PlaybackSessionState state) {
    if (state.phase == PlaybackPhase.idle) {
      return PlaybackTransition(state);
    }
    final generation = state.generation + 1;
    return PlaybackTransition(
      PlaybackSessionState(
        phase: PlaybackPhase.idle,
        generation: generation,
        timeline: const PlaybackTimeline.empty(),
        position: Duration.zero,
      ),
      <PlaybackEffect>[StopEffect(generation)],
    );
  }

  /// The engine reported that it started or stopped advancing on its own --
  /// an interruption, the end of the playlist, or a route change.
  static PlaybackTransition transportChanged(
    PlaybackSessionState state,
    int generation,
    bool playing,
  ) {
    if (generation != state.generation || !state.isLoaded) {
      return PlaybackTransition(state);
    }
    final next = playing ? PlaybackPhase.playing : PlaybackPhase.paused;
    if (next == state.phase) return PlaybackTransition(state);
    return PlaybackTransition(state.copyWith(phase: next));
  }
}
