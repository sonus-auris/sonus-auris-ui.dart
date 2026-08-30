# Async state-machine models

Two product-owned executable specifications for the Sonus Auris client's
long-lived asynchronous state machines. They follow the same conventions as
`segment_lifecycle.qnt` (one `var s: State`, flat int-encoded enums as
`pure val`, `pure def` helpers, `action`s guarded by `all { ... }`, a `step`
that is `any { ... }`, safety properties as `val`, witnesses as `val`) and are
discovered through their own manifests, `realtime_connection.fm.toml` and
`capture_resume.fm.toml`.

| Artefact | Module | Manifest |
| --- | --- | --- |
| `realtime_connection.qnt` | `realtime_connection` | `realtime_connection.fm.toml` |
| `realtime_connection_test.qnt` | `realtime_connection_test` | — |
| `capture_resume.qnt` | `capture_resume` | `capture_resume.fm.toml` |
| `capture_resume_test.qnt` | `capture_resume_test` | — |

Every named invariant and witness in both models is subject to the rule in
[`VACUITY.md`](VACUITY.md): an invariant needs a witness or a negation test,
and a witness that is never reached fails the run.

## Verification status

**Nothing in this directory's async models has been typechecked, run, tested or
verified yet.** They were written without a working `quint` installation, from
the syntax exercised by `segment_lifecycle.qnt` alone. Treat every claim below
as *intended* behaviour of the models until the commands in this section have
been run green. The most likely first failures are the `temporal` definitions
(no existing model in this repo uses temporal operators) and any record update
that fails to cover a field.

```bash
QUINT_PACKAGE='@informalsystems/quint@0.32.0'

# 1. Typecheck (do this first, and fix everything it reports)
npx --yes --package="$QUINT_PACKAGE" quint typecheck formal/realtime_connection.qnt
npx --yes --package="$QUINT_PACKAGE" quint typecheck formal/realtime_connection_test.qnt
npx --yes --package="$QUINT_PACKAGE" quint typecheck formal/capture_resume.qnt
npx --yes --package="$QUINT_PACKAGE" quint typecheck formal/capture_resume_test.qnt

# 2. Named deterministic traces
npx --yes --package="$QUINT_PACKAGE" quint test \
  formal/realtime_connection_test.qnt \
  --main=realtime_connection_test \
  --match='.*Test$'
npx --yes --package="$QUINT_PACKAGE" quint test \
  formal/capture_resume_test.qnt \
  --main=capture_resume_test \
  --match='.*Test$'

# 3. Randomized exploration + witness coverage (structural invariant only)
npx --yes --package="$QUINT_PACKAGE" quint run \
  formal/realtime_connection.qnt \
  --main=realtime_connection \
  --max-samples=10000 \
  --max-steps=30 \
  --invariant=realtime_connection_safety \
  --witnesses \
    joined_reached \
    backoff_escalated_reached \
    stale_callback_killed_current_reached \
    two_live_channels_reached \
    leaked_channel_reached \
    concurrent_dial_reached \
    backoff_defeated_reached \
    connected_never_joined_reached \
    double_backoff_advance_reached \
    escalated_after_signout_reached

npx --yes --package="$QUINT_PACKAGE" quint run \
  formal/capture_resume.qnt \
  --main=capture_resume \
  --max-samples=10000 \
  --max-steps=30 \
  --invariant=capture_resume_safety \
  --witnesses \
    resume_emitted_reached \
    capture_error_resume_reached \
    interruption_resume_reached \
    stall_resume_reached \
    healthy_auto_restart_reached \
    seamless_interruption_reached \
    request_survives_interruption_reached \
    dead_resume_latch_reached \
    rate_limited_latch_reached \
    swallowed_restart_failure_reached \
    interruption_never_ends_reached \
    watchdog_stalled_reached

# 4. Bounded exhaustive check of the structural invariant (expected to PASS)
npx --yes --package="$QUINT_PACKAGE" quint verify \
  formal/realtime_connection.qnt \
  --main=realtime_connection \
  --max-steps=12 \
  --invariant=realtime_connection_safety
npx --yes --package="$QUINT_PACKAGE" quint verify \
  formal/capture_resume.qnt \
  --main=capture_resume \
  --max-steps=12 \
  --invariant=capture_resume_safety

# 5. Defect invariants (each expected to FAIL with a counterexample)
for INV in epoch_isolation single_live_channel single_flight_open \
           backoff_respected join_handshake_bounded \
           single_backoff_advance close_resets_backoff; do
  npx --yes --package="$QUINT_PACKAGE" quint verify \
    formal/realtime_connection.qnt \
    --main=realtime_connection \
    --max-steps=12 \
    --invariant="$INV" \
    --out-itf="formal/traces/realtime_connection.$INV.itf.json"
done

for INV in watchdog_makes_progress resume_latch_has_an_owner \
           recording_intent_is_live interruption_is_bounded \
           rate_limit_defers_rather_than_absorbs \
           no_request_survives_into_interruption; do
  npx --yes --package="$QUINT_PACKAGE" quint verify \
    formal/capture_resume.qnt \
    --main=capture_resume \
    --max-steps=12 \
    --invariant="$INV" \
    --out-itf="formal/traces/capture_resume.$INV.itf.json"
done

# 6. Liveness (temporal). Needs Apalache and Java 17+.
npx --yes --package="$QUINT_PACKAGE" quint verify \
  formal/realtime_connection.qnt \
  --main=realtime_connection \
  --max-steps=12 \
  --temporal=eventually_joined
npx --yes --package="$QUINT_PACKAGE" quint verify \
  formal/realtime_connection.qnt \
  --main=realtime_connection \
  --max-steps=12 \
  --temporal=no_permanently_leaked_channel
npx --yes --package="$QUINT_PACKAGE" quint verify \
  formal/capture_resume.qnt \
  --main=capture_resume \
  --max-steps=12 \
  --temporal=capture_eventually_recovers
npx --yes --package="$QUINT_PACKAGE" quint verify \
  formal/capture_resume.qnt \
  --main=capture_resume \
  --max-steps=12 \
  --temporal=resume_latch_eventually_clears
npx --yes --package="$QUINT_PACKAGE" quint verify \
  formal/capture_resume.qnt \
  --main=capture_resume \
  --max-steps=12 \
  --temporal=interruption_eventually_ends
```

