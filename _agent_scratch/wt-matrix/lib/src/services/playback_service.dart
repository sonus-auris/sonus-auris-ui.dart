// Drives `just_audio` from the pure session policy.
//
// This file is deliberately thin. Everything worth reasoning about -- what a
// stale load may do, where a seek lands, whether a reported position is
// trustworthy -- lives in `playback_session_policy.dart` and
// `playback_timeline.dart`, which are pure and testable. This class only
// translates between that policy and the engine.
//
// The one piece of real translation it does: `just_audio` reports a position
// *within the current playlist item*, and the UI scrubs across the whole
// stitched window. `PlaybackTimeline` is the map between the two, and it is the
// same map used to build the sources -- if they ever came from different code
// the scrubber would report a position the audio is not at.
import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart';

import '../models/playback_snapshot.dart';
import '../models/recording_segment.dart';
import 'playback_session_policy.dart';
import 'playback_timeline.dart';

class PlaybackService {
  PlaybackService({AudioPlayer? player}) : _player = player ?? AudioPlayer() {
    _subscriptions.addAll([
      _player.playerStateStream.listen((state) {
        _apply(
          PlaybackSessionPolicy.transportChanged(
            _session,
            _session.generation,
            state.playing,
          ),
        );
      }),
      _player.positionStream.listen(_onEnginePosition),
      _player.currentIndexStream.listen((index) {
        _engineIndex = index;
        _onEnginePosition(_enginePosition);
      }),
    ]);
  }

  final AudioPlayer _player;
  final BehaviorSubject<PlaybackSnapshot> _snapshot = BehaviorSubject.seeded(
    const PlaybackSnapshot.empty(),
  );
  final List<StreamSubscription<dynamic>> _subscriptions = [];

  PlaybackSessionState _session = const PlaybackSessionState.idle();

  /// Last values the engine reported, kept so an index change and a position
  /// change can be combined into one timeline position.
  int? _engineIndex;
  Duration _enginePosition = Duration.zero;

  ValueStream<PlaybackSnapshot> get snapshots => _snapshot.stream;

  /// The playlist currently loaded, as one continuous track. The UI reads
  /// `timeline.total` for the scrubber's extent and
  /// `timeline.entries[i].segmentId` to know which row is playing.
  PlaybackTimeline get timeline => _session.timeline;

  PlaybackSessionState get session => _session;

  // -------------------------------------------------------------- requests

  /// Play one segment on its own. This is what tapping a row does.
  Future<void> playSegment(RecordingSegment segment) async {
    if (segment.localPath == null) {
      _fail('That clip is no longer on this device.');
      return;
    }
    final transition = PlaybackSessionPolicy.request(
      _session,
      PlaybackRequest.segment(segment.id),
    );
    if (transition.state.generation == _session.generation) {
      // Already the loaded playlist. Tapping the playing row is not a reload.
      return;
    }
    _commit(transition.state);
    await _load(
      _session.generation,
      PlaybackTimeline.forSegments(<RecordingSegment>[segment]),
      <AudioSource>[_sourceForSegment(segment)],
      loop: false,
    );
  }

  /// Play every local segment, oldest first.
  Future<void> playSegments(List<RecordingSegment> segments) async {
    final ordered = _orderedLocal(segments);
    if (ordered.isEmpty) {
      _fail('No local audio segments are available.');
      return;
    }
    final transition = PlaybackSessionPolicy.request(
      _session,
      const PlaybackRequest.window(),
    );
    if (transition.state.generation == _session.generation) return;
    _commit(transition.state);
    await _load(
      _session.generation,
      PlaybackTimeline.forSegments(ordered),
      ordered.map(_sourceForSegment).toList(),
      loop: false,
    );
  }

  /// Play a wall-clock range across the rolling window, stitching the segments
  /// that overlap it and clipping each to the range.
  Future<void> playRange(
    List<RecordingSegment> segments,
    DateTime startUtc,
    DateTime endUtc, {
    bool loop = false,
  }) async {
    final start = startUtc.toUtc();
    final end = endUtc.toUtc();
    if (!end.isAfter(start)) {
      _fail('End time must be after start time.');
      return;
    }
    // `PlaybackTimeline.forRange` applies exactly this overlap predicate, so
    // the sources and the timeline are built from the same set in the same
    // order. Divergence here is what makes a scrubber lie.
    final matching = _orderedLocal(segments)
        .where(
          (s) => s.endedAtUtc.isAfter(start) && s.startedAtUtc.isBefore(end),
        )
        .toList();
    final built = PlaybackTimeline.forRange(matching, start, end);
    if (built.isEmpty) {
      _fail('No local audio in that time range.');
      return;
    }
    final transition = PlaybackSessionPolicy.request(
      _session,
      PlaybackRequest.range(start: start, end: end, loop: loop),
    );
    if (transition.state.generation == _session.generation) return;
    _commit(transition.state);

    final sources = <AudioSource>[];
    for (final entry in built.entries) {
      final segment = matching.firstWhere((s) => s.id == entry.segmentId);
      sources.add(
        ClippingAudioSource(
          child: AudioSource.file(segment.localPath!, tag: segment.id),
          start: entry.sourceOffset,
          duration: entry.duration,
          tag: segment.id,
        ),
      );
    }
    await _load(_session.generation, built, sources, loop: loop);
  }

  // -------------------------------------------------------------- transport

