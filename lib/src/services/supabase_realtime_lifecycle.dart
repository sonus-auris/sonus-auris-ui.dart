/// Pure authority for a Supabase Realtime WebSocket lifecycle.
///
/// The state value is immutable and every transport/timer input is scoped to
/// the generation that installed its callback. A stale callback can therefore
/// only stutter; it cannot close, authenticate, or reconnect a successor.
enum SupabaseRealtimePhase {
  idle,
  connecting,
  authenticating,
  connected,
  waitingToRetry,
  closed,
}

enum SupabaseRealtimeInput {
  configure,
  transportBound,
  authenticated,
  authenticationTimedOut,
  heartbeatTimer,
  transportFailed,
  retryTimer,
  close,
}

enum SupabaseRealtimeEffect {
  closeTransport,
  openTransport,
  sendJoin,
  startAuthenticationTimeout,
  cancelAuthenticationTimeout,
  startHeartbeat,
  sendHeartbeat,
  scheduleReconnect,
}

final class SupabaseRealtimeTransition {
  const SupabaseRealtimeTransition({
    required this.state,
    this.effects = const [],
  });

  final SupabaseRealtimeLifecycle state;
  final List<SupabaseRealtimeEffect> effects;

  bool get isStutter => effects.isEmpty;
}

final class SupabaseRealtimeLifecycle {
  const SupabaseRealtimeLifecycle({
    this.phase = SupabaseRealtimePhase.idle,
    this.generation = 0,
    this.retryAttempt = 0,
  });

  static const int maxRetryAttempt = 7;
  static const Duration maxReconnectDelay = Duration(minutes: 1);

  final SupabaseRealtimePhase phase;
  final int generation;
  final int retryAttempt;

  bool get isConnected => phase == SupabaseRealtimePhase.connected;

  bool get isValid {
    if (generation < 0 || retryAttempt < 0 || retryAttempt > maxRetryAttempt) {
      return false;
    }
    if ((phase == SupabaseRealtimePhase.idle ||
            phase == SupabaseRealtimePhase.closed ||
            phase == SupabaseRealtimePhase.connected) &&
        retryAttempt != 0) {
      return false;
    }
    return true;
  }

  Duration get reconnectDelay {
    if (phase != SupabaseRealtimePhase.waitingToRetry || retryAttempt == 0) {
      return Duration.zero;
    }
    final exponent = (retryAttempt - 1).clamp(0, 6).toInt();
    final seconds = 1 << exponent;
    return seconds >= maxReconnectDelay.inSeconds
        ? maxReconnectDelay
        : Duration(seconds: seconds);
  }

  SupabaseRealtimeTransition advance(
    SupabaseRealtimeInput input, {
    int? eventGeneration,
  }) {
    if (input == SupabaseRealtimeInput.configure) {
      return SupabaseRealtimeTransition(
        state: SupabaseRealtimeLifecycle(
          phase: SupabaseRealtimePhase.connecting,
          generation: generation + 1,
        ),
        effects: const [
          SupabaseRealtimeEffect.closeTransport,
          SupabaseRealtimeEffect.openTransport,
        ],
      );
    }

    if (input == SupabaseRealtimeInput.close) {
      if (phase == SupabaseRealtimePhase.closed) {
        return SupabaseRealtimeTransition(state: this);
      }
      return SupabaseRealtimeTransition(
        state: SupabaseRealtimeLifecycle(
          phase: SupabaseRealtimePhase.closed,
          generation: generation + 1,
        ),
        effects: const [SupabaseRealtimeEffect.closeTransport],
      );
    }

    if (eventGeneration != generation) {
      return SupabaseRealtimeTransition(state: this);
    }

    switch (input) {
      case SupabaseRealtimeInput.transportBound:
        if (phase != SupabaseRealtimePhase.connecting) {
          return SupabaseRealtimeTransition(state: this);
        }
        return SupabaseRealtimeTransition(
          state: SupabaseRealtimeLifecycle(
            phase: SupabaseRealtimePhase.authenticating,
            generation: generation,
            retryAttempt: retryAttempt,
          ),
          effects: const [
            SupabaseRealtimeEffect.sendJoin,
            SupabaseRealtimeEffect.startAuthenticationTimeout,
          ],
        );
      case SupabaseRealtimeInput.authenticated:
        if (phase != SupabaseRealtimePhase.authenticating) {
          return SupabaseRealtimeTransition(state: this);
        }
        return SupabaseRealtimeTransition(
          state: SupabaseRealtimeLifecycle(
            phase: SupabaseRealtimePhase.connected,
            generation: generation,
          ),
          effects: const [
            SupabaseRealtimeEffect.cancelAuthenticationTimeout,
            SupabaseRealtimeEffect.startHeartbeat,
          ],
        );
      case SupabaseRealtimeInput.heartbeatTimer:
        if (phase != SupabaseRealtimePhase.connected) {
          return SupabaseRealtimeTransition(state: this);
        }
        return SupabaseRealtimeTransition(
          state: this,
          effects: const [SupabaseRealtimeEffect.sendHeartbeat],
        );
      case SupabaseRealtimeInput.authenticationTimedOut:
      case SupabaseRealtimeInput.transportFailed:
        if (phase != SupabaseRealtimePhase.connecting &&
            phase != SupabaseRealtimePhase.authenticating &&
            phase != SupabaseRealtimePhase.connected) {
          return SupabaseRealtimeTransition(state: this);
        }
        final nextAttempt = (retryAttempt + 1).clamp(1, maxRetryAttempt);
        return SupabaseRealtimeTransition(
          state: SupabaseRealtimeLifecycle(
            phase: SupabaseRealtimePhase.waitingToRetry,
            generation: generation + 1,
            retryAttempt: nextAttempt,
          ),
          effects: const [
            SupabaseRealtimeEffect.closeTransport,
            SupabaseRealtimeEffect.scheduleReconnect,
          ],
        );
      case SupabaseRealtimeInput.retryTimer:
        if (phase != SupabaseRealtimePhase.waitingToRetry) {
          return SupabaseRealtimeTransition(state: this);
        }
        return SupabaseRealtimeTransition(
          state: SupabaseRealtimeLifecycle(
            phase: SupabaseRealtimePhase.connecting,
            generation: generation + 1,
            retryAttempt: retryAttempt,
          ),
          effects: const [SupabaseRealtimeEffect.openTransport],
        );
      case SupabaseRealtimeInput.configure:
      case SupabaseRealtimeInput.close:
        return SupabaseRealtimeTransition(state: this);
    }
  }
}