### Expected-failure convention

The models in this historical expected-failure section are **faithful
transliterations of the pre-hardening Dart, defects included**. They remain as
counterexample regression fixtures. Current shipped connection safety is
modeled separately by `rust_presence_lifecycle.qnt` and
`supabase_realtime_lifecycle.qnt`; their invariants are expected to pass.
For the historical models, the useful output is a counterexample, not a green
tick.
Each manifest therefore splits its properties into two lists:

- `invariants` — expected to **pass**. This is the regression guard: everything
  the implementation already gets right.
- `defect_invariants` — expected to **fail** with a counterexample. When one of
  these starts passing, the corresponding fix has landed; promote it into
  `invariants` and move the matching entry from `remaining_claims` into
  `implemented_claims`.

A `defect_invariants` entry that unexpectedly passes is *not* a success until
someone has confirmed the fix; it may equally mean a guard was tightened so far
that the defective trace is no longer reachable in the model.

---

# Model 1 — `realtime_connection.qnt`

One epoch-guarded, long-lived realtime client connection:

```text
unconfigured
  -> configured
  -> dial (allocate epoch N)          <- caller-gated, or backoff timer
  -> resolve endpoint (await window)  <- RustDevicePresenceClient only
  -> bind socket (assign _channel)
  -> phx_reply / ready / stream callbacks
  -> transport failure
  -> _handleDisconnect -> 1<<attempt backoff -> dial (epoch N+1)
```

Every socket carries a monotone **epoch**. The single organising question is
whether a callback created in epoch N is allowed to mutate state that epoch N+1
now owns. In all three pre-hardening clients the answer was yes; the current
generation-scoped reducers make those events stutter.

## State space (10 lines)

1. `now` — logical time, 0..10, one tick per second of the backoff sequence.
2. `configured` / `closed` — the `_config != null && creds non-empty` and
   `_closed` flags; `close()` sets `closed` without resetting the exponent.
3. `next_epoch` / `current_epoch` — the monotone dial allocator and the epoch
   that owns `_channel` (`0` means `_channel == null`).
4. `resolving` — epochs sitting inside `await _endpointResolver.resolve(config)`,
   i.e. past the single-flight gate but before `_channel` is assigned.
5. `live_channels` / `stream_open` / `ready_pending` — per-epoch sockets that are
   open, subscriptions that are still attached, and `channel.ready` futures that
   are still outstanding. Anything in `live_channels` that is not
   `current_epoch` is a leaked socket.
6. `failed_epochs` — sockets whose transport has actually broken; both the
   stream `onError` and the `ready` `onError` can observe one such failure.
7. `joined` / `unjoined_ticks` — `_joined`, plus how long a bound socket has
   waited for `phx_reply` with nothing watching it.
8. `reconnect_attempt` / `timer_pending` / `timer_due` / `timer_delay` — the
   `1 << attempt` schedule and the single `_reconnectTimer`.
9. `last_dial_at` / `required_gap` — the previous dial and the delay that should
   have separated it from this one.
10. `failure_epoch` / `failure_advances` / `epoch_violation` /
    `backoff_violation` / `escalated_after_close` — ghost variables recording
    which failure the current backoff advance is attributed to, and whether a
    defect has already been committed in this trace.

Bounds: **2 epochs**, **4 backoff exponents** (delays 1, 2, 4, 8), a **2-tick**
join-handshake budget, **2** attributed backoff advances per failure, logical
time through **10**. Apalache runs at `max_steps = 12`.

## Source correspondence

