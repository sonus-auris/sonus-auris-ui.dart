/// The authoritative, deterministic lifecycle for local microphone capture.
///
/// The reducer is total over every valid state/event pair. Side effects are
/// returned as data so callers cannot change lifecycle state independently of
/// the transition that authorized the microphone operation.
enum CapturePhase {
  stopped,
  starting,
  recording,
  stopping,
  restarting,
  paused,
  failed,
}

enum CaptureOperation { start, stop, restart, pause }

enum CaptureEffect { none, startRecorder, stopRecorder }

enum CaptureTransitionDisposition { applied, rejected, stale }

enum CaptureEventKind {
  startRequested,
  stopRequested,
  restartRequested,
  pauseRequested,
  effectSucceeded,
  effectFailed,
  effectCancelled,
  recordingObserved,
  stoppedObserved,
}

class CaptureLifecycleEvent {
  const CaptureLifecycleEvent._(this.kind, {this.generation, this.error});

  const CaptureLifecycleEvent.startRequested()
    : this._(CaptureEventKind.startRequested);

  const CaptureLifecycleEvent.stopRequested()
    : this._(CaptureEventKind.stopRequested);

  const CaptureLifecycleEvent.restartRequested()
    : this._(CaptureEventKind.restartRequested);

  const CaptureLifecycleEvent.pauseRequested()
    : this._(CaptureEventKind.pauseRequested);

  const CaptureLifecycleEvent.effectSucceeded(int generation)
    : this._(CaptureEventKind.effectSucceeded, generation: generation);

  const CaptureLifecycleEvent.effectFailed(int generation, Object error)
    : this._(
        CaptureEventKind.effectFailed,
        generation: generation,
        error: error,
      );

  const CaptureLifecycleEvent.effectCancelled(int generation)
    : this._(CaptureEventKind.effectCancelled, generation: generation);

  const CaptureLifecycleEvent.recordingObserved()
    : this._(CaptureEventKind.recordingObserved);

  const CaptureLifecycleEvent.stoppedObserved()
    : this._(CaptureEventKind.stoppedObserved);

  final CaptureEventKind kind;
  final int? generation;
  final Object? error;
}

class CaptureLifecycleState {
  const CaptureLifecycleState._({
    required this.phase,
    required this.generation,
    required this.activeGeneration,
    required this.operation,
    required this.awaitingEffect,
    required this.error,
  });

  const CaptureLifecycleState.stopped()
    : this._(
        phase: CapturePhase.stopped,
        generation: 0,
        activeGeneration: null,
        operation: null,
        awaitingEffect: CaptureEffect.none,
        error: null,
      );

  final CapturePhase phase;

  /// Monotonically increasing authority for asynchronous recorder effects.
  final int generation;

  /// The only generation allowed to complete the current operation.
  final int? activeGeneration;
  final CaptureOperation? operation;
  final CaptureEffect awaitingEffect;
  final String? error;

  bool get isBusy => switch (phase) {
    CapturePhase.starting ||
    CapturePhase.stopping ||
    CapturePhase.restarting => true,
    _ => false,
  };

  bool get isStarting =>
      isBusy && awaitingEffect == CaptureEffect.startRecorder;

  bool get isRecording => phase == CapturePhase.recording;

  bool get canStart => switch (phase) {
    CapturePhase.stopped || CapturePhase.paused || CapturePhase.failed => true,
    _ => false,
  };

  bool get canStop => switch (phase) {
    CapturePhase.recording ||
    CapturePhase.paused ||
    CapturePhase.failed => true,
    _ => false,
  };

  bool get canRestart => switch (phase) {
    CapturePhase.stopped ||
    CapturePhase.recording ||
    CapturePhase.paused ||
    CapturePhase.failed => true,
    _ => false,
  };

  bool get canPause => phase == CapturePhase.recording;

  String get label => switch (phase) {
    CapturePhase.stopped => 'Stopped',
    CapturePhase.starting => 'Starting…',
    CapturePhase.recording => 'Recording',
    CapturePhase.stopping => 'Stopping…',
    CapturePhase.restarting => 'Restarting…',
    CapturePhase.paused => 'Paused',
    CapturePhase.failed => 'Needs attention',
  };

