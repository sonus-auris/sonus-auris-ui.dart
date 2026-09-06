// Refinement: replays model-generated ITF traces through the PRODUCTION
// PlaybackSessionPolicy and asserts the real Dart matches the model step for
// step.
//
// Why this file exists. Every `formal/*.fm.toml` in this repo lists a variant
// of `replay-manifest-generated-ITF-through-the-production-X` under
// `remaining_claims`, and `formal/CHECKERS.md` states the consequence plainly:
// a wrong reading of the Dart is invisible to every checker in that directory.
// The models and the code have been two parallel universes with nothing joining
// them. This is the join.
//
// The traces come from `formal/playback_trace_generator.py`, which walks
// `formal/playback_reference_model.py` -- a faithful transliteration of
// `lib/src/services/playback_session_policy.dart`. If someone edits the policy
// so it no longer refines the model, this test goes red naming the trace, the
// step index, the action and the field that diverged.
//
// Regenerate the corpus after any intentional policy change:
//   python3 formal/playback_trace_generator.py
//   python3 formal/playback_trace_generator.py --check   # CI: is it current?
//
// The corpus covers every action, every phase and every effect kind; the
// generator refuses to write one that does not (see `coverage`). Four traces
// are named after the defects they pin: `empty_load_is_a_failure`,
// `drag_stale_ack`, `stale_load_dropped`, `stop_beats_inflight_load`.
import 'dart:convert';
import 'dart:io';

import 'package:audio_dashcam/src/services/playback_session_policy.dart';
import 'package:audio_dashcam/src/services/playback_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

const _t0Micros = 1700000000 * 1000000;

DateTime _utc(int micros) =>
    DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);

/// Must match `TIMELINES` in formal/playback_trace_generator.py exactly. A
/// trace references a timeline by id rather than serialising it, so a
/// divergence here would silently weaken every assertion that follows.
PlaybackTimeline _timeline(String id) {
  PlaybackEntry entry(String segmentId, int startSec, int offsetSec, int lenSec) {
    return PlaybackEntry(
      segmentId: segmentId,
      startedAtUtc: _utc(_t0Micros + startSec * 1000000),
      sourceOffset: Duration(seconds: offsetSec),
      duration: Duration(seconds: lenSec),
    );
  }

  switch (id) {
    case 'empty':
      return const PlaybackTimeline.empty();
    case 'single60':
      return PlaybackTimeline(<PlaybackEntry>[entry('s0', 0, 0, 60)]);
    case 'triple60':
      return PlaybackTimeline(<PlaybackEntry>[
        entry('s0', 0, 0, 60),
        entry('s1', 60, 0, 60),
        entry('s2', 120, 0, 60),
      ]);
    case 'uneven':
      return PlaybackTimeline(<PlaybackEntry>[
        entry('a', 0, 0, 30),
        entry('b', 30, 0, 90),
        entry('c', 120, 0, 10),
      ]);
    case 'trimmed':
      return PlaybackTimeline(<PlaybackEntry>[
        entry('t0', 0, 2, 58),
        entry('t1', 58, 2, 58),
      ]);
    default:
      throw StateError('unknown timeline id "$id" -- the Dart catalogue has '
          'drifted from playback_trace_generator.py');
  }
}

/// ITF encodes integers as {"#bigint": "..."}; null stays null.
Duration? _duration(Object? value) {
  if (value == null) return null;
  final map = value as Map<String, dynamic>;
  return Duration(microseconds: int.parse(map['#bigint'] as String));
}

Duration _requiredDuration(Object? value) => _duration(value)!;

PlaybackPhase _phase(String name) =>
    PlaybackPhase.values.firstWhere((p) => p.name == name);

/// Apply one recorded action to the production policy.
PlaybackTransition _apply(
  PlaybackSessionState state,
  String action,
  Map<String, dynamic> picks,
) {
  switch (action) {
    case 'request_window':
      return PlaybackSessionPolicy.request(
        state,
        const PlaybackRequest.window(),
      );
    case 'request_segment':
      return PlaybackSessionPolicy.request(
        state,
        PlaybackRequest.segment(picks['segmentId'] as String),
      );
    case 'request_range':
      return PlaybackSessionPolicy.request(
        state,
        PlaybackRequest.range(
          start: _utc(_requiredDuration(picks['startUtc']).inMicroseconds),
          end: _utc(_requiredDuration(picks['endUtc']).inMicroseconds),
        ),
      );
    case 'load_succeeded':
      return PlaybackSessionPolicy.loadSucceeded(
        state,
        picks['generation'] as int,
        _timeline(picks['timelineId'] as String),
      );
    case 'load_failed':
      return PlaybackSessionPolicy.loadFailed(
        state,
        picks['generation'] as int,
        picks['message'] as String,
      );
    case 'seek':
      return PlaybackSessionPolicy.seek(
        state,
        _requiredDuration(picks['position']),
      );
    case 'seek_applied':
      return PlaybackSessionPolicy.seekApplied(
        state,
        picks['generation'] as int,
        picks['token'] as int,
      );
    case 'position_reported':
      return PlaybackSessionPolicy.positionReported(
        state,
        picks['generation'] as int,
        _requiredDuration(picks['position']),
      );
    case 'play':
      return PlaybackSessionPolicy.play(state);
    case 'pause':
      return PlaybackSessionPolicy.pause(state);
    case 'stop':
      return PlaybackSessionPolicy.stop(state);
    case 'transport_changed':
      return PlaybackSessionPolicy.transportChanged(
        state,
        picks['generation'] as int,
        picks['playing'] as bool,
      );
    default:
      throw StateError('trace names an action the driver does not know: '
          '"$action" -- add it here and to playback_trace_generator.py');
  }
}