| Model concept | Dart implementation |
| --- | --- |
| `client_configured` | `supabase_telemetry_realtime_client.dart:45-72`, `supabase_device_presence_client.dart:99-128`, `rust_device_presence_client.dart:98-112` |
| `client_signed_out` | `supabase_telemetry_realtime_client.dart:89-93` + `:251-261`, `supabase_device_presence_client.dart:130-133` + `:295-308`, `rust_device_presence_client.dart:114-117` + `:217-228` |
| `dial_from_caller` (the `_channel == null` gate) | `supabase_telemetry_realtime_client.dart:69-71` and `:81-83`, `supabase_device_presence_client.dart:127`, `rust_device_presence_client.dart:111` |
| `dial_from_timer` | `supabase_telemetry_realtime_client.dart:248`, `supabase_device_presence_client.dart:292`, `rust_device_presence_client.dart:214` |
| `_open()` cancelling the pending reconnect timer | `supabase_telemetry_realtime_client.dart:117`, `supabase_device_presence_client.dart:149`, `rust_device_presence_client.dart:128` |
| `resolving` (the await window) | `rust_device_presence_client.dart:130` (`await _endpointResolver.resolve(config)`) |
| post-await re-validation | `rust_device_presence_client.dart:131` |
| `dial_bind` (assigning `_channel`, `_subscription`) | `supabase_telemetry_realtime_client.dart:119-126`, `supabase_device_presence_client.dart:151-160`, `rust_device_presence_client.dart:132-139` |
| `ready_pending` / `ready_ok` / `ready_error` | `supabase_telemetry_realtime_client.dart:131-136`, `supabase_device_presence_client.dart:161-166`, `rust_device_presence_client.dart:140-157` |
| `stream_error` | `supabase_telemetry_realtime_client.dart:123`, `supabase_device_presence_client.dart:157`, `rust_device_presence_client.dart:136` |
| `join_reply` | `supabase_telemetry_realtime_client.dart:165-170`, `supabase_device_presence_client.dart:195-205`, `rust_device_presence_client.dart:169-173` |
| `_handleDisconnect` effect + backoff schedule | `supabase_telemetry_realtime_client.dart:230-249`, `supabase_device_presence_client.dart:282-293`, `rust_device_presence_client.dart:204-215` |
| `unjoined_ticks` (absence of any handshake timeout) | `supabase_telemetry_realtime_client.dart:112-152` — no timer, no `onDone` path |
| `realtimeUri` / endpoint policy (assumed correct, not modelled) | `supabase_telemetry_realtime_client.dart:95-110`, `rust_device_presence_client.dart:67-96` |

## Invariants

### Expected to hold

**`domain_bounds`** — structural well-formedness: logical time, epoch ids and
counters stay inside their declared bounds; every epoch mentioned anywhere is a
real allocated epoch; a resolving epoch is never simultaneously a live socket;
every open subscription belongs to a live socket; the current epoch always has a
live socket; a closed client has no current channel; a pending reconnect timer
implies a configured client.

**`realtime_connection_safety`** — `domain_bounds` plus the four things the
pre-hardening clients already got right: the dial allocator never reused an epoch id;
a socket is never bound while a dial for the same epoch is still resolving; the
backoff exponent never exceeds its documented ceiling; the scheduled delay never
exceeds `_maxReconnectDelay`. This is the CI regression guard.

### Expected to fail (defect invariants)

**`epoch_isolation`** — *no callback originating in connection epoch N may
mutate state owned by epoch N+1*, and `joined` implies there is a current
channel. This is the core property of the model.

> Catches: the **orphaned `channel.ready` future**. `unawaited(channel.ready
> .then(..., onError: (_, _) => _handleDisconnect()))` at
> `supabase_device_presence_client.dart:161-166`,
> `supabase_telemetry_realtime_client.dart:131-136` and the **unguarded
> `onError` branch** of `rust_device_presence_client.dart:156` closes over
> `this`, not over `channel`. `_handleDisconnect()` then operates on whatever
> `_channel` currently is, so epoch 1's error tears down epoch 2's healthy
> socket. Trace: `staleReadyErrorKillsCurrentChannelTest`.
>
> Note that `rust_device_presence_client.dart:142` *does* guard the success
> branch (`if (_channel != channel || _closed) return;`) — the same guard is
> simply missing from the failure branch three lines later.
>
> Also catches the **orphaned stream subscription**: `_open()` assigns
> `_subscription = channel.stream.listen(...)` without cancelling the previous
> subscription, so a superseded socket's `onError` still reaches
> `_handleDisconnect()` (`staleStreamErrorKillsCurrentChannelTest`) and its
> `phx_reply` still sets `_joined = true` — even for a client that has already
> been signed out and has no channel at all
> (`staleJoinReplyMarksSignedOutClientConnectedTest`).

**`single_live_channel`** — *at most one live channel per client, and every
opened channel is either the current one or has been closed.*

**`single_flight_open`** — at most one dial is in flight, and no dial is in
flight while a channel is already bound.

