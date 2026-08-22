import 'package:flutter_test/flutter_test.dart';

import 'package:audio_dashcam/src/app/capture_lifecycle_machine.dart';

void main() {
  group('capture lifecycle machine', () {
    test('restart from stopped starts recording under one authority', () {
      const initial = CaptureLifecycleState.stopped();

      final requested = reduceCaptureLifecycle(
        initial,
        const CaptureLifecycleEvent.restartRequested(),
      );
      expect(requested.applied, isTrue);
      expect(requested.state.phase, CapturePhase.restarting);
      expect(requested.effect, CaptureEffect.startRecorder);

      final completed = reduceCaptureLifecycle(
        requested.state,
        CaptureLifecycleEvent.effectSucceeded(
          requested.state.activeGeneration!,
        ),
      );
      expect(completed.state.phase, CapturePhase.recording);
      expect(completed.state.invariantViolations(), isEmpty);
    });

    test('restart performs stop then start without changing authority', () {
      final recording = _recordingState();
      final requested = reduceCaptureLifecycle(
        recording,
        const CaptureLifecycleEvent.restartRequested(),
      );
      final generation = requested.state.activeGeneration!;
      expect(requested.effect, CaptureEffect.stopRecorder);

      final stopped = reduceCaptureLifecycle(
        requested.state,
        CaptureLifecycleEvent.effectSucceeded(generation),
      );
      expect(stopped.state.phase, CapturePhase.restarting);
      expect(stopped.state.activeGeneration, generation);
      expect(stopped.effect, CaptureEffect.startRecorder);

      final started = reduceCaptureLifecycle(
        stopped.state,
        CaptureLifecycleEvent.effectSucceeded(generation),
      );
      expect(started.state.phase, CapturePhase.recording);
      expect(started.state.generation, generation);
    });

    test('late asynchronous completions are explicit stuttering steps', () {
      final requested = reduceCaptureLifecycle(
        const CaptureLifecycleState.stopped(),
        const CaptureLifecycleEvent.startRequested(),
      );
      final stale = reduceCaptureLifecycle(
        requested.state,
        const CaptureLifecycleEvent.effectSucceeded(0),
      );

      expect(stale.disposition, CaptureTransitionDisposition.stale);
      expect(stale.state, requested.state);
      expect(stale.effect, CaptureEffect.none);
    });

    test('failed recovery cleans up before opening the microphone', () {
      final requested = reduceCaptureLifecycle(
        const CaptureLifecycleState.stopped(),
        const CaptureLifecycleEvent.startRequested(),
      );
      final failed = reduceCaptureLifecycle(
        requested.state,
        CaptureLifecycleEvent.effectFailed(
          requested.state.activeGeneration!,
          'microphone unavailable',
        ),
      );
      expect(failed.state.phase, CapturePhase.failed);
      expect(failed.state.error, 'microphone unavailable');

      final recovery = reduceCaptureLifecycle(
        failed.state,
        const CaptureLifecycleEvent.startRequested(),
      );
      expect(recovery.state.phase, CapturePhase.restarting);
      expect(recovery.effect, CaptureEffect.stopRecorder);
    });

    test('pause is accepted only while recording and has a stable state', () {
      final recording = _recordingState();
      final requested = reduceCaptureLifecycle(
        recording,
        const CaptureLifecycleEvent.pauseRequested(),
      );
      final paused = reduceCaptureLifecycle(
        requested.state,
        CaptureLifecycleEvent.effectSucceeded(
          requested.state.activeGeneration!,
        ),
      );

      expect(paused.state.phase, CapturePhase.paused);
      expect(paused.state.canStart, isTrue);
      expect(paused.state.canStop, isTrue);
      expect(paused.state.isBusy, isFalse);
    });

    test('bounded exhaustive exploration preserves every invariant', () {
      var frontier = <CaptureLifecycleState>{
        const CaptureLifecycleState.stopped(),
      };
      final visited = <CaptureLifecycleState>{...frontier};
      final reachedPhases = <CapturePhase>{CapturePhase.stopped};
      var transitionCount = 0;

      for (var depth = 0; depth < 12; depth += 1) {
        final next = <CaptureLifecycleState>{};
        for (final state in frontier) {
          for (final event in _eventsFor(state)) {
            final transition = reduceCaptureLifecycle(state, event);
            transitionCount += 1;
            final successor = transition.state;

            expect(
              successor.invariantViolations(),
              isEmpty,
              reason: '$state + ${event.kind} -> $successor',
            );
            expect(
              successor.generation,
              greaterThanOrEqualTo(state.generation),
            );
            expect(
              successor.generation,
              lessThanOrEqualTo(state.generation + 1),
            );
            if (successor.isBusy) {
              expect(successor.canStart, isFalse);
              expect(successor.canStop, isFalse);
              expect(successor.canRestart, isFalse);
              if (transition.disposition ==
                  CaptureTransitionDisposition.applied) {
                expect(transition.effect, successor.awaitingEffect);
              }
            } else {
              expect(transition.effect, CaptureEffect.none);
            }
            if (transition.disposition !=
                CaptureTransitionDisposition.applied) {
              expect(successor, state);
              expect(transition.effect, CaptureEffect.none);
            }

            reachedPhases.add(successor.phase);
            if (visited.add(successor)) {
              next.add(successor);
            }
          }
        }
        frontier = next;
      }

      expect(reachedPhases, containsAll(CapturePhase.values));
      expect(transitionCount, greaterThan(1000));
    });
  });
}

CaptureLifecycleState _recordingState() {
  final requested = reduceCaptureLifecycle(
    const CaptureLifecycleState.stopped(),
    const CaptureLifecycleEvent.startRequested(),
  );
  return reduceCaptureLifecycle(
    requested.state,
    CaptureLifecycleEvent.effectSucceeded(requested.state.activeGeneration!),
  ).state;
}

Iterable<CaptureLifecycleEvent> _eventsFor(CaptureLifecycleState state) sync* {
  yield const CaptureLifecycleEvent.startRequested();
  yield const CaptureLifecycleEvent.stopRequested();
  yield const CaptureLifecycleEvent.restartRequested();
  yield const CaptureLifecycleEvent.pauseRequested();
  yield const CaptureLifecycleEvent.recordingObserved();
  yield const CaptureLifecycleEvent.stoppedObserved();

  final current = state.activeGeneration ?? state.generation;
  yield CaptureLifecycleEvent.effectSucceeded(current);
  yield CaptureLifecycleEvent.effectFailed(current, 'modeled failure');
  yield CaptureLifecycleEvent.effectCancelled(current);
  yield CaptureLifecycleEvent.effectSucceeded(current + 1);
  yield CaptureLifecycleEvent.effectFailed(current + 1, 'future failure');
  yield CaptureLifecycleEvent.effectCancelled(current + 1);
  if (current > 0) {
    yield CaptureLifecycleEvent.effectSucceeded(current - 1);
    yield CaptureLifecycleEvent.effectFailed(current - 1, 'stale failure');
    yield CaptureLifecycleEvent.effectCancelled(current - 1);
  }
}