  /// Scrub to a position on the stitched timeline.
  ///
  /// Safe to call while a playlist is still loading: the policy holds the
  /// target and applies it when the load lands.
  Future<void> seek(Duration timelinePosition) async {
    final transition = PlaybackSessionPolicy.seek(_session, timelinePosition);
    _commit(transition.state);
    await _runAll(transition.effects);
  }

  Future<void> resume() async {
    final transition = PlaybackSessionPolicy.play(_session);
    _commit(transition.state);
    await _runAll(transition.effects);
  }

  Future<void> pause() async {
    final transition = PlaybackSessionPolicy.pause(_session);
    _commit(transition.state);
    await _runAll(transition.effects);
  }

  Future<void> stop() async {
    final transition = PlaybackSessionPolicy.stop(_session);
    _commit(transition.state);
    await _runAll(transition.effects);
  }

  Future<void> dispose() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    await _snapshot.close();
    await _player.dispose();
  }

  // ---------------------------------------------------------------- engine

  Future<void> _load(
    int generation,
    PlaybackTimeline built,
    List<AudioSource> sources, {
    required bool loop,
  }) async {
    try {
      // The recorder leaves the shared audio session configured for *capture*
      // (playAndRecord + measurement mode + voiceCommunication usage), which on
      // Android routes output to the earpiece/voice-call stream -- so media
      // plays back inaudibly. Switch to a media/playback profile first.
      await _configureForPlayback();
      await _player.setVolume(1.0);
      await _player.setLoopMode(loop ? LoopMode.all : LoopMode.off);
      await _player.setAudioSources(
        sources,
        // Lazy-load instead of pulling every WAV into RAM: a wide window can be
        // many segments, and a big preload makes the app a bigger target for
        // Android's low-memory killer.
        preload: false,
      );
    } catch (error) {
      _apply(
        PlaybackSessionPolicy.loadFailed(
          _session,
          generation,
          error.toString(),
        ),
      );
      return;
    }
    // Guarded: between the await above and here the user may have tapped
    // another row or stopped. `loadSucceeded` drops a superseded generation.
    await _apply(
      PlaybackSessionPolicy.loadSucceeded(_session, generation, built),
    );
  }

  Future<void> _runAll(List<PlaybackEffect> effects) async {
    for (final effect in effects) {
      await _run(effect);
    }
  }

  Future<void> _run(PlaybackEffect effect) async {
    try {
      if (effect is SeekEffect) {
        await _player.seek(effect.cursor.offset, index: effect.cursor.index);
        await _apply(
          PlaybackSessionPolicy.seekApplied(
            _session,
            effect.generation,
            effect.token,
          ),
        );
      } else if (effect is PlayEffect) {
        // Not awaited: `just_audio`'s play() future completes when playback
        // *finishes*, not when it starts.
        unawaited(_player.play());
      } else if (effect is PauseEffect) {
        await _player.pause();
      } else if (effect is StopEffect) {
        await _player.stop();
        _engineIndex = null;
        _enginePosition = Duration.zero;
      }
    } catch (error) {
      _emit(_snapshotFor(_session).copyWith(error: error.toString()));
    }
  }

  void _onEnginePosition(Duration position) {
    _enginePosition = position;
    final index = _engineIndex;
    if (index == null) return;
    // Engine position is within the current item; the timeline is the map to a
    // position across the whole stitched window.
    final timelinePosition = _session.timeline.startOf(index) + position;
    _apply(
      PlaybackSessionPolicy.positionReported(
        _session,
        _session.generation,
        timelinePosition,
      ),
    );
  }

  Future<void> _apply(PlaybackTransition transition) async {
    _commit(transition.state);
    await _runAll(transition.effects);
  }

  void _commit(PlaybackSessionState state) {
    if (identical(state, _session)) return;
    _session = state;
    _emit(_snapshotFor(state));
  }

  void _fail(String message) {
    _emit(_snapshotFor(_session).copyWith(isLoaded: false, error: message));
  }

  /// Project the session onto the snapshot the UI already binds to.
  ///
  /// `duration` is the *stitched* total, not the current item's -- the scrubber
  /// spans the whole loaded window, and its value is fed straight back into
  /// [seek], which expects a timeline position.
  PlaybackSnapshot _snapshotFor(PlaybackSessionState state) {
    return PlaybackSnapshot(
      isLoaded: state.isLoaded,
      isPlaying: state.isPlaying,
      position: state.position,
      duration: state.timeline.total,
      currentIndex: state.timeline.isEmpty
          ? null
          : state.timeline.locate(state.position)?.index,
      error: state.error,
    );
  }

  Future<void> _configureForPlayback() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      await session.setActive(true);
    } catch (_) {
      // Leave the session as-is; playback still proceeds.
    }
  }

  void _emit(PlaybackSnapshot snapshot) {
    if (!_snapshot.isClosed) {
      _snapshot.add(snapshot);
    }
  }

  List<RecordingSegment> _orderedLocal(List<RecordingSegment> segments) {
    return segments.where((segment) => segment.localPath != null).toList()
      ..sort((a, b) => a.startedAtUtc.compareTo(b.startedAtUtc));
  }

  AudioSource _sourceForSegment(RecordingSegment segment) {
    final file = AudioSource.file(segment.localPath!, tag: segment.id);
    if (segment.trimStart <= Duration.zero) {
      return file;
    }
    return ClippingAudioSource(
      child: file,
      start: segment.trimStart,
      duration: segment.canonicalDuration,
      tag: segment.id,
    );
  }
}