> Together these catch the **broken single-flight across an await**.
> `RustDevicePresenceClient.connect()` gates on `_channel == null`
> (`rust_device_presence_client.dart:111`) but `_open()` assigns `_channel` only
> *after* `await _endpointResolver.resolve(config)`
> (`:130` then `:132`), a window of up to eight seconds. Two `connect()` calls
> inside that window both pass the gate and both open a socket; the second
> assignment overwrites `_channel` without closing the first, so the first
> socket is leaked — still connected, still delivering messages into
> `_handleMessage`, and never closed by `_closeChannel()`. Traces:
> `concurrentDialPassesTheSingleFlightGateTwiceTest`,
> `concurrentDialLeaksFirstSocketTest`, `signOutLeavesOrphanedSocketOpenTest`.

**`backoff_respected`** — *between two dial attempts at least the scheduled
backoff delay elapses.*

> Catches the **backoff defeated by re-entry**. `publish()` calls `_open()`
> whenever `_channel == null && !_closed`
> (`supabase_telemetry_realtime_client.dart:81-83`), and `_open()`
> unconditionally cancels `_reconnectTimer` (`:117`). `_handleDisconnect()` has
> just set `_channel = null`, so under any steady telemetry rate the next
> `publish()` cancels the pending timer and redials immediately. The
> exponential schedule at `:241-248` is computed, scheduled, and then thrown
> away every time — it is unreachable in practice, which is exactly the
> behaviour an unavailable endpoint must not provoke. Traces:
> `disconnectSchedulesBackoffTest` then `publishReentryDefeatsBackoffTest`.

**`join_handshake_bounded`** — a bound socket never waits more than
`MAX_JOIN_WAIT` ticks for `phx_reply`.

> Catches the **missing join-handshake timeout**. `_joined` flips only inside
> `_handleMessage` on a successful `phx_reply`
> (`supabase_telemetry_realtime_client.dart:165-170`). If the socket opens but
> the server never replies there is no `onDone`, no `onError`, and no timer
> anywhere on that path, so the client sits connected-but-never-joined forever,
> queueing telemetry into `_pending` and reporting `isConnected == false` with
> nothing scheduled to change it. Trace: `connectedButNeverJoinedTest`.
>
> This is the safety surrogate. The property is really a liveness one — see
> `eventually_joined` below.

**`single_backoff_advance`** — *one transport failure advances the backoff
exponent by at most one.*

**`close_resets_backoff`** — a sign-out/sign-in cycle does not resume at an
escalated delay.

> Together these catch the **no-jitter / never-reset attempt counter** defects.
> `_handleDisconnect()` can fire twice for a single socket failure — once from
> the stream `onError` and once from the `channel.ready` `onError` — and each
> call does `_reconnectAttempt += 1`, so one failure doubles the next delay
> (`oneFailureAdvancesBackoffTwiceTest`). Separately, `close()` calls
> `_closeChannel()` (`supabase_telemetry_realtime_client.dart:251-261`) which
> never touches `_reconnectAttempt`, so signing out and back in resumes at the
> escalated delay instead of dialling promptly
> (`signOutDoesNotResetBackoffTest`, `signInResumesAtEscalatedBackoffTest`).
> There is no jitter term anywhere in the schedule, so every device that lost
> the same server redials in lockstep; the model records the schedule shape but
> does not model a fleet, so jitter is documented as a `remaining_claim` rather
> than checked.

## Liveness

**`eventually_joined`** — *from any state with a configured, non-closed client,
the system eventually reaches `joined`.*

This is the honest form of the missing-handshake-timeout defect and it **cannot
be expressed as a state invariant**; it needs a temporal (lasso) check:

```bash
npx --yes --package='@informalsystems/quint@0.32.0' quint verify \
  formal/realtime_connection.qnt \
  --main=realtime_connection \
  --max-steps=12 \
  --temporal=eventually_joined
```

The expected counterexample is a lasso whose loop is `dial_bind` followed by
`tick` forever: a socket is bound, `phx_reply` never arrives, and no action in
the whole module is enabled to change that.

**`no_permanently_leaked_channel`** — every socket that is opened is eventually
closed or becomes the current one. The counterexample is the concurrent-dial
trace: nothing in any of the three clients can ever close a socket that is no
longer `_channel`.

Both temporal checks assume weak fairness on `dial_from_timer` and `join_reply`,
which is **not yet expressed in the module**. Without a fairness constraint the
checker may report a trivial stuttering counterexample instead of the intended
one; treat the first temporal run as an experiment, and add fairness before
reading anything into the result.

## Witnesses

| Witness | Meaning |
| --- | --- |
| `joined_reached` | the happy path is reachable at all |
| `backoff_escalated_reached` | the exponent actually climbs |
| `stale_callback_killed_current_reached` | a stale epoch mutated the current epoch |
| `two_live_channels_reached` | two sockets open on one client |
| `leaked_channel_reached` | a socket that is open, not current, and unreachable |
| `concurrent_dial_reached` | two dials past the single-flight gate together |
| `backoff_defeated_reached` | a redial earlier than the scheduled delay |
| `connected_never_joined_reached` | bound socket, no `phx_reply`, nothing pending |
| `double_backoff_advance_reached` | one failure, two exponent increments |
| `escalated_after_signout_reached` | sign-in resuming at an escalated delay |

---

