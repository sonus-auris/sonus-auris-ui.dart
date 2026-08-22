// Bounded control model for the production Dart capture lifecycle reducer.
// Integers are stable wire values for finite-state exploration, not UI labels.
module capture_lifecycle {
  type State = {
    phase: int,
    generation: int,
    active_generation: int,
    operation: int,
    effect: int,
    has_error: bool,
  }

  pure val STOPPED = 0
  pure val STARTING = 1
  pure val RECORDING = 2
  pure val STOPPING = 3
  pure val RESTARTING = 4
  pure val PAUSED = 5
  pure val FAILED = 6

  pure val OP_NONE = 0
  pure val OP_START = 1
  pure val OP_STOP = 2
  pure val OP_RESTART = 3
  pure val OP_PAUSE = 4

  pure val EFFECT_NONE = 0
  pure val EFFECT_START = 1
  pure val EFFECT_STOP = 2

  pure val MAX_GENERATION = 3
  pure val COMPLETION_GENERATIONS: Set[int] = Set(0, 1, 2, 3, 4)

  var s: State

  pure def stable(snapshot: State): bool =
    Set(STOPPED, RECORDING, PAUSED, FAILED).contains(snapshot.phase)

  pure def transitional(snapshot: State): bool =
    Set(STARTING, STOPPING, RESTARTING).contains(snapshot.phase)

  pure def stable_state(snapshot: State, next_phase: int, failed: bool): State = {
    ...snapshot,
    phase: next_phase,
    active_generation: 0,
    operation: OP_NONE,
    effect: EFFECT_NONE,
    has_error: failed,
  }

  action init: bool = {
    s' = {
      phase: STOPPED,
      generation: 0,
      active_generation: 0,
      operation: OP_NONE,
      effect: EFFECT_NONE,
      has_error: false,
    }
  }

  action request_start: bool = all {
    s.generation < MAX_GENERATION,
    Set(STOPPED, PAUSED, FAILED).contains(s.phase),
    s' = {
      ...s,
      phase: if (s.phase == FAILED) RESTARTING else STARTING,
      generation: s.generation + 1,
      active_generation: s.generation + 1,
      operation: if (s.phase == FAILED) OP_RESTART else OP_START,
      effect: if (s.phase == FAILED) EFFECT_STOP else EFFECT_START,
      has_error: false,
    },
  }

  action request_stop: bool = all {
    s.generation < MAX_GENERATION,
    Set(RECORDING, PAUSED, FAILED).contains(s.phase),
    s' = {
      ...s,
      phase: STOPPING,
      generation: s.generation + 1,
      active_generation: s.generation + 1,
      operation: OP_STOP,
      effect: EFFECT_STOP,
      has_error: false,
    },
  }

  action request_restart: bool = all {
    s.generation < MAX_GENERATION,
    Set(STOPPED, RECORDING, PAUSED, FAILED).contains(s.phase),
    s' = {
      ...s,
      phase: RESTARTING,
      generation: s.generation + 1,
      active_generation: s.generation + 1,
      operation: OP_RESTART,
      effect: if (Set(RECORDING, FAILED).contains(s.phase))
        EFFECT_STOP
      else
        EFFECT_START,
      has_error: false,
    },
  }

  action request_pause: bool = all {
    s.generation < MAX_GENERATION,
    s.phase == RECORDING,
    s' = {
      ...s,
      phase: STOPPING,
      generation: s.generation + 1,
      active_generation: s.generation + 1,
      operation: OP_PAUSE,
      effect: EFFECT_STOP,
      has_error: false,
    },
  }

  action matching_success: bool = all {
    transitional(s),
    s.active_generation > 0,
    if (s.operation == OP_RESTART and s.effect == EFFECT_STOP) {
      s' = { ...s, phase: RESTARTING, effect: EFFECT_START }
    } else if (s.operation == OP_PAUSE) {
      s' = stable_state(s, PAUSED, false)
    } else if (s.effect == EFFECT_STOP) {
      s' = stable_state(s, STOPPED, false)
    } else {
      s' = stable_state(s, RECORDING, false)
    },
  }

  action matching_failure: bool = all {
    transitional(s),
    s.active_generation > 0,
    s' = stable_state(s, FAILED, true),
  }

  action matching_cancellation: bool = all {
    transitional(s),
    s.active_generation > 0,
    s' = stable_state(s, STOPPED, false),
  }

  // A completion without current authority is an explicit stuttering step.
  action stale_completion(generation: int): bool = all {
    COMPLETION_GENERATIONS.contains(generation),
    generation != s.active_generation,
    s' = s,
  }

  // Recovery observations invalidate any in-flight completion by advancing the
  // generation before reconciling to a stable physical state.
  action observe_recording: bool = all {
    s.generation < MAX_GENERATION,
    s' = stable_state(
      { ...s, generation: s.generation + 1 },
      RECORDING,
      false
    ),
  }

  action observe_stopped: bool = all {
    s.generation < MAX_GENERATION,
    s' = stable_state(
      { ...s, generation: s.generation + 1 },
      STOPPED,
      false
    ),
  }

  // Rejected user inputs are defined, side-effect-free stuttering transitions.
  action rejected_or_idle: bool = s' = s

  action step: bool = {
    nondet completion_generation = COMPLETION_GENERATIONS.oneOf()
    any {
      request_start,
      request_stop,
      request_restart,
      request_pause,
      matching_success,
      matching_failure,
      matching_cancellation,
      stale_completion(completion_generation),
      observe_recording,
      observe_stopped,
      rejected_or_idle,
    }
  }

  val domain_bounds = and {
    Set(STOPPED, STARTING, RECORDING, STOPPING, RESTARTING, PAUSED, FAILED)
      .contains(s.phase),
    s.generation >= 0,
    s.generation <= MAX_GENERATION,
    s.active_generation >= 0,
    s.active_generation <= MAX_GENERATION,
    Set(OP_NONE, OP_START, OP_STOP, OP_RESTART, OP_PAUSE).contains(s.operation),
    Set(EFFECT_NONE, EFFECT_START, EFFECT_STOP).contains(s.effect),
  }

  val stable_has_no_async_authority = stable(s).implies(and {
    s.active_generation == 0,
    s.operation == OP_NONE,
    s.effect == EFFECT_NONE,
  })

  val transition_has_one_async_authority = transitional(s).implies(and {
    s.active_generation > 0,
    s.active_generation == s.generation,
    s.operation != OP_NONE,
    s.effect != EFFECT_NONE,
  })

  val phase_matches_effect = and {
    (s.phase == STARTING).implies(and {
      s.operation == OP_START,
      s.effect == EFFECT_START,
    }),
    (s.phase == STOPPING).implies(and {
      Set(OP_STOP, OP_PAUSE).contains(s.operation),
      s.effect == EFFECT_STOP,
    }),
    (s.phase == RESTARTING).implies(and {
      s.operation == OP_RESTART,
      Set(EFFECT_START, EFFECT_STOP).contains(s.effect),
    }),
  }

  val failure_is_explicit = (s.phase == FAILED) == s.has_error

  val capture_lifecycle_safety = and {
    domain_bounds,
    stable_has_no_async_authority,
    transition_has_one_async_authority,
    phase_matches_effect,
    failure_is_explicit,
  }

  val recording_reached = s.phase == RECORDING
  val paused_reached = s.phase == PAUSED
  val failed_reached = s.phase == FAILED
  val two_stage_restart_reached = and {
    s.phase == RESTARTING,
    s.effect == EFFECT_START,
  }
}
