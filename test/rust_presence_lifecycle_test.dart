import 'package:audio_dashcam/src/services/rust_presence_lifecycle.dart';
import 'package:flutter_test/flutter_test.dart';

String _stateKey(RustPresenceLifecycle state) =>
    '${state.phase.index}:${state.generation}:${state.retryAttempt}';

void _expectSameState(
  RustPresenceLifecycle actual,
  RustPresenceLifecycle expected,
) {
  expect(_stateKey(actual), _stateKey(expected));
}

void main() {
  test('authenticated lifecycle produces only phase-appropriate effects', () {
    var state = const RustPresenceLifecycle();

    var transition = rustPresenceAdvance(state, RustPresenceInput.configure);
    state = transition.state;
    expect(state.phase, RustPresencePhase.connecting);
    expect(transition.effects, [
      RustPresenceEffect.closeTransport,
      RustPresenceEffect.openTransport,
    ]);

    transition = rustPresenceAdvance(
      state,
      RustPresenceInput.transportReady,
      eventGeneration: state.generation,
    );
    state = transition.state;
    expect(state.phase, RustPresencePhase.authenticating);
    expect(transition.effects, [RustPresenceEffect.sendAuthentication]);

    transition = rustPresenceAdvance(
      state,
      RustPresenceInput.authenticated,
      eventGeneration: state.generation,
    );
    state = transition.state;
    expect(state.phase, RustPresencePhase.connected);
    expect(transition.effects, [RustPresenceEffect.startHeartbeat]);

    transition = rustPresenceAdvance(
      state,
      RustPresenceInput.heartbeatTimer,
      eventGeneration: state.generation,
    );
    expect(transition.effects, [RustPresenceEffect.sendHeartbeat]);
    expect(state.acceptsPresence, isTrue);
  });

  test('stale callbacks stutter after replacement, failure, and close', () {
    var state = rustPresenceAdvance(
      const RustPresenceLifecycle(),
      RustPresenceInput.configure,
    ).state;
    final firstGeneration = state.generation;

    state = rustPresenceAdvance(state, RustPresenceInput.configure).state;
    final replacement = state;
    for (final input in RustPresenceInput.values.where(
      (input) =>
          input != RustPresenceInput.configure &&
          input != RustPresenceInput.close,
    )) {
      final stale = rustPresenceAdvance(
        state,
        input,
        eventGeneration: firstGeneration,
      );
      _expectSameState(stale.state, replacement);
      expect(stale.effects, isEmpty, reason: input.name);
      expect(stale.isStutter, isTrue, reason: input.name);
    }

    state = rustPresenceAdvance(state, RustPresenceInput.close).state;
    final closed = state;
    expect(closed.phase, RustPresencePhase.closed);
    for (final input in RustPresenceInput.values.where(
      (input) =>
          input != RustPresenceInput.configure &&
          input != RustPresenceInput.close,
    )) {
      final stale = rustPresenceAdvance(
        state,
        input,
        eventGeneration: replacement.generation,
      );
      _expectSameState(stale.state, closed);
      expect(stale.effects, isEmpty, reason: input.name);
    }

    final retryAfterClose = rustPresenceAdvance(
      closed,
      RustPresenceInput.retryTimer,
      eventGeneration: closed.generation,
    );
    _expectSameState(retryAfterClose.state, closed);
    expect(retryAfterClose.effects, isEmpty);

    final reopened = rustPresenceAdvance(state, RustPresenceInput.configure);
    expect(reopened.state.phase, RustPresencePhase.connecting);
    expect(reopened.state.generation, closed.generation + 1);
  });

  test('retry backoff is monotone and capped at one minute', () {
    var state = rustPresenceAdvance(
      const RustPresenceLifecycle(),
      RustPresenceInput.configure,
    ).state;
    final delays = <Duration>[];

    for (var attempt = 0; attempt < 9; attempt += 1) {
      state = rustPresenceAdvance(
        state,
        RustPresenceInput.transportFailed,
        eventGeneration: state.generation,
      ).state;
      delays.add(state.reconnectDelay);
      state = rustPresenceAdvance(
        state,
        RustPresenceInput.retryTimer,
        eventGeneration: state.generation,
      ).state;
    }

    expect(delays.map((delay) => delay.inSeconds), [
      1,
      2,
      4,
      8,
      16,
      32,
      60,
      60,
      60,
    ]);
  });

  test('close is terminal until an explicit configure', () {
    var state = rustPresenceAdvance(
      const RustPresenceLifecycle(),
      RustPresenceInput.configure,
    ).state;
    state = rustPresenceAdvance(
      state,
      RustPresenceInput.transportReady,
      eventGeneration: state.generation,
    ).state;
    state = rustPresenceAdvance(state, RustPresenceInput.close).state;
    expect(state.phase, RustPresencePhase.closed);

    final failed = rustPresenceAdvance(
      state,
      RustPresenceInput.transportFailed,
      eventGeneration: state.generation,
    );
    _expectSameState(failed.state, state);
    expect(failed.effects, isEmpty);

    final duplicateClose = rustPresenceAdvance(state, RustPresenceInput.close);
    _expectSameState(duplicateClose.state, state);
    expect(duplicateClose.effects, isEmpty);
  });

  test('bounded exploration is total, deterministic, and invariant-safe', () {
    final initial = const RustPresenceLifecycle();
    final frontier = <RustPresenceLifecycle>[initial];
    final seen = <String>{_stateKey(initial)};

    for (var depth = 0; depth < 12 && frontier.isNotEmpty; depth += 1) {
      final currentLayer = List<RustPresenceLifecycle>.of(frontier);
      frontier.clear();
      for (final state in currentLayer) {
        expect(state.isValid, isTrue, reason: _stateKey(state));
        for (final input in RustPresenceInput.values) {
          final generations =
              input == RustPresenceInput.configure ||
                  input == RustPresenceInput.close
              ? const <int?>[null]
              : <int?>[
                  state.generation - 1,
                  state.generation,
                  state.generation + 1,
                  null,
                ];
          for (final eventGeneration in generations) {
            final first = rustPresenceAdvance(
              state,
              input,
              eventGeneration: eventGeneration,
            );
            final second = rustPresenceAdvance(
              state,
              input,
              eventGeneration: eventGeneration,
            );
            expect(first.state.isValid, isTrue);
            expect(_stateKey(first.state), _stateKey(second.state));
            expect(first.effects, second.effects);

            final isStaleTransportEvent =
                input != RustPresenceInput.configure &&
                input != RustPresenceInput.close &&
                eventGeneration != state.generation;
            if (isStaleTransportEvent) {
              _expectSameState(first.state, state);
              expect(first.effects, isEmpty);
            }

            if (state.phase == RustPresencePhase.closed &&
                input != RustPresenceInput.configure) {
              _expectSameState(first.state, state);
              expect(first.effects, isEmpty);
            }

            final key = _stateKey(first.state);
            if (first.state.generation <= 12 && seen.add(key)) {
              frontier.add(first.state);
            }
          }
        }
      }
    }

    expect(seen.length, greaterThan(40));
  });
}