# Model 2 — `capture_resume.qnt`

`CaptureResumeCoordinator` is pure and clock-injected, so it transliterates
almost line for line. The model adds the two collaborators that decide whether
its output ever turns into a real restart: `SegmentRecorder` (the 1s watchdog
timer, the interruption listener, chunk liveness) and `AppController` (the
consumer that may drop, rate-limit, or fail the restart).

```text
start(now) -> chunks flowing
   |                      \-- notifyChunk clears the latch
   |-- onInterruptionBegin -> [watchdog stands down] -> onInterruptionEnd
   |                                                      -> grace window
   |-- onCaptureError -----------------------------------\
   |-- tick: grace expired without resume ---------------|-> _emit -> latch
   |-- tick: silent for stallThreshold ------------------/       |
                                                                 v
                                        AppController._handleAutoResume
                                          -> drop / rate-limit / restart
                                                                 |
                                        restartRecording = stop(); start()
```

## State space (10 lines)

1. `now` — logical time, 0..12, one tick per period of the 1s `_resumeWatchdog`.
2. `intend_recording` — `AppController._intendRecording`: the user still wants
   to be recording, independently of whether capture is actually alive.
3. `recording` / `resume_pending` / `interruption_active` — the coordinator's
   three booleans, verbatim.
4. `last_chunk_at` / `resume_deadline` — `_lastChunkAt` and `_resumeDeadline`,
   with `-1` standing for `null`.
5. `emitted_count` / `last_reason` — the `resumeRequests` stream, projected to a
   bounded count and the most recent reason code.
6. `request_inflight` — a request that has been delivered to the controller but
   not yet acted on; the handoff at `app_controller.dart:786-791`.
7. `consumer_stage` / `auto_resuming` — `IDLE` / `STOPPING` / `STARTING`, the
   two phases of `restartRecording`, plus `_autoResuming`.
8. `recent_resumes` / `rate_limited` — the `_recentAutoResumes` window and
   whether the suppression branch has fired.
9. `guard_armed` / `stream_alive` / `restart_failed` — whether the watchdog
   timer is still running, whether audio is actually flowing, and whether a
   swallowed `restartRecording` failure has happened.
10. `stalled_ticks` / `interrupted_ticks` — ghost counters for the two
    non-absorption bounds.

Bounds: `stallThreshold` = **3 ticks** (six 1s ticks compressed, preserving
`grace < threshold`), `postInterruptionGrace` = **2 ticks**, `MAX_STALL` = **5**,
`MAX_INTERRUPT` = **3**, `MAX_AUTO_RESUMES` = **1**, at most **3** emitted
requests, logical time through **12**. Apalache runs at `max_steps = 12`.

## Source correspondence

| Model concept | Dart implementation |
| --- | --- |
| `recording`, `resume_pending`, `interruption_active`, `last_chunk_at`, `resume_deadline` | `capture_resume_coordinator.dart:43-47` |
| `user_starts_recording` | `capture_resume_coordinator.dart:57-63` via `segment_recorder.dart:646-670` (`_startResumeGuard`) |
| `user_stops_recording` | `capture_resume_coordinator.dart:66-72` via `segment_recorder.dart:671-678` (`_stopResumeGuard`), called at `segment_recorder.dart:546` |
| `capture_chunk` | `capture_resume_coordinator.dart:75-82`, called from `segment_recorder.dart:756` |
| `capture_error_emits`, `capture_error_suppressed` | `capture_resume_coordinator.dart:106-111`, called from `segment_recorder.dart:273`, `:351`, `:400` |
| `interruption_begin` | `capture_resume_coordinator.dart:86-91`, from `segment_recorder.dart:659` |
| `interruption_end_arms_grace`, `interruption_end_while_latched` | `capture_resume_coordinator.dart:96-102`, from `segment_recorder.dart:661` |
| `tick_*` (seven branches) | `capture_resume_coordinator.dart:117-144`; the watchdog itself is `segment_recorder.dart:666-670` |
| `_emit` effect (`resume_pending`, cleared deadline, stream add) | `capture_resume_coordinator.dart:146-150` |
| `request_inflight` | `app_controller.dart:786-791` |
| `consumer_drops_request` | `app_controller.dart:3469` |
| `consumer_rate_limited`, `rate_limited` | `app_controller.dart:3476-3486`, bound `app_controller.dart:597` |
| `consumer_begins_restart`, `recent_resumes` | `app_controller.dart:3473-3475`, `:3487-3489` |
| `restart_stop_disarms_guard` | `app_controller.dart:3452-3462` (`restartRecording`) -> `segment_recorder.dart:546` |
| `restart_stop_early_returns` | `segment_recorder.dart:537-539` (`if ((!_running && _writer == null) \|\| _stopping) return;`) |
| `restart_start_succeeds` | `segment_recorder.dart:296` (`await _startResumeGuard()`) |
| `restart_start_fails` | `app_controller.dart:3490-3494` (the swallowed `catch`) |
| `plugin_self_resume` | the behaviour `postInterruptionGrace` exists to wait for — `capture_resume_coordinator.dart:36-39` |

