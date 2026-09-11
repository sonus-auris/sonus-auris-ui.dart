// Bounded model of the shared Supabase presence/telemetry lifecycle reducer.
// Every callback and timer carries the generation that installed it. Events
// from any older or future generation stutter.
module supabase_realtime_lifecycle {
  type State = {
    phase: int,
    generation: int,
    retry_attempt: int,
    join_sent: bool,
    authentication_timeout_armed: bool,
    heartbeat_started: bool,
    heartbeat_sent: bool,
  }

  pure val PHASE_IDLE = 0
  pure val PHASE_CONNECTING = 1
  pure val PHASE_AUTHENTICATING = 2
  pure val PHASE_CONNECTED = 3
  pure val PHASE_WAITING_TO_RETRY = 4
  pure val PHASE_CLOSED = 5

  pure val MAX_GENERATION = 7
  pure val MAX_RETRY_ATTEMPT = 3
  pure val GENERATIONS: Set[int] = Set(0, 1, 2, 3, 4, 5, 6, 7)

  var s: State

  action init: bool = {
    s' = {
      phase: PHASE_IDLE,
      generation: 0,
      retry_attempt: 0,
      join_sent: false,
      authentication_timeout_armed: false,
      heartbeat_started: false,
      heartbeat_sent: false,
    }
  }

  action configure: bool = all {
    s.generation < MAX_GENERATION,
    s' = {
      phase: PHASE_CONNECTING,
      generation: s.generation + 1,
      retry_attempt: 0,
      join_sent: false,
      authentication_timeout_armed: false,
      heartbeat_started: false,
      heartbeat_sent: false,
    },
  }

  action transport_bound(event_generation: int): bool = all {
    event_generation == s.generation,
    s.phase == PHASE_CONNECTING,
    s' = {
      ...s,
      phase: PHASE_AUTHENTICATING,
      join_sent: true,
      authentication_timeout_armed: true,
    },
  }

  action authenticated(event_generation: int): bool = all {
    event_generation == s.generation,
    s.phase == PHASE_AUTHENTICATING,
    s.join_sent,
    s.authentication_timeout_armed,
    s' = {
      ...s,
      phase: PHASE_CONNECTED,
      retry_attempt: 0,
      authentication_timeout_armed: false,
      heartbeat_started: true,
    },
  }

  action heartbeat_timer(event_generation: int): bool = all {
    event_generation == s.generation,
    s.phase == PHASE_CONNECTED,
    s.heartbeat_started,
    s' = { ...s, heartbeat_sent: true },
  }

  action authentication_timed_out(event_generation: int): bool = all {
    event_generation == s.generation,
    s.phase == PHASE_AUTHENTICATING,
    s.authentication_timeout_armed,
    s.generation < MAX_GENERATION,
    s' = {
      phase: PHASE_WAITING_TO_RETRY,
      generation: s.generation + 1,
      retry_attempt: if (s.retry_attempt < MAX_RETRY_ATTEMPT)
        s.retry_attempt + 1
      else
        MAX_RETRY_ATTEMPT,
      join_sent: false,
      authentication_timeout_armed: false,
      heartbeat_started: false,
      heartbeat_sent: false,
    },
  }

  action transport_failed(event_generation: int): bool = all {
    event_generation == s.generation,
    Set(
      PHASE_CONNECTING,
      PHASE_AUTHENTICATING,
      PHASE_CONNECTED
    ).contains(s.phase),
    s.generation < MAX_GENERATION,
    s' = {
      phase: PHASE_WAITING_TO_RETRY,
      generation: s.generation + 1,
      retry_attempt: if (s.retry_attempt < MAX_RETRY_ATTEMPT)
        s.retry_attempt + 1
      else
        MAX_RETRY_ATTEMPT,
      join_sent: false,
      authentication_timeout_armed: false,
      heartbeat_started: false,
      heartbeat_sent: false,
    },
  }

  action retry_timer(event_generation: int): bool = all {
    event_generation == s.generation,
    s.phase == PHASE_WAITING_TO_RETRY,
    s.generation < MAX_GENERATION,
    s' = {
      ...s,
      phase: PHASE_CONNECTING,
      generation: s.generation + 1,
    },
  }

  action close: bool = all {
    s.phase != PHASE_CLOSED,
    s.generation < MAX_GENERATION,
    s' = {
      phase: PHASE_CLOSED,
      generation: s.generation + 1,
      retry_attempt: 0,
      join_sent: false,
      authentication_timeout_armed: false,
      heartbeat_started: false,
      heartbeat_sent: false,
    },
  }

  action stale_event(event_generation: int): bool = all {
    GENERATIONS.contains(event_generation),
    event_generation != s.generation,
    s' = s,
  }

  action idle: bool = s' = s

  action step: bool = {
    nondet event_generation = GENERATIONS.oneOf()
    any {
      configure,
      transport_bound(event_generation),
      authenticated(event_generation),
      heartbeat_timer(event_generation),
      authentication_timed_out(event_generation),
      transport_failed(event_generation),
      retry_timer(event_generation),
      close,
      stale_event(event_generation),
      idle,
    }
  }

  val supabase_realtime_safety = and {
    s.phase >= PHASE_IDLE,
    s.phase <= PHASE_CLOSED,
    s.generation >= 0,
    s.generation <= MAX_GENERATION,
    s.retry_attempt >= 0,
    s.retry_attempt <= MAX_RETRY_ATTEMPT,
    (s.phase == PHASE_IDLE).implies(and {
      s.generation == 0,
      s.retry_attempt == 0,
      not(s.join_sent),
      not(s.authentication_timeout_armed),
      not(s.heartbeat_started),
      not(s.heartbeat_sent),
    }),
    (s.phase == PHASE_CONNECTING).implies(and {
      not(s.join_sent),
      not(s.authentication_timeout_armed),
      not(s.heartbeat_started),
      not(s.heartbeat_sent),
    }),
    (s.phase == PHASE_AUTHENTICATING).implies(and {
      s.join_sent,
      s.authentication_timeout_armed,
      not(s.heartbeat_started),
      not(s.heartbeat_sent),
    }),
    (s.phase == PHASE_CONNECTED).implies(and {
      s.retry_attempt == 0,
      s.join_sent,
      not(s.authentication_timeout_armed),
      s.heartbeat_started,
    }),
    (s.phase == PHASE_WAITING_TO_RETRY).implies(and {
      s.retry_attempt > 0,
      not(s.join_sent),
      not(s.authentication_timeout_armed),
      not(s.heartbeat_started),
      not(s.heartbeat_sent),
    }),
    (s.phase == PHASE_CLOSED).implies(and {
      s.retry_attempt == 0,
      not(s.join_sent),
      not(s.authentication_timeout_armed),
      not(s.heartbeat_started),
      not(s.heartbeat_sent),
    }),
    s.heartbeat_sent.implies(and {
      s.phase == PHASE_CONNECTED,
      s.join_sent,
      s.heartbeat_started,
    }),
  }

  val authenticated_connection_reached = s.phase == PHASE_CONNECTED
  val authentication_timeout_reached = and {
    s.phase == PHASE_WAITING_TO_RETRY,
    s.retry_attempt > 0,
  }
  val terminal_close_reached = s.phase == PHASE_CLOSED
}