String _effectName(PlaybackEffect effect) {
  if (effect is LoadPlaylistEffect) return 'load';
  if (effect is SeekEffect) return 'seek';
  if (effect is PlayEffect) return 'play';
  if (effect is PauseEffect) return 'pause';
  if (effect is StopEffect) return 'stop';
  throw StateError('unmodelled effect ${effect.runtimeType}');
}

void main() {
  final directory = Directory('formal/traces/playback_session');

  test('the trace corpus is present', () {
    expect(
      directory.existsSync(),
      isTrue,
      reason: 'run: python3 formal/playback_trace_generator.py',
    );
  });

  if (!directory.existsSync()) return;

  final files =
      directory
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.itf.json'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  test('the corpus is not empty', () {
    expect(files, isNotEmpty);
  });

  var totalSteps = 0;

  for (final file in files) {
    final trace = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final meta = trace['#meta'] as Map<String, dynamic>;
    final name = meta['name'] as String;
    final description = meta['description'] as String;
    final states = (trace['states'] as List<dynamic>)
        .cast<Map<String, dynamic>>();

    test('$name -- $description', () {
      var state = const PlaybackSessionState.idle();

      // Step 0 is the initial state; assert the production idle state agrees
      // with the model's before replaying anything.
      final initial = states.first;
      expect(state.phase.name, initial['phase'], reason: '$name step 0 phase');
      expect(state.generation, initial['generation']);
      expect(state.position, _requiredDuration(initial['position']));

      for (var i = 1; i < states.length; i++) {
        final step = states[i];
        final action = step['mbt::actionTaken'] as String;
        final picks = (step['mbt::nondetPicks'] as Map).cast<String, dynamic>();
        final where = '$name step $i ($action)';

        final transition = _apply(state, action, picks);
        state = transition.state;

        expect(state.phase, _phase(step['phase'] as String),
            reason: '$where: phase');
        expect(state.generation, step['generation'],
            reason: '$where: generation');
        expect(state.position, _requiredDuration(step['position']),
            reason: '$where: position');
        expect(state.pendingSeek, _duration(step['pendingSeek']),
            reason: '$where: pendingSeek');
        expect(state.seekToken, step['seekToken'],
            reason: '$where: seekToken');
        expect(state.error, step['error'], reason: '$where: error');
        expect(state.timeline.total,
            _requiredDuration(step['timelineTotal']),
            reason: '$where: timeline total');
        expect(state.timeline.length, step['timelineLength'],
            reason: '$where: timeline length');

        // Reaching the right state by the wrong route is still wrong: a policy
        // that silently dropped a SeekEffect would otherwise pass every
        // assertion above.
        final expected = (step['effects'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        expect(transition.effects.length, expected.length,
            reason: '$where: effect count '
                '(got ${transition.effects.map(_effectName).toList()})');
        for (var e = 0; e < expected.length; e++) {
          final actual = transition.effects[e];
          expect(_effectName(actual), expected[e]['name'],
              reason: '$where: effect $e kind');
          expect(actual.generation, expected[e]['generation'],
              reason: '$where: effect $e generation');
          if (actual is SeekEffect) {
            expect(actual.token, expected[e]['token'],
                reason: '$where: effect $e token');
            expect(actual.position, _requiredDuration(expected[e]['position']),
                reason: '$where: effect $e position');
            expect(actual.cursor.index, expected[e]['index'],
                reason: '$where: effect $e cursor index');
            expect(actual.cursor.offset,
                _requiredDuration(expected[e]['offset']),
                reason: '$where: effect $e cursor offset');
          }
        }

        totalSteps += 1;
      }
    });
  }

  tearDownAll(() {
    // Printed so a green run says how much was actually replayed. A corpus
    // that silently shrank to two traces would otherwise look identical to a
    // full one.
    // ignore: avoid_print
    print('refinement: replayed ${files.length} traces, $totalSteps steps, '
        'through the production PlaybackSessionPolicy');
  });
}
