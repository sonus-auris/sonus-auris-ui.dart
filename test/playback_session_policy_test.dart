// Covers the playback session state machine.
//
// The discipline under test is the one that fixed the leaked presence socket
// in `rust_device_presence_client.dart`: every asynchronous result carries the
// generation it was issued under, and a result from a superseded generation is
// dropped rather than applied. Loading a playlist is asynchronous and the user
// can tap another row, scrub, or stop while it is in flight.
//
// Formal model: formal/playback_session.qnt. Two invariants there were refuted
// against the first draft of this file and both defects are pinned below:
//   * `loaded_has_a_timeline` -- an empty successful load landed in `playing`,
//     a trap state where every seek and every position report was discarded.
//   * `seek_ack_matches_its_seek` -- an acknowledgement matched on generation
//     alone, so during a drag the first ack cleared the latch for a later seek
//     and the scrubber snapped back under the user's finger.
import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/services/playback_session_policy.dart';
import 'package:audio_dashcam/src/services/playback_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

const _epoch = 1700000000;

DateTime _at(int seconds) =>
    DateTime.fromMillisecondsSinceEpoch((_epoch + seconds) * 1000, isUtc: true);

RecordingSegment _segment(String id, int startSecond, int durationSeconds) {
  const rate = 16000;
  return RecordingSegment(
    id: id,
    startedAtUtc: _at(startSecond),
    endedAtUtc: _at(startSecond + durationSeconds),
    byteSize: 0,
    uploadStatus: SegmentUploadStatus.localOnly,
    localPath: '/tmp/$id.wav',
    sampleRate: rate,
    channels: 1,
    sampleCount: durationSeconds * rate,
  );
}

PlaybackTimeline _threeMinutes() =>
    PlaybackTimeline.forSegments(<RecordingSegment>[
      _segment('a', 0, 60),
      _segment('b', 60, 60),
      _segment('c', 120, 60),
    ]);

/// Load a playlist and return the state with it installed and playing.
PlaybackSessionState _loaded([PlaybackTimeline? timeline]) {
  var state = const PlaybackSessionState.idle();
  state = PlaybackSessionPolicy.request(
    state,
    const PlaybackRequest.window(),
  ).state;
  return PlaybackSessionPolicy.loadSucceeded(
    state,
    state.generation,
    timeline ?? _threeMinutes(),
  ).state;
}

