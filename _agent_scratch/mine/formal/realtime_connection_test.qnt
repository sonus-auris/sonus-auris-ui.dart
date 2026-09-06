module realtime_connection_test {
  import realtime_connection.* from "./realtime_connection"

  // --- Healthy protocol --------------------------------------------------

  run healthyConnectAndJoinTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(join_reply(1))
      .expect(and {
        s.joined,
        s.current_epoch == 1,
        s.live_channels == Set(1),
        s.reconnect_attempt == 0,
        epoch_isolation,
        single_live_channel,
        single_flight_open,
        backoff_respected,
        join_handshake_bounded,
        single_backoff_advance,
        close_resets_backoff,
        realtime_connection_safety,
      })

  run dialIsGatedWhileChannelIsBoundTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(dial_from_caller)
      .fail()

  run closedClientDoesNotDialTest =
    init
      .then(client_configured)
      .then(client_signed_out)
      .then(dial_from_caller)
      .fail()

  run closedClientDoesNotBindAResolvedDialTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(client_signed_out)
      .then(dial_bind(1))
      .fail()

  // A dial that waits for the scheduled timer honours the backoff.
  run timerBackoffIsHonouredWhenNothingRedialsTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .then(tick)
      .then(dial_from_timer)
      .expect(and {
        s.last_dial_at == 1,
        s.required_gap == 1,
        s.reconnect_attempt == 1,
        not(s.timer_pending),
        backoff_respected,
        realtime_connection_safety,
      })

  // A successful join clears the escalated exponent.
  run joinResetsBackoffTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .then(tick)
      .then(dial_from_timer)
      .then(dial_bind(2))
      .then(join_reply(2))
      .expect(and {
        s.joined,
        s.reconnect_attempt == 0,
        s.failure_advances == 0,
        epoch_isolation,
        single_live_channel,
        realtime_connection_safety,
      })

  // --- DEFECT 1: orphaned `channel.ready` future -------------------------
  // supabase_device_presence_client.dart:161-166,
  // supabase_telemetry_realtime_client.dart:131-136,
  // rust_device_presence_client.dart:156 (the unguarded onError branch).
  //
  // Epoch 1's `ready` error tears down epoch 2's healthy channel.
  run staleReadyErrorKillsCurrentChannelTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(dial_bind(2))
      .then(transport_failure(1))
      .then(ready_error(1))
      .expect(and {
        s.epoch_violation,
        s.current_epoch == 0,
        s.live_channels == Set(1),
        not(epoch_isolation),
        stale_callback_killed_current_reached,
        realtime_connection_safety,
      })

  // The same tear-down through the stale stream subscription, which `_open()`
  // overwrites without cancelling.
  run staleStreamErrorKillsCurrentChannelTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(dial_bind(2))
      .then(transport_failure(1))
      .then(stream_error(1))
      .expect(and {
        s.epoch_violation,
        s.current_epoch == 0,
        not(epoch_isolation),
        stale_callback_killed_current_reached,
        realtime_connection_safety,
      })

  // A stale subscription's `phx_reply` publishes `joined` for a client that
  // has already been signed out and has no channel at all.
  run staleJoinReplyMarksSignedOutClientConnectedTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(dial_bind(2))
      .then(client_signed_out)
      .then(join_reply(1))
      .expect(and {
        s.joined,
        s.closed,
        s.current_epoch == 0,
        not(epoch_isolation),
        realtime_connection_safety,
      })

  // --- DEFECT 2: single-flight broken across the await -------------------
  // rust_device_presence_client.dart:111 gates on `_channel == null`, but
  // line 132 assigns `_channel` only after `await resolve(config)` (up to 8s).
  run concurrentDialPassesTheSingleFlightGateTwiceTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_from_caller)
      .expect(and {
        s.resolving == Set(1, 2),
        s.current_epoch == 0,
        concurrent_dial_reached,
        not(single_flight_open),
        realtime_connection_safety,
      })

  run concurrentDialLeaksFirstSocketTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(dial_bind(2))
      .expect(and {
        s.live_channels == Set(1, 2),
        s.current_epoch == 2,
        two_live_channels_reached,
        leaked_channel_reached,
        not(single_live_channel),
        realtime_connection_safety,
      })

  // --- DEFECT 3: backoff defeated by re-entry ----------------------------
  // supabase_telemetry_realtime_client.dart:81-83 redials whenever
  // `_channel == null`; line 117 cancels `_reconnectTimer` unconditionally.
  run disconnectSchedulesBackoffTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .expect(and {
        s.timer_pending,
        s.timer_delay == 1,
        s.timer_due == 1,
        s.current_epoch == 0,
        backoff_respected,
        realtime_connection_safety,
      })

  run publishReentryDefeatsBackoffTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .then(dial_from_caller)
      .expect(and {
        s.now == 0,
        not(s.timer_pending),
        s.backoff_violation,
        s.required_gap == 1,
        s.last_dial_at == 0,
        backoff_defeated_reached,
        not(backoff_respected),
        realtime_connection_safety,
      })

  // --- DEFECT 4: no join-handshake timeout -------------------------------
  // `_joined` flips only on `phx_reply`; there is no `onDone`, no `onError`
  // and no timer if the socket opens and the server never replies.
  run connectedButNeverJoinedTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(tick)
      .then(tick)
      .then(tick)
      .expect(and {
        s.current_epoch == 1,
        not(s.joined),
        s.unjoined_ticks == 3,
        not(s.timer_pending),
        s.resolving == Set(),
        connected_never_joined_reached,
        not(join_handshake_bounded),
        realtime_connection_safety,
      })

  // --- DEFECT 5: one failure, two backoff advances -----------------------
  // `_handleDisconnect()` runs from the stream `onError` AND from the
  // `channel.ready` `onError` for the same socket failure.
  run singleDisconnectAdvancesBackoffOnceTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .expect(and {
        s.reconnect_attempt == 1,
        s.failure_advances == 1,
        single_backoff_advance,
        realtime_connection_safety,
      })

  run oneFailureAdvancesBackoffTwiceTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .then(ready_error(1))
      .expect(and {
        s.reconnect_attempt == 2,
        s.failure_advances == 2,
        s.timer_delay == 2,
        double_backoff_advance_reached,
        not(single_backoff_advance),
        realtime_connection_safety,
      })

  // `close()` never resets `_reconnectAttempt`, so sign-out/sign-in resumes
  // at the escalated delay instead of dialling promptly.
  run signOutDoesNotResetBackoffTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .then(client_signed_out)
      .expect(and {
        s.closed,
        s.reconnect_attempt == 1,
        close_resets_backoff,
        realtime_connection_safety,
      })

  run signInResumesAtEscalatedBackoffTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(transport_failure(1))
      .then(stream_error(1))
      .then(client_signed_out)
      .then(client_configured)
      .expect(and {
        not(s.closed),
        s.reconnect_attempt == 1,
        s.escalated_after_close,
        escalated_after_signout_reached,
        not(close_resets_backoff),
        realtime_connection_safety,
      })

  // A sign-out closes only `_channel`; a socket that is live but no longer
  // current is never closed by `_closeChannel()`.
  run signOutLeavesOrphanedSocketOpenTest =
    init
      .then(client_configured)
      .then(dial_from_caller)
      .then(dial_from_caller)
      .then(dial_bind(1))
      .then(dial_bind(2))
      .then(client_signed_out)
      .expect(and {
        s.closed,
        s.current_epoch == 0,
        s.live_channels == Set(1),
        s.ready_pending == Set(1, 2),
        leaked_channel_reached,
        not(single_live_channel),
        realtime_connection_safety,
      })
}