  List<String> invariantViolations() {
    final violations = <String>[];
    if (generation < 0) {
      violations.add('generation must be non-negative');
    }
    final transitional = isBusy;
    if (transitional) {
      if (activeGeneration == null || activeGeneration! <= 0) {
        violations.add('a transitional state requires an active generation');
      }
      if (activeGeneration != null && activeGeneration! > generation) {
        violations.add('active generation cannot exceed generation');
      }
      if (operation == null) {
        violations.add('a transitional state requires an operation');
      }
      if (awaitingEffect == CaptureEffect.none) {
        violations.add('a transitional state requires an awaited effect');
      }
    } else {
      if (activeGeneration != null) {
        violations.add('a stable state cannot retain an active generation');
      }
      if (operation != null) {
        violations.add('a stable state cannot retain an operation');
      }
      if (awaitingEffect != CaptureEffect.none) {
        violations.add('a stable state cannot await an effect');
      }
    }
    if (phase == CapturePhase.starting &&
        (operation != CaptureOperation.start ||
            awaitingEffect != CaptureEffect.startRecorder)) {
      violations.add('starting must await the start operation');
    }
    if (phase == CapturePhase.stopping &&
        (!{CaptureOperation.stop, CaptureOperation.pause}.contains(operation) ||
            awaitingEffect != CaptureEffect.stopRecorder)) {
      violations.add('stopping must await a stop or pause operation');
    }
    if (phase == CapturePhase.restarting &&
        (operation != CaptureOperation.restart ||
            awaitingEffect == CaptureEffect.none)) {
      violations.add('restarting must retain restart authority');
    }
    if (phase == CapturePhase.failed) {
      if (error == null || error!.trim().isEmpty) {
        violations.add('failed must contain a non-empty error');
      }
    } else if (error != null) {
      violations.add('only failed may contain an error');
    }
    return violations;
  }