## Invariants

### Expected to hold

**`domain_bounds`** — counters and enums inside their declared ranges; an
interruption implies recording; a non-recording coordinator has no latch, no
interruption, no last-chunk timestamp and no deadline; `_autoResuming` moves in
lockstep with the restart stage; a non-`NONE` reason implies at least one emit.

**`capture_resume_safety`** — `domain_bounds` plus what the policy already gets
right:

1. a latched resume request can never re-arm the post-interruption grace window
   (`onInterruptionEnd` checks `_resumePending` before setting `_resumeDeadline`);
2. the watchdog never **emits** while an interruption is in progress — the audio
   session belongs to the call or alarm and a restart there would only fail;
3. a deliberate `stop()` is never treated as something to recover from;
4. one latch produces at most one request: while `_resumePending` is set,
   `onCaptureError` and every emitting `tick` branch are suppressed.

#### Conjunct 2: which property, and why it moved

Conjunct 2 used to be encoded as

```
s.interruption_active.implies(not(s.request_inflight) or s.resume_pending)
```

which is a statement about an **outstanding request**, not about an **emit**.
The two come apart, and the encoded one is false. It is refutable at **depth
6**:

```
user_starts_recording   now=0, last_chunk_at=0
tick_quiet              now=1
tick_quiet              now=2
tick_stall_detected     now=3; emits; request_inflight = true
capture_chunk           clears resume_pending, NOT request_inflight
interruption_begin      interruption_active = true
```

Final state: `interruption_active ∧ request_inflight ∧ ¬resume_pending`.

Both facts are true of the shipped code, so both are now stated, separately:

- **Conjunct 2 is now `not(s.emitted_while_interrupted)`**, a ghost set by every
  emitting action that runs while `_interruptionActive` holds. This says what
  the prose says. It is **honestly structural**: every emitting `tick` branch
  sits behind `not(watchdog_stands_down(s))` — the early return at
  `capture_resume_coordinator.dart:118` — and `onCaptureError` needs a live
  stream, which `interruption_begin` kills and nothing restores while the
  interruption holds. The guard is the proof, and the model records the
  negation test that would refute it (drop the guard from
  `tick_stall_detected`; refuted at depth 5).
- **`no_request_survives_into_interruption`** is the original expression, moved
  verbatim into the defect invariants with the trace above. It is a real
  finding: `_interruptionActive` gates future `tick` work but does not withdraw
  the request the consumer is already holding, so `_handleResumeRequest` can
  call `restartRecording` while the audio session belongs to the call or alarm
  — precisely the restart the early return exists to avoid. Witness:
  `request_survives_interruption_reached`.

The judgement call: the prose was the specification, so the prose keeps the
must-pass slot and the encoding that contradicted it becomes a named defect
rather than being deleted or weakened.

### Expected to fail (defect invariants)

**`watchdog_makes_progress`** — `stalled_ticks <= MAX_STALL`. This is
**non-absorption expressed as a bounded safety property**: from every reachable
state where recording is expected, some finite sequence of ticks must reach an
emitted resume request. `stalled_ticks` counts consecutive watchdog periods that
made no progress and is reset by a chunk, an emit, a start, a stop, or the
consumer beginning a restart. A healthy loop needs at most
`GRACE + STALL_THRESHOLD` ticks, so a run longer than `MAX_STALL` means the
system has entered a state it can never leave. This invariant catches **both**
absorbing states.

**`resume_latch_has_an_owner`** — `_resumePending` implies that a request is
in flight or a restart is in progress.

> Catches **absorbing state 1: the `_resumePending` latch**.
> `_emit` sets `_resumePending = true`
> (`capture_resume_coordinator.dart:146-150`) and only `start()`, `stop()` and
> `notifyChunk()` clear it. The consumer has three ways to walk away without
> calling any of them:
>
> - `app_controller.dart:3469` drops the request outright when
>   `!_intendRecording || _autoResuming`;
> - `app_controller.dart:3476-3486` — the rate-limit branch — returns after a
>   diagnostic and a user-facing message, never telling the coordinator;
> - `app_controller.dart:3490-3494` swallows a failed `restartRecording` into a
>   diagnostic line. When the stream had already died, `SegmentRecorder.stop()`
>   early-returns at `segment_recorder.dart:537-539` (`!_running && _writer ==
>   null`) *before* reaching `_stopResumeGuard()` at `:546`, so
>   `CaptureResumeCoordinator.stop()` never runs either.
>
> The result in all three cases: `_resumePending == true`, `_recording == true`,
> the 1s watchdog still running, and every subsequent `tick` returning at
> `capture_resume_coordinator.dart:118`. The overnight recording is dead and
> nothing will ever say so. Traces:
> `swallowedRestartFailureLatchesResumeForeverTest`,
> `latchedWatchdogNeverFiresAgainTest`, `rateLimitedRequestIsAbsorbingTest`.

**`recording_intent_is_live`** — recording is intended implies capture is alive,
or interrupted, or inside a grace window, or latched, or a request is in flight,
or a restart is in progress.

