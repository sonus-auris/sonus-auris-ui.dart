// Bounded model of one epoch-guarded long-lived Sonus Auris realtime client:
// configure -> dial -> bind socket -> join handshake -> transport failure ->
// exponential-backoff redial, with stale per-epoch callbacks still in flight.
//
// This is retained as a faithful transliteration of the PRE-HARDENING Dart,
// defects included. Its counterexamples remain regression fixtures for the bug
// classes that motivated the pure reducers. The shipped reducer refinement is
// modeled by rust_presence_lifecycle.qnt and supabase_realtime_lifecycle.qnt.
//
// Sources:
//   lib/src/services/supabase_telemetry_realtime_client.dart
//   lib/src/services/supabase_device_presence_client.dart
//   lib/src/services/rust_device_presence_client.dart
module realtime_connection {
  type State = {
    now: int,
    configured: bool,
    closed: bool,
    next_epoch: int,
    current_epoch: int,
    resolving: Set[int],
    live_channels: Set[int],
    stream_open: Set[int],
    ready_pending: Set[int],
    failed_epochs: Set[int],
    joined: bool,
    unjoined_ticks: int,
    reconnect_attempt: int,
    timer_pending: bool,
    timer_due: int,
    timer_delay: int,
    last_dial_at: int,
    required_gap: int,
    failure_epoch: int,
    failure_advances: int,
    epoch_violation: bool,
    backoff_violation: bool,
    escalated_after_close: bool,
  }

  // Two connection epochs are enough to express "a callback born in epoch N
  // mutates state owned by epoch N+1", which is the whole class of defect.
  pure val MAX_EPOCH = 2
  pure val EPOCHS: Set[int] = Set(1, 2)

  // `_reconnectAttempt.clamp(0, 6)` shrunk to four exponents; the shape of the
  // sequence (strictly increasing until a ceiling) is what the model checks.
  pure val MAX_ATTEMPT = 3
  pure val MAX_DELAY = 8

  // A single transport failure must advance the exponent by at most one; the
  // counter is capped at two because reaching two already refutes the claim.
  pure val MAX_ADVANCE = 2

  // There is no join-handshake timeout in any of the three clients. The bound
  // turns "connected but never joined" into a finite safety violation.
  pure val MAX_JOIN_WAIT = 2

  pure val MAX_TIME = 10
  pure val NO_EPOCH = 0
  pure val NEVER = -1
  pure val DELAYS: Set[int] = Set(0, 1, 2, 4, 8)

  var s: State

  pure def advance_attempt(attempt: int): int =
    if (attempt < MAX_ATTEMPT) attempt + 1 else MAX_ATTEMPT

  // `final seconds = 1 << _reconnectAttempt.clamp(0, 6)`, capped at
  // `_maxReconnectDelay`. There is no jitter term in any of the three clients.
  pure def backoff_delay(attempt: int): int =
    if (attempt <= 0)
      1
    else
      (if (attempt == 1)
        2
      else
        (if (attempt == 2) 4 else MAX_DELAY))

  pure def bump_advance(count: int): int =
    if (count < MAX_ADVANCE) count + 1 else MAX_ADVANCE

  pure def bump_wait(count: int): int =
    if (count < MAX_JOIN_WAIT + 1) count + 1 else MAX_JOIN_WAIT + 1

  // `_handleDisconnect()` reschedules only when the client is still live.
  pure def reconnect_armed(snapshot: State): bool =
    not(snapshot.closed) and snapshot.configured

  // A callback carrying `epoch` touches state owned by a different epoch.
  pure def is_stale(snapshot: State, epoch: int): bool =
    snapshot.current_epoch != NO_EPOCH and snapshot.current_epoch != epoch