  void ensureValid() {
    final violations = invariantViolations();
    if (violations.isNotEmpty) {
      throw StateError('Invalid capture lifecycle: ${violations.join('; ')}');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CaptureLifecycleState &&
      phase == other.phase &&
      generation == other.generation &&
      activeGeneration == other.activeGeneration &&
      operation == other.operation &&
      awaitingEffect == other.awaitingEffect &&
      error == other.error;

  @override
  int get hashCode => Object.hash(
    phase,
    generation,
    activeGeneration,
    operation,
    awaitingEffect,
    error,
  );

  @override
  String toString() =>
      'CaptureLifecycleState('
      'phase: $phase, generation: $generation, '
      'activeGeneration: $activeGeneration, operation: $operation, '
      'awaitingEffect: $awaitingEffect, error: $error)';
}

class CaptureTransition {
  const CaptureTransition({
    required this.state,
    required this.effect,
    required this.disposition,
  });

  final CaptureLifecycleState state;
  final CaptureEffect effect;
  final CaptureTransitionDisposition disposition;

  bool get applied => disposition == CaptureTransitionDisposition.applied;
}

/// Pure transition function used by production code, tests, and model replay.
CaptureTransition reduceCaptureLifecycle(
  CaptureLifecycleState state,
  CaptureLifecycleEvent event,
) {
  state.ensureValid();
  final transition = switch (event.kind) {
    CaptureEventKind.startRequested => _requestStart(state),
    CaptureEventKind.stopRequested => _requestStop(state),
    CaptureEventKind.restartRequested => _requestRestart(state),
    CaptureEventKind.pauseRequested => _requestPause(state),
    CaptureEventKind.effectSucceeded => _completeEffect(
      state,
      event.generation!,
    ),
    CaptureEventKind.effectFailed => _failEffect(
      state,
      event.generation!,
      event.error,
    ),
    CaptureEventKind.effectCancelled => _cancelEffect(state, event.generation!),
    CaptureEventKind.recordingObserved => _recoverObserved(
      state,
      recording: true,
    ),
    CaptureEventKind.stoppedObserved => _recoverObserved(
      state,
      recording: false,
    ),
  };
  transition.state.ensureValid();
  return transition;
}

CaptureTransition _requestStart(CaptureLifecycleState state) {
  return switch (state.phase) {
    CapturePhase.stopped || CapturePhase.paused => _begin(
      state,
      phase: CapturePhase.starting,
      operation: CaptureOperation.start,
      effect: CaptureEffect.startRecorder,
    ),
    // A failed start may have left a partial OS/plugin resource. Recovery first
    // performs idempotent cleanup, then starts under the same generation.
    CapturePhase.failed => _begin(
      state,
      phase: CapturePhase.restarting,
      operation: CaptureOperation.restart,
      effect: CaptureEffect.stopRecorder,
    ),
    _ => _rejected(state),
  };
}

CaptureTransition _requestStop(CaptureLifecycleState state) {
  return switch (state.phase) {
    CapturePhase.recording ||
    CapturePhase.paused ||
    CapturePhase.failed => _begin(
      state,
      phase: CapturePhase.stopping,
      operation: CaptureOperation.stop,
      effect: CaptureEffect.stopRecorder,
    ),
    _ => _rejected(state),
  };
}

CaptureTransition _requestRestart(CaptureLifecycleState state) {
  return switch (state.phase) {
    CapturePhase.recording || CapturePhase.failed => _begin(
      state,
      phase: CapturePhase.restarting,
      operation: CaptureOperation.restart,
      effect: CaptureEffect.stopRecorder,
    ),
    CapturePhase.stopped || CapturePhase.paused => _begin(
      state,
      phase: CapturePhase.restarting,
      operation: CaptureOperation.restart,
      effect: CaptureEffect.startRecorder,
    ),
    _ => _rejected(state),
  };
}

CaptureTransition _requestPause(CaptureLifecycleState state) {
  if (state.phase != CapturePhase.recording) {
    return _rejected(state);
  }
  return _begin(
    state,
    phase: CapturePhase.stopping,
    operation: CaptureOperation.pause,
    effect: CaptureEffect.stopRecorder,
  );
}

CaptureTransition _completeEffect(CaptureLifecycleState state, int generation) {
  if (state.activeGeneration != generation) {
    return _stale(state);
  }
  return switch ((state.operation!, state.awaitingEffect)) {
    (CaptureOperation.start, CaptureEffect.startRecorder) => _appliedStable(
      _stable(state, CapturePhase.recording),
    ),
    (CaptureOperation.stop, CaptureEffect.stopRecorder) => _appliedStable(
      _stable(state, CapturePhase.stopped),
    ),
    (CaptureOperation.pause, CaptureEffect.stopRecorder) => _appliedStable(
      _stable(state, CapturePhase.paused),
    ),
    (CaptureOperation.restart, CaptureEffect.stopRecorder) => CaptureTransition(
      state: CaptureLifecycleState._(
        phase: CapturePhase.restarting,
        generation: state.generation,
        activeGeneration: generation,
        operation: CaptureOperation.restart,
        awaitingEffect: CaptureEffect.startRecorder,
        error: null,
      ),
      effect: CaptureEffect.startRecorder,
      disposition: CaptureTransitionDisposition.applied,
    ),
    (CaptureOperation.restart, CaptureEffect.startRecorder) => _appliedStable(
      _stable(state, CapturePhase.recording),
    ),
    _ => _rejected(state),
  };
}

CaptureTransition _failEffect(
  CaptureLifecycleState state,
  int generation,
  Object? error,
) {
  if (state.activeGeneration != generation) {
    return _stale(state);
  }
  final message = error?.toString().trim();
  final failed = CaptureLifecycleState._(
    phase: CapturePhase.failed,
    generation: state.generation,
    activeGeneration: null,
    operation: null,
    awaitingEffect: CaptureEffect.none,
    error: message == null || message.isEmpty
        ? 'Capture operation failed.'
        : message,
  );
  return _appliedStable(failed);
}

CaptureTransition _cancelEffect(CaptureLifecycleState state, int generation) {
  if (state.activeGeneration != generation) {
    return _stale(state);
  }
  return _appliedStable(_stable(state, CapturePhase.stopped));
}

CaptureTransition _recoverObserved(
  CaptureLifecycleState state, {
  required bool recording,
}) {
  final recovered = CaptureLifecycleState._(
    phase: recording ? CapturePhase.recording : CapturePhase.stopped,
    generation: state.generation + 1,
    activeGeneration: null,
    operation: null,
    awaitingEffect: CaptureEffect.none,
    error: null,
  );
  return _appliedStable(recovered);
}

CaptureTransition _begin(
  CaptureLifecycleState state, {
  required CapturePhase phase,
  required CaptureOperation operation,
  required CaptureEffect effect,
}) {
  final generation = state.generation + 1;
  return CaptureTransition(
    state: CaptureLifecycleState._(
      phase: phase,
      generation: generation,
      activeGeneration: generation,
      operation: operation,
      awaitingEffect: effect,
      error: null,
    ),
    effect: effect,
    disposition: CaptureTransitionDisposition.applied,
  );
}

CaptureLifecycleState _stable(
  CaptureLifecycleState state,
  CapturePhase phase,
) => CaptureLifecycleState._(
  phase: phase,
  generation: state.generation,
  activeGeneration: null,
  operation: null,
  awaitingEffect: CaptureEffect.none,
  error: null,
);

CaptureTransition _appliedStable(CaptureLifecycleState state) =>
    CaptureTransition(
      state: state,
      effect: CaptureEffect.none,
      disposition: CaptureTransitionDisposition.applied,
    );

CaptureTransition _rejected(CaptureLifecycleState state) => CaptureTransition(
  state: state,
  effect: CaptureEffect.none,
  disposition: CaptureTransitionDisposition.rejected,
);

CaptureTransition _stale(CaptureLifecycleState state) => CaptureTransition(
  state: state,
  effect: CaptureEffect.none,
  disposition: CaptureTransitionDisposition.stale,
);