void main() {
  group('request', () {
    test('supersedes anything in flight and bumps the generation', () {
      var state = const PlaybackSessionState.idle();
      final first = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.window(),
      );
      expect(first.state.phase, PlaybackPhase.loading);
      expect(first.effects.single, isA<LoadPlaylistEffect>());

      state = first.state;
      final second = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.segment('b'),
      );
      expect(second.state.generation, state.generation + 1);
    });

    test('re-requesting the loaded playlist is not a reload', () {
      var state = const PlaybackSessionState.idle();
      state = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.segment('b'),
      ).state;
      state = PlaybackSessionPolicy.loadSucceeded(
        state,
        state.generation,
        _threeMinutes(),
      ).state;

      final again = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.segment('b'),
      );
      expect(again.state.generation, state.generation);
      expect(again.effects, isEmpty);

      final other = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.segment('c'),
      );
      expect(other.state.generation, state.generation + 1);
    });
  });

  group('generation guard', () {
    test('a superseded load never installs its playlist', () {
      var state = const PlaybackSessionState.idle();
      state = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.window(),
      ).state;
      final stale = state.generation;

      state = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.segment('b'),
      ).state;

      final late = PlaybackSessionPolicy.loadSucceeded(
        state,
        stale,
        _threeMinutes(),
      );
      expect(late.state.phase, PlaybackPhase.loading);
      expect(late.state.timeline.isEmpty, isTrue);
      expect(late.effects, isEmpty);
    });

    test('stop prevents a load already in flight from coming back', () {
      var state = const PlaybackSessionState.idle();
      state = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.window(),
      ).state;
      final inFlight = state.generation;

      state = PlaybackSessionPolicy.stop(state).state;
      expect(state.phase, PlaybackPhase.idle);

      final late = PlaybackSessionPolicy.loadSucceeded(
        state,
        inFlight,
        _threeMinutes(),
      );
      expect(late.state.phase, PlaybackPhase.idle);
      expect(late.state.timeline.isEmpty, isTrue);
    });

    test('a stale position report is ignored', () {
      final state = _loaded();
      final result = PlaybackSessionPolicy.positionReported(
        state,
        state.generation - 1,
        const Duration(seconds: 30),
      );
      expect(result.state.position, state.position);
    });
  });

  group('seek', () {
    test('a seek while loading is held and applied when the load lands', () {
      var state = const PlaybackSessionState.idle();
      state = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.window(),
      ).state;

      final held = PlaybackSessionPolicy.seek(
        state,
        const Duration(seconds: 90),
      );
      expect(held.effects, isEmpty, reason: 'nothing to seek in yet');
      expect(held.state.pendingSeek, const Duration(seconds: 90));

      state = held.state;
      final landed = PlaybackSessionPolicy.loadSucceeded(
        state,
        state.generation,
        _threeMinutes(),
      );
      expect(landed.state.position, const Duration(seconds: 90));
      expect(
        landed.effects.whereType<SeekEffect>().single.position,
        const Duration(seconds: 90),
      );
    });

    test('clamps past either end rather than overrunning', () {
      final state = _loaded();
      expect(
        PlaybackSessionPolicy.seek(
          state,
          const Duration(hours: 9),
        ).state.position,
        state.timeline.total,
      );
      expect(
        PlaybackSessionPolicy.seek(
          state,
          const Duration(days: -1),
        ).state.position,
        Duration.zero,
      );
    });

    test('is inert once a load has failed', () {
      var state = const PlaybackSessionState.idle();
      state = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.window(),
      ).state;
      state = PlaybackSessionPolicy.loadFailed(
        state,
        state.generation,
        'x',
      ).state;
      expect(PlaybackSessionPolicy.seek(state, Duration.zero).effects, isEmpty);
    });

    test('engine positions are ignored until the seek is acknowledged', () {
      var state = _loaded();
      final seek = PlaybackSessionPolicy.seek(
        state,
        const Duration(seconds: 120),
      );
      state = seek.state;

      // The engine is still reporting where the audio actually is.
      state = PlaybackSessionPolicy.positionReported(
        state,
        state.generation,
        const Duration(seconds: 5),
      ).state;
      expect(
        state.position,
        const Duration(seconds: 120),
        reason: 'the scrubber must not snap back to the pre-seek position',
      );

      final token = seek.effects.whereType<SeekEffect>().single.token;
      state = PlaybackSessionPolicy.seekApplied(
        state,
        state.generation,
        token,
      ).state;
      state = PlaybackSessionPolicy.positionReported(
        state,
        state.generation,
        const Duration(seconds: 5),
      ).state;
      expect(state.position, const Duration(seconds: 5));
    });

    test('a stale acknowledgement does not clear a live seek', () {
      // Regression: `seekApplied` matched on the generation alone. A scrubber
      // drag issues many seeks under one generation, so the first ack to land
      // cleared the latch while a later seek was still in flight and the thumb
      // jumped backwards under the user's finger.
      var state = _loaded();

      final first = PlaybackSessionPolicy.seek(
        state,
        const Duration(seconds: 30),
      );
      state = first.state;
      final firstToken = first.effects.whereType<SeekEffect>().single.token;

      final second = PlaybackSessionPolicy.seek(
        state,
        const Duration(seconds: 150),
      );
      state = second.state;
      final secondToken = second.effects.whereType<SeekEffect>().single.token;
      expect(secondToken, isNot(firstToken));

      // The first acknowledgement lands late.
      state = PlaybackSessionPolicy.seekApplied(
        state,
        state.generation,
        firstToken,
      ).state;
      expect(state.pendingSeek, isNotNull);

      state = PlaybackSessionPolicy.positionReported(
        state,
        state.generation,
        const Duration(seconds: 30),
      ).state;
      expect(state.position, const Duration(seconds: 150));

      state = PlaybackSessionPolicy.seekApplied(
        state,
        state.generation,
        secondToken,
      ).state;
      expect(state.pendingSeek, isNull);
    });
  });

  group('load outcomes', () {
    test('an empty playlist is a failure, not a silent playing state', () {
      // Regression: `loadSucceeded` installed whatever timeline it was handed.
      // An empty one reported isLoaded/isPlaying/canSeek over a zero-length
      // timeline, and every seek and position report was then discarded -- a
      // trap only a new request or a stop could leave.
      var state = const PlaybackSessionState.idle();
      state = PlaybackSessionPolicy.request(
        state,
        PlaybackRequest.range(start: _at(0), end: _at(1)),
      ).state;

      final result = PlaybackSessionPolicy.loadSucceeded(
        state,
        state.generation,
        const PlaybackTimeline.empty(),
      );
      expect(result.state.phase, PlaybackPhase.failed);
      expect(result.state.error, isNotNull);
      expect(result.state.isPlaying, isFalse);
      expect(result.effects.whereType<PlayEffect>(), isEmpty);
    });

    test('a failure reports why and holds no timeline', () {
      var state = const PlaybackSessionState.idle();
      state = PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.window(),
      ).state;
      final result = PlaybackSessionPolicy.loadFailed(
        state,
        state.generation,
        'No local audio in that range.',
      );
      expect(result.state.phase, PlaybackPhase.failed);
      expect(result.state.error, 'No local audio in that range.');
      expect(result.state.timeline.isEmpty, isTrue);
    });
  });

  group('transport', () {
    test('pause then play round-trips through paused', () {
      var state = _loaded();
      expect(state.isPlaying, isTrue);

      state = PlaybackSessionPolicy.pause(state).state;
      expect(state.phase, PlaybackPhase.paused);
      expect(state.isLoaded, isTrue);

      final resumed = PlaybackSessionPolicy.play(state);
      expect(resumed.state.phase, PlaybackPhase.playing);
      expect(resumed.effects.single, isA<PlayEffect>());
    });

    test('play is inert when nothing is loaded', () {
      const state = PlaybackSessionState.idle();
      expect(PlaybackSessionPolicy.play(state).effects, isEmpty);
      expect(PlaybackSessionPolicy.pause(state).effects, isEmpty);
    });

    test('stop clears everything and is idempotent', () {
      var state = _loaded();
      final stopped = PlaybackSessionPolicy.stop(state);
      state = stopped.state;
      expect(state.phase, PlaybackPhase.idle);
      expect(state.timeline.isEmpty, isTrue);
      expect(state.position, Duration.zero);
      expect(state.pendingSeek, isNull);
      expect(stopped.effects.single, isA<StopEffect>());

      expect(PlaybackSessionPolicy.stop(state).effects, isEmpty);
    });

    test('the engine halting on its own is reflected as paused', () {
      final state = _loaded();
      final result = PlaybackSessionPolicy.transportChanged(
        state,
        state.generation,
        false,
      );
      expect(result.state.phase, PlaybackPhase.paused);
    });
  });
}