> Catches the sibling case where `CaptureResumeCoordinator.stop()` *did* run
> before `startRecording()` failed. Nothing is latched, but `_recording` is
> false, the watchdog timer was cancelled by `_stopResumeGuard()`, capture is
> dead, and `_intendRecording` is still true. There is no latch to inspect and
> no timer left to fire. Trace:
> `failedRestartAfterCleanStopLeavesNoOwnerTest`.

**`interruption_is_bounded`** — `interrupted_ticks <= MAX_INTERRUPT`.

> Catches **absorbing state 2: `_interruptionActive`**. It is set by
> `onInterruptionBegin` (`capture_resume_coordinator.dart:86-91`) and cleared
> only by `onInterruptionEnd` — an event that the file's own header comment
> (`capture_resume_coordinator.dart:9-12`) documents iOS as sometimes never
> delivering. `tick` stands down for the entire time the flag is set
> (`:118`), and the coordinator owns no timer of its own that could time the
> interruption out. One missing end edge therefore silences the watchdog for the
> rest of the night. Trace:
> `interruptionThatNeverEndsFreezesTheWatchdogTest`.

**`no_request_survives_into_interruption`** — an interruption may not begin
while a resume request the consumer has not yet handled is still outstanding.
Refuted at depth 6 by the trace under "Conjunct 2" above. The fix is for
`onInterruptionBegin` to withdraw the pending request (or for
`_handleResumeRequest` to re-check `_interruptionActive` before calling
`restartRecording`), not for the invariant to be weakened.

**`rate_limit_defers_rather_than_absorbs`** — if the suppression branch has
fired, either the 60-second window is still occupied or nothing is latched.

> Sharpens the rate-limit half of the first defect. Expiring the window
> (`app_controller.dart:3473-3475`) frees the rate limiter but not the
> coordinator, which proves the latch — not the rate limit — is the root cause:
> the suppression branch is absorbing rather than deferring. Trace:
> `rateWindowExpiryDoesNotClearTheLatchTest`.

## Liveness

The bounded-stall invariant is a surrogate. The real property is temporal:

**`capture_eventually_recovers`** — whenever recording is intended and capture is
not delivering, capture eventually comes back.

**`resume_latch_eventually_clears`** — `_resumePending` is a request, not a
terminal state.

**`interruption_eventually_ends`** — `_interruptionActive` is one half of an edge
pair, not a terminal state.

```bash
npx --yes --package='@informalsystems/quint@0.32.0' quint verify \
  formal/capture_resume.qnt --main=capture_resume --max-steps=12 \
  --temporal=capture_eventually_recovers
```

The two encodings answer different questions and both are worth keeping:

- the **safety** encoding (`stalled_ticks <= MAX_STALL`) is cheap, runs under
  `quint run` as well as `quint verify`, produces a short concrete trace, and
  can be replayed through a Dart adapter. Its weakness is that it is only as
  good as the chosen bound: it proves "no run of more than five dead ticks",
  not "never absorbing".
- the **temporal** encoding says what is actually meant. Its weakness is cost,
  and that a meaningful answer requires fairness constraints that are not yet in
  the module — without them the checker can satisfy itself with a stuttering
  loop in which the environment simply never delivers another chunk, which is
  a real scenario but not the one being hunted.

Read the temporal results only after adding weak fairness on the tick branches
and on `restart_start_succeeds`.

## Witnesses

| Witness | Meaning |
| --- | --- |
| `resume_emitted_reached` | the coordinator emits at all |
| `capture_error_resume_reached` | the `onCaptureError` path |
| `interruption_resume_reached` | the grace window expiring unresumed |
| `stall_resume_reached` | the generic silence watchdog |
| `healthy_auto_restart_reached` | emit -> restart -> `start()` clears the latch |
| `seamless_interruption_reached` | an interruption that began, ended and was absorbed with no emit — reachable at depth 5 |
| `dead_resume_latch_reached` | latched, capture dead, consumer idle |
| `rate_limited_latch_reached` | the suppression branch left a latch behind |
| `swallowed_restart_failure_reached` | intent alive, capture dead, no owner |
| `interruption_never_ends_reached` | the missing `onInterruptionEnd` |
| `watchdog_stalled_reached` | the bounded-stall counter blown |
| `request_survives_interruption_reached` | a resume request still outstanding when an interruption begins (defect E) |

`seamless_interruption_reached` was previously satisfiable by
`user_starts_recording` alone — one step, with no interruption anywhere in the
trace — so it was no evidence at all that the seamless path had been exercised.
It now requires the ghost `interruption_completed`, set only by an
`onInterruptionEnd` action, so it can hold only after an interruption edge-pair
actually completed. Reachable at depth 5:
`user_starts_recording; interruption_begin; interruption_end_arms_grace;
plugin_self_resume; capture_chunk`. Every witness in this table is subject to
the reachability rule in `formal/VACUITY.md`: a witness that never fires fails
the run.

---

## Bounds and assumptions, with justification

### Shared

