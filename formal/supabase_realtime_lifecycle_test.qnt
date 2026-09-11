module supabase_realtime_lifecycle_test {
  import supabase_realtime_lifecycle.* from "./supabase_realtime_lifecycle"

  run authenticatedHeartbeatTest =
    init
      .then(configure)
      .then(transport_bound(1))
      .then(authenticated(1))
      .then(heartbeat_timer(1))
      .expect(and {
        s.phase == PHASE_CONNECTED,
        s.generation == 1,
        s.join_sent,
        not(s.authentication_timeout_armed),
        s.heartbeat_started,
        s.heartbeat_sent,
        supabase_realtime_safety,
      })

  run timeoutClosesBeforeRetryTest =
    init
      .then(configure)
      .then(transport_bound(1))
      .then(authentication_timed_out(1))
      .expect(and {
        s.phase == PHASE_WAITING_TO_RETRY,
        s.generation == 2,
        s.retry_attempt == 1,
        not(s.join_sent),
        not(s.authentication_timeout_armed),
        supabase_realtime_safety,
      })

  run staleFailureCannotCloseReplacementTest =
    init
      .then(configure)
      .then(transport_bound(1))
      .then(configure)
      .then(stale_event(1))
      .then(transport_bound(2))
      .then(authenticated(2))
      .expect(and {
        s.phase == PHASE_CONNECTED,
        s.generation == 2,
        supabase_realtime_safety,
      })

  run duplicateFailureAdvancesOnceTest =
    init
      .then(configure)
      .then(transport_failed(1))
      .then(stale_event(1))
      .expect(and {
        s.phase == PHASE_WAITING_TO_RETRY,
        s.generation == 2,
        s.retry_attempt == 1,
        supabase_realtime_safety,
      })

  run closeResetsBackoffTest =
    init
      .then(configure)
      .then(transport_failed(1))
      .then(close)
      .expect(and {
        s.phase == PHASE_CLOSED,
        s.generation == 3,
        s.retry_attempt == 0,
        supabase_realtime_safety,
      })

  run heartbeatBeforeAuthenticationIsRejectedTest =
    init
      .then(configure)
      .then(heartbeat_timer(1))
      .fail()
}
