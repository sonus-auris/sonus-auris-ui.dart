import 'package:audio_dashcam/src/services/supabase_realtime_lifecycle.dart';
import 'package:flutter_test/flutter_test.dart';

String _key(SupabaseRealtimeLifecycle state) =>
    '${state.phase.index}:${state.generation}:${state.retryAttempt}';

void main() {
  test('join and heartbeat effects are phase constrained', () {
    var state = const SupabaseRealtimeLifecycle();
    var transition = state.advance(SupabaseRealtimeInput.configure);
    state = transition.state;
    expect(transition.effects, [
      SupabaseRealtimeEffect.closeTransport,
      SupabaseRealtimeEffect.openTransport,
    ]);

    transition = state.advance(
      SupabaseRealtimeInput.transportBound,
      eventGeneration: state.generation,
    );
    state = transition.state;
    expect(transition.effects, [
      SupabaseRealtimeEffect.sendJoin,
      SupabaseRealtimeEffect.startAuthenticationTimeout,
    ]);

    transition = state.advance(
      SupabaseRealtimeInput.authenticated,
      eventGeneration: state.generation,
    );
    state = transition.state;
    expect(state.isConnected, isTrue);
    expect(transition.effects, [
      SupabaseRealtimeEffect.cancelAuthenticationTimeout,
      SupabaseRealtimeEffect.startHeartbeat,
    ]);
  });

  test('authentication timeout closes and schedules bounded reconnect', () {
    var state = const SupabaseRealtimeLifecycle()
        .advance(SupabaseRealtimeInput.configure)
        .state;
    state = state
        .advance(
          SupabaseRealtimeInput.transportBound,
          eventGeneration: state.generation,
        )
        .state;
    final transition = state.advance(
      SupabaseRealtimeInput.authenticationTimedOut,
      eventGeneration: state.generation,
    );

    expect(transition.state.phase, SupabaseRealtimePhase.waitingToRetry);
    expect(transition.state.reconnectDelay, const Duration(seconds: 1));
    expect(transition.effects, [
      SupabaseRealtimeEffect.closeTransport,
      SupabaseRealtimeEffect.scheduleReconnect,
    ]);
  });

  test('bounded exploration is total, deterministic, and invariant-safe', () {
    final initial = const SupabaseRealtimeLifecycle();
    final frontier = <SupabaseRealtimeLifecycle>[initial];
    final seen = <String>{_key(initial)};

    for (var depth = 0; depth < 12 && frontier.isNotEmpty; depth += 1) {
      final layer = List<SupabaseRealtimeLifecycle>.of(frontier);
      frontier.clear();
      for (final state in layer) {
        expect(state.isValid, isTrue, reason: _key(state));
        for (final input in SupabaseRealtimeInput.values) {
          final generations =
              input == SupabaseRealtimeInput.configure ||
                  input == SupabaseRealtimeInput.close
              ? const <int?>[null]
              : <int?>[
                  state.generation - 1,
                  state.generation,
                  state.generation + 1,
                  null,
                ];
          for (final generation in generations) {
            final first = state.advance(input, eventGeneration: generation);
            final second = state.advance(input, eventGeneration: generation);
            expect(first.state.isValid, isTrue);
            expect(_key(first.state), _key(second.state));
            expect(first.effects, second.effects);

            final stale =
                input != SupabaseRealtimeInput.configure &&
                input != SupabaseRealtimeInput.close &&
                generation != state.generation;
            if (stale) {
              expect(_key(first.state), _key(state));
              expect(first.effects, isEmpty);
            }

            final key = _key(first.state);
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