Both models are **finite design models, not proofs that the Dart refines them**.
`fm.toml` records the exact bounds; the tables above record the source lines
each action was transliterated from. No adapter exists yet, so a counterexample
is evidence about the model, and about the reading of the Dart that produced it
— not yet an executable regression test.

### Model 1

| Bound | Value | Why |
| --- | --- | --- |
| connection epochs | 2 | The defect class is "a callback from epoch N mutates epoch N+1". Two epochs express it; a third adds no new shape and squares the state space. |
| backoff exponents | 4 (delays 1, 2, 4, 8) | `_reconnectAttempt.clamp(0, 6)` gives seven. Four already exhibits strict growth, a ceiling, the reset on join, and the double-advance defect. |
| join-handshake budget | 2 ticks | Any finite budget turns "no timeout exists" into a safety violation; two keeps the counterexample short. |
| backoff advances per failure | 2 | Reaching two already refutes "at most one". |
| logical time | 0..10 | Long enough for the largest modelled delay (8) plus a dial. |
| callback sources per socket | 3 | stream `onError`, stream `onDone` (folded into `transport_failure`), and `channel.ready` `onError`. |

Assumptions: each dial allocates a fresh, never-reused epoch id (true in the
Dart only in the sense that each `_channelFactory` call returns a distinct
object — the model gives that object an explicit name); the endpoint resolve is
an unbounded await between the single-flight gate and the `_channel` assignment;
`close()` closes only `_channel`; `phx_reply` is the only join signal; the
transport may fail at any time after binding and never delivers `phx_reply` on
its own.

Not modelled: the message payload grammar, `presenceRefsFromState` /
`applyPresenceDiff` (pure functions with their own unit tests), the heartbeat
timer, the bounded `_pending` telemetry replay buffer, URL construction, and the
multi-device fleet that jitter would protect. Each is either independently
tested or orthogonal to epoch ownership.

### Model 2

| Bound | Value | Why |
| --- | --- | --- |
| `stallThreshold` | 3 ticks | 6s against a 1s watchdog is six ticks; three preserves the only structurally significant relation, `grace < stallThreshold`, at half the depth. |
| `postInterruptionGrace` | 2 ticks | 1500ms rounds to two 1s ticks, and two is the smallest value for which "a chunk on the previous tick counts as resumed" is expressible. |
| `MAX_STALL` | 5 | A healthy loop emits within `GRACE + STALL_THRESHOLD` = 5 ticks and then restarts. Six consecutive dead ticks cannot happen unless the system is absorbing. |
| `MAX_INTERRUPT` | 3 | Same argument for the interruption flag; three ticks is already longer than any interruption the grace window is designed for. |
| `MAX_AUTO_RESUMES` | 1 | `_maxAutoResumesPerMinute` is 4. The defect is that the suppression branch is absorbing, not how many restarts precede it; 1 keeps the counterexample inside twelve steps. |
| emitted requests | 3 | Enough for restart, second failure, suppression. |
| logical time | 0..12 | Enough for the longest modelled trace (start, error, restart, second error, suppression, then six dead ticks). |

Assumptions: `enabled` is true (when false every coordinator method is a no-op
and the model is vacuous); the coordinator is pure and clock-injected, so `now`
is a parameter and never a real clock; `restartRecording` is stop-then-start and
either phase may fail; `SegmentRecorder.stop()` may early-return before reaching
`_stopResumeGuard()`; iOS may never deliver `onInterruptionEnd`.

One deliberate simplification worth naming: the model lets `notifyChunk` clear
`_resumePending` at any time while the stream is alive. In the real code that
creates a benign race — a chunk arriving between `_emit` and
`_handleAutoResume` clears the latch while the restart proceeds anyway — which
the model permits and no invariant forbids. It is called out here rather than
checked because it does not affect absorption.

`tick_resumed_then_stalled` is a deliberately **unreachable** action: with the
shipped constants `grace < stallThreshold`, so "resumed within grace" and
"stalled" cannot both hold and the fall-through at
`capture_resume_coordinator.dart:138-139` can never reach the stall emit. It is
modelled so that a future constant change making `grace >= stallThreshold`
shows up as a newly reachable branch rather than as silent behaviour drift.

## Next implementation slice

For both models, in this order:

1. run `quint typecheck` and fix whatever it reports — nothing here has been
   checked;
2. add weak-fairness constraints so the temporal properties mean what the prose
   says they mean;
3. capture the ITF counterexample for each `defect_invariants` entry into
   `formal/traces/` and attach it to the corresponding issue, so the fix has a
   concrete failing trace to close;
4. build the JSON-lines adapter. For model 2 this is cheap — the coordinator is
   already pure and clock-injected, so the adapter is a `switch` over action
   names feeding `start` / `stop` / `notifyChunk` / `onInterruptionBegin` /
   `onInterruptionEnd` / `onCaptureError` / `tick` and comparing the three
   booleans plus the two nullable timestamps. For model 1 it needs a fake
   `WebSocketChannel` whose `ready` future, `stream` and `sink` are all driven
   from the trace;
5. only then promote a `defect_invariant` into `invariants`.
