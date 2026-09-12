// A stateful fuzzer over the action alphabet, with deterministic seeds and
// counterexample shrinking.
//
// The exhaustive replay suite covers every ORDER up to the corpus depth. This
// one covers LENGTH: random walks far past that depth, where an absorbing state,
// a leaked latch or an unbounded counter shows up and a short trace cannot.
//
// Two properties are checked after every step:
//
//   P1  the controller never throws out of an action that the model says is
//       fireable from the current state
//   P2  the view model stays internally consistent -- the oracle below
//
// A failure is shrunk by delta debugging to a minimal still-failing trace before
// it is reported, because a 40-step random walk is not a bug report.
//
// Determinism: the seeds are committed in `test/generated/action_fuzz_seeds.json`
// so a failure reproduces exactly. `SONUS_FUZZ_SEEDS` overrides the count for a
// longer soak; `SONUS_FUZZ_STEPS` overrides the walk length.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:audio_dashcam/src/app/app_view_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/action_matrix_harness.dart';

const int _defaultSeeds = int.fromEnvironment('SONUS_FUZZ_SEEDS', defaultValue: 24);
const int _defaultSteps = int.fromEnvironment('SONUS_FUZZ_STEPS', defaultValue: 30);

/// The oracle. Each entry returns null when it holds, or a description when it
/// does not. These are deliberately properties of the OBSERVABLE surface: a test
/// that reaches into privates is testing the implementation, not the behaviour.
List<String> _violations(AppViewModel model) {
  final problems = <String>[];

  if (model.recorder.isRecording && model.recorder.isStarting) {
    problems.add('recorder reports isRecording and isStarting at once');
  }
  if (model.pendingUploads < 0 || model.failedUploads < 0) {
    problems.add('negative upload counters: '
        '${model.pendingUploads} pending, ${model.failedUploads} failed');
  }
  if (model.failedUploads > model.pendingUploads) {
    problems.add('failedUploads (${model.failedUploads}) exceeds '
        'pendingUploads (${model.pendingUploads}), which counts it');
  }
  if (model.localBytes < 0 || model.cloudBytes < 0) {
    problems.add('negative byte totals');
  }
  if (model.localSegments.length > model.segments.length) {
    problems.add('more local segments than segments');
  }
  if (model.uploadedSegments > model.segments.length) {
    problems.add('more uploaded segments than segments');
  }
  if (model.isUploadGatePaused && model.pendingUploads == 0) {
    problems.add('upload gate reports paused with nothing pending');
  }
  if (model.playback.isPlaying && !model.playback.isLoaded) {
    problems.add('playback reports playing while not loaded');
  }
  if (model.isSignedIn && !model.hasSupabaseSession) {
    problems.add('signed in without a Supabase session');
  }
  if (model.isAwaitingDeviceRegistration && model.isDeviceRegistered) {
    problems.add('awaiting device registration while already registered');
  }
  final active = model.activeRecordingDuration;
  if (active.isNegative) {
    problems.add('negative active recording duration: $active');
  }
  if (!model.recorder.isRecording && active != Duration.zero) {
    problems.add('non-zero active duration while not recording: $active');
  }
  return problems;
}

Future<List<String>> _replay(List<String> trace) async {
  final harness = await ActionMatrixHarness.boot();
  try {
    for (final action in trace) {
      final outcome = await harness.fire(action);
      if (outcome.error != null) {
        return ['`$action` threw ${outcome.error}'];
      }
      final problems = _violations(await harness.viewModel());
      if (problems.isNotEmpty) {
        return problems;
      }
    }
    return const [];
  } finally {
    await harness.tearDown();
  }
}

/// Delta-debug a failing trace to a minimal still-failing one.
Future<List<String>> _shrink(List<String> trace) async {
  var current = List<String>.from(trace);
  var changed = true;
  while (changed) {
    changed = false;
    for (var index = 0; index < current.length; index++) {
      final candidate = [...current]..removeAt(index);
      if (candidate.isEmpty) continue;
      if ((await _replay(candidate)).isNotEmpty) {
        current = candidate;
        changed = true;
        break;
      }
    }
  }
  return current;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final seedsFile = File('test/generated/action_fuzz_seeds.json');
  final seeds = seedsFile.existsSync()
      ? ((jsonDecode(seedsFile.readAsStringSync()) as Map)['seeds'] as List)
          .cast<int>()
      : List<int>.generate(_defaultSeeds, (index) => index + 1);

  final alphabet = ActionMatrixHarness.boundActions.toList()..sort();

  test('the alphabet is large enough to fuzz meaningfully', () {
    expect(
      alphabet.length,
      greaterThanOrEqualTo(20),
      reason:
          'the harness binds only ${alphabet.length} actions. A fuzzer over a '
          'handful of actions is a smoke test wearing a costume.',
    );
  });

  for (final seed in seeds.take(_defaultSeeds)) {
    test('stateful fuzz, seed $seed', () async {
      final random = Random(seed);
      final harness = await ActionMatrixHarness.boot();
      final trace = <String>[];
      List<String> problems = const [];
      try {
        for (var step = 0; step < _defaultSteps; step++) {
          final action = alphabet[random.nextInt(alphabet.length)];
          trace.add(action);
          final outcome = await harness.fire(action);
          if (outcome.error != null) {
            problems = ['`$action` threw ${outcome.error}'];
            break;
          }
          problems = _violations(await harness.viewModel());
          if (problems.isNotEmpty) break;
        }
      } finally {
        await harness.tearDown();
      }

      if (problems.isEmpty) return;

      final minimal = await _shrink(trace);
      fail(
        'seed $seed violated the oracle after ${trace.length} actions.\n'
        'Problems: ${problems.join("; ")}\n'
        'Minimal reproducing trace (${minimal.length} actions):\n'
        '  ${minimal.join(" > ")}\n'
        'Reproduce with:\n'
        '  flutter test test/generated/action_sequence_fuzz_test.dart '
        '--plain-name "stateful fuzz, seed $seed"',
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  }
}