  action init: bool = {
    s' = {
      now: 0,
      configured: false,
      closed: false,
      next_epoch: 1,
      current_epoch: NO_EPOCH,
      resolving: Set(),
      live_channels: Set(),
      stream_open: Set(),
      ready_pending: Set(),
      failed_epochs: Set(),
      joined: false,
      unjoined_ticks: 0,
      reconnect_attempt: 0,
      timer_pending: false,
      timer_due: 0,
      timer_delay: 0,
      last_dial_at: NEVER,
      required_gap: 0,
      failure_epoch: NO_EPOCH,
      failure_advances: 0,
      epoch_violation: false,
      backoff_violation: false,
      escalated_after_close: false,
    }
  }

  // `connect(...)` with a non-empty token and subject, and an unchanged config
  // (so the `if (changed) _closeChannel()` branch is not taken). Note that
  // `_reconnectAttempt` is NOT reset here and was NOT reset by `close()`, so a
  // sign-out/sign-in cycle resumes at the escalated delay.
  action client_configured: bool = all {
    or {
      not(s.configured),
      s.closed,
    },
    s' = {
      ...s,
      configured: true,
      closed: false,
      escalated_after_close: or {
        s.escalated_after_close,
        s.closed and s.reconnect_attempt > 0,
      },
    },
  }

  // `close()`: sets `_closed`, cancels the timer, and calls `_closeChannel()`,
  // which closes ONLY `_channel`. Any socket that is live but no longer current
  // is never closed, and any outstanding `channel.ready` future survives.
  action client_signed_out: bool = all {
    s.configured,
    not(s.closed),
    s' = {
      ...s,
      closed: true,
      joined: false,
      unjoined_ticks: 0,
      current_epoch: NO_EPOCH,
      live_channels: s.live_channels.filter(epoch => epoch != s.current_epoch),
      stream_open: s.stream_open.filter(epoch => epoch != s.current_epoch),
      timer_pending: false,
    },
  }

  // `if (_channel == null) _open()` from `connect()` or `publish()`. The gate
  // reads `_channel`, which `RustDevicePresenceClient._open()` assigns only
  // AFTER `await _endpointResolver.resolve(config)`, so the gate stays open for
  // the whole resolve window. `_open()` also cancels `_reconnectTimer`
  // unconditionally, which is how a steady publish rate defeats the backoff.
  action dial_from_caller: bool = all {
    s.configured,
    not(s.closed),
    s.current_epoch == NO_EPOCH,
    s.next_epoch <= MAX_EPOCH,
    s' = {
      ...s,
      next_epoch: s.next_epoch + 1,
      resolving: s.resolving.union(Set(s.next_epoch)),
      timer_pending: false,
      backoff_violation: or {
        s.backoff_violation,
        s.timer_pending and s.now < s.timer_due,
      },
      required_gap: if (s.timer_pending) s.timer_delay else 0,
      last_dial_at: s.now,
    },
  }

  // `_reconnectTimer = Timer(delay, _open)` firing at its scheduled instant.
  action dial_from_timer: bool = all {
    s.configured,
    not(s.closed),
    s.timer_pending,
    s.now >= s.timer_due,
    s.next_epoch <= MAX_EPOCH,
    s' = {
      ...s,
      next_epoch: s.next_epoch + 1,
      resolving: s.resolving.union(Set(s.next_epoch)),
      timer_pending: false,
      required_gap: s.timer_delay,
      last_dial_at: s.now,
    },
  }

  // `_channel = channel; _subscription = channel.stream.listen(...)`. The old
  // `_channel` is overwritten without `sink.close()`, and the old
  // `_subscription` is overwritten without `cancel()`, so both survive.
  action dial_bind(epoch: int): bool = all {
    s.resolving.contains(epoch),
    not(s.closed),
    s' = {
      ...s,
      resolving: s.resolving.filter(candidate => candidate != epoch),
      current_epoch: epoch,
      live_channels: s.live_channels.union(Set(epoch)),
      stream_open: s.stream_open.union(Set(epoch)),
      ready_pending: s.ready_pending.union(Set(epoch)),
      joined: false,
      unjoined_ticks: 0,
    },
  }

  // `if (_closed || config != _config || _deviceToken.isEmpty) return;` after
  // the await. The socket has not been created yet, so nothing leaks here.
  action dial_cancel(epoch: int): bool = all {
    s.resolving.contains(epoch),
    s.closed,
    s' = {
      ...s,
      resolving: s.resolving.filter(candidate => candidate != epoch),
    },
  }

  // `channel.ready.then((_) {}, ...)` completing normally.
  action ready_ok(epoch: int): bool = all {
    s.ready_pending.contains(epoch),
    not(s.failed_epochs.contains(epoch)),
    s' = {
      ...s,
      ready_pending: s.ready_pending.filter(candidate => candidate != epoch),
    },
  }

  // The socket for `epoch` actually breaks. Both the stream subscription and
  // the `ready` future can observe this, independently.
  action transport_failure(epoch: int): bool = all {
    s.live_channels.contains(epoch),
    not(s.failed_epochs.contains(epoch)),
    s' = { ...s, failed_epochs: s.failed_epochs.union(Set(epoch)) },
  }

  // The UNGUARDED `onError: (_, _) => _handleDisconnect()` on `channel.ready`.
  // `_handleDisconnect()` operates on whatever `_channel` currently is, so a
  // stale epoch's error tears down the current, healthy channel.
  action ready_error(epoch: int): bool = all {
    s.ready_pending.contains(epoch),
    s.failed_epochs.contains(epoch),
    s' = {
      ...s,
      ready_pending: s.ready_pending.filter(candidate => candidate != epoch),
      joined: false,
      unjoined_ticks: 0,
      current_epoch: NO_EPOCH,
      live_channels: s.live_channels.filter(candidate =>
        candidate != s.current_epoch
      ),
      stream_open: s.stream_open.filter(candidate =>
        candidate != s.current_epoch
      ),
      reconnect_attempt: if (reconnect_armed(s))
        advance_attempt(s.reconnect_attempt)
      else
        s.reconnect_attempt,
      timer_pending: if (reconnect_armed(s)) true else s.timer_pending,
      timer_due: if (reconnect_armed(s))
        s.now + backoff_delay(s.reconnect_attempt)
      else
        s.timer_due,
      timer_delay: if (reconnect_armed(s))
        backoff_delay(s.reconnect_attempt)
      else
        s.timer_delay,
      failure_epoch: epoch,
      failure_advances: if (not(reconnect_armed(s)))
        s.failure_advances
      else
        (if (s.failure_epoch == epoch) bump_advance(s.failure_advances) else 1),
      epoch_violation: s.epoch_violation or is_stale(s, epoch),
    },
  }

  // `onError: (error, stackTrace) => _handleDisconnect()` on the stream. The
  // subscription belonging to a superseded epoch was never cancelled, so this
  // is reachable for a stale epoch too.
  action stream_error(epoch: int): bool = all {
    s.stream_open.contains(epoch),
    s.failed_epochs.contains(epoch),
    s' = {
      ...s,
      stream_open: s.stream_open
        .filter(candidate => candidate != epoch)
        .filter(candidate => candidate != s.current_epoch),
      joined: false,
      unjoined_ticks: 0,
      current_epoch: NO_EPOCH,
      live_channels: s.live_channels.filter(candidate =>
        candidate != s.current_epoch
      ),
      reconnect_attempt: if (reconnect_armed(s))
        advance_attempt(s.reconnect_attempt)
      else
        s.reconnect_attempt,
      timer_pending: if (reconnect_armed(s)) true else s.timer_pending,
      timer_due: if (reconnect_armed(s))
        s.now + backoff_delay(s.reconnect_attempt)
      else
        s.timer_due,
      timer_delay: if (reconnect_armed(s))
        backoff_delay(s.reconnect_attempt)
      else
        s.timer_delay,
      failure_epoch: epoch,
      failure_advances: if (not(reconnect_armed(s)))
        s.failure_advances
      else
        (if (s.failure_epoch == epoch) bump_advance(s.failure_advances) else 1),
      epoch_violation: s.epoch_violation or is_stale(s, epoch),
    },
  }

  // `if (event == 'phx_reply' && payload['status'] == 'ok') { _joined = true; }`
  // The handler is a closure over `this`, not over the channel, and the stale
  // subscription is still attached, so a superseded socket can publish `joined`.
  action join_reply(epoch: int): bool = all {
    s.stream_open.contains(epoch),
    not(s.failed_epochs.contains(epoch)),
    s' = {
      ...s,
      joined: true,
      unjoined_ticks: 0,
      reconnect_attempt: 0,
      failure_epoch: NO_EPOCH,
      failure_advances: 0,
      epoch_violation: s.epoch_violation or is_stale(s, epoch),
    },
  }

  // Logical time. `unjoined_ticks` counts how long a bound socket has waited
  // for `phx_reply` with no timeout, no `onDone`, and no `onError` pending.
  action tick: bool = all {
    s.now < MAX_TIME,
    s' = {
      ...s,
      now: s.now + 1,
      unjoined_ticks: if (s.current_epoch != NO_EPOCH and not(s.joined))
        bump_wait(s.unjoined_ticks)
      else
        0,
    },
  }

  action idle: bool = s' = s

  action step: bool = {
    nondet epoch = EPOCHS.oneOf()
    any {
      client_configured,
      client_signed_out,
      dial_from_caller,
      dial_from_timer,
      dial_bind(epoch),
      dial_cancel(epoch),
      ready_ok(epoch),
      transport_failure(epoch),
      ready_error(epoch),
      stream_error(epoch),
      join_reply(epoch),
      tick,
      idle,
    }
  }

  // ---------------------------------------------------------------------------
  // Derived views
  // ---------------------------------------------------------------------------

  // Sockets that were opened and are neither closed nor the current channel.
  val leaked_channels =
    s.live_channels.filter(epoch => epoch != s.current_epoch)

  val dials_in_flight = s.resolving.size()

  // ---------------------------------------------------------------------------
  // Structural invariants (expected to HOLD)
  // ---------------------------------------------------------------------------

  val domain_bounds = and {
    s.now >= 0,
    s.now <= MAX_TIME,
    s.next_epoch >= 1,
    s.next_epoch <= MAX_EPOCH + 1,
    s.current_epoch >= NO_EPOCH,
    s.current_epoch <= MAX_EPOCH,
    s.current_epoch == NO_EPOCH or s.current_epoch < s.next_epoch,
    s.resolving.forall(epoch => EPOCHS.contains(epoch)),
    s.live_channels.forall(epoch => EPOCHS.contains(epoch)),
    s.stream_open.forall(epoch => EPOCHS.contains(epoch)),
    s.ready_pending.forall(epoch => EPOCHS.contains(epoch)),
    s.failed_epochs.forall(epoch => EPOCHS.contains(epoch)),
    s.resolving.forall(epoch => not(s.live_channels.contains(epoch))),
    s.stream_open.forall(epoch => s.live_channels.contains(epoch)),
    s.reconnect_attempt >= 0,
    s.reconnect_attempt <= MAX_ATTEMPT,
    s.failure_advances >= 0,
    s.failure_advances <= MAX_ADVANCE,
    s.unjoined_ticks >= 0,
    s.unjoined_ticks <= MAX_JOIN_WAIT + 1,
    DELAYS.contains(s.timer_delay),
    s.timer_due >= 0,
    s.timer_due <= MAX_TIME + MAX_DELAY,
    s.last_dial_at >= NEVER,
    s.last_dial_at <= MAX_TIME,
    s.required_gap >= 0,
    s.required_gap <= MAX_DELAY,
    s.failure_epoch >= NO_EPOCH,
    s.failure_epoch <= MAX_EPOCH,
    s.timer_pending.implies(s.configured),
    s.closed.implies(s.current_epoch == NO_EPOCH),
    (s.current_epoch != NO_EPOCH).implies(
      s.live_channels.contains(s.current_epoch)
    ),
  }

  // The regression guard: everything the shipped implementation already gets
  // right. Listed first in fm.toml and expected to pass.
  val realtime_connection_safety = and {
    domain_bounds,
    // The dial allocator never reuses an epoch: every socket the model can
    // reason about carries a strictly monotone identity.
    s.resolving.forall(epoch => epoch < s.next_epoch),
    s.live_channels.forall(epoch => epoch < s.next_epoch),
    s.ready_pending.forall(epoch => epoch < s.next_epoch),
    s.stream_open.forall(epoch => epoch < s.next_epoch),
    // A socket is never bound while a dial for the same epoch is still awaiting
    // endpoint resolution.
    s.resolving.forall(epoch => not(s.live_channels.contains(epoch))),
    // Backoff never exceeds the documented ceiling.
    s.reconnect_attempt <= MAX_ATTEMPT,
    s.timer_delay <= MAX_DELAY,
  }

  // ---------------------------------------------------------------------------
  // Defect invariants (each expected to produce a COUNTEREXAMPLE)
  // ---------------------------------------------------------------------------

  // DEFECT 1 - orphaned `channel.ready` future and orphaned stream subscription.
  // supabase_device_presence_client.dart:161-166
  // supabase_telemetry_realtime_client.dart:131-136
  // rust_device_presence_client.dart:156 (the onError branch, unguarded)
  val epoch_isolation = and {
    not(s.epoch_violation),
    s.joined.implies(s.current_epoch != NO_EPOCH),
  }

  // DEFECT 2 - single-flight broken across the await in
  // rust_device_presence_client.dart:125-139.
  val single_live_channel = and {
    s.live_channels.size() <= 1,
    s.live_channels.forall(epoch => epoch == s.current_epoch),
  }

  val single_flight_open = and {
    s.resolving.size() <= 1,
    s.resolving.size() == 0 or s.current_epoch == NO_EPOCH,
  }

  // DEFECT 3 - backoff defeated by re-entry:
  // supabase_telemetry_realtime_client.dart:81-83 dials whenever
  // `_channel == null`, and line 117 cancels the pending reconnect timer.
  val backoff_respected = not(s.backoff_violation)

  // DEFECT 4 - no join-handshake timeout. `_joined` flips only on `phx_reply`;
  // there is no `onDone`, no `onError`, and no timer on that path.
  val join_handshake_bounded = s.unjoined_ticks <= MAX_JOIN_WAIT

  // DEFECT 5 - one transport failure advancing the exponent twice
  // (stream `onError` AND `ready` `onError`), and `close()` never resetting
  // `_reconnectAttempt` (supabase_telemetry_realtime_client.dart:251-261).
  val single_backoff_advance = s.failure_advances <= 1

  val close_resets_backoff = not(s.escalated_after_close)

  // ---------------------------------------------------------------------------
  // Liveness (needs `quint verify --temporal`)
  // ---------------------------------------------------------------------------

  // From any state with a configured, non-closed client, the system eventually
  // reaches `joined`. Refuted by the missing join-handshake timeout.
  temporal eventually_joined = always(
    (s.configured and not(s.closed)).implies(eventually(s.joined))
  )

  // Every socket that is opened is eventually closed or becomes the current one.
  temporal no_permanently_leaked_channel = always(
    (leaked_channels.size() > 0).implies(eventually(leaked_channels.size() == 0))
  )

  // ---------------------------------------------------------------------------
  // Witnesses
  // ---------------------------------------------------------------------------

  val joined_reached = s.joined
  val backoff_escalated_reached = s.reconnect_attempt >= 2
  val stale_callback_killed_current_reached = s.epoch_violation
  val two_live_channels_reached = s.live_channels.size() >= 2
  val leaked_channel_reached = leaked_channels.size() >= 1
  val concurrent_dial_reached = s.resolving.size() >= 2
  val backoff_defeated_reached = s.backoff_violation
  val connected_never_joined_reached = and {
    s.current_epoch != NO_EPOCH,
    not(s.joined),
    s.unjoined_ticks > MAX_JOIN_WAIT,
  }
  val double_backoff_advance_reached = s.failure_advances >= 2
  val escalated_after_signout_reached = s.escalated_after_close
}
