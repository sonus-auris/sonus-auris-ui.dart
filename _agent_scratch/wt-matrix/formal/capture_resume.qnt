// Bounded model of the overnight capture auto-resume loop:
// CaptureResumeCoordinator (pure, clock-injected policy) + SegmentRecorder
// (watchdog timer, interruption edges, chunk liveness) + AppController
// (the consumer that decides whether to actually restart capture).
//
// This is a FAITHFUL transliteration of the shipped Dart, defects included.
// Four named invariants are therefore expected to produce counterexamples; see
// formal/ASYNC_MODELS.md. `domain_bounds` and `capture_resume_safety` are the
// only invariants expected to hold.
//
// Sources:
//   lib/src/services/capture_resume_coordinator.dart
//   lib/src/services/segment_recorder.dart
//   lib/src/app/app_controller.dart
module capture_resume {
  type State = {
    now: int,
    intend_recording: bool,
    recording: bool,
    resume_pending: bool,
    interruption_active: bool,
    last_chunk_at: int,
    resume_deadline: int,
    emitted_count: int,
    last_reason: int,
    request_inflight: bool,
    consumer_stage: int,
    auto_resuming: bool,
    recent_resumes: int,
    rate_limited: bool,
    restart_failed: bool,
    guard_armed: bool,
    stream_alive: bool,
    stalled_ticks: int,
    interrupted_ticks: int,
    // Ghost. Set by every emitting action that runs while
    // `_interruptionActive` is set. This is the EMIT EVENT, which is what
    // `capture_resume_safety` claims; an outstanding request is a different
    // fact and lives in `no_request_survives_into_interruption`.
    emitted_while_interrupted: bool,
    // Ghost. Set by either `onInterruptionEnd` action. Monotone: it records
    // that an interruption edge-pair was actually exercised, so a witness can
    // demand the interruption path instead of accepting a fresh `start()`.
    interruption_completed: bool,
  }

  pure val NEVER = -1

  // `stallThreshold = Duration(seconds: 6)` against a 1s watchdog period:
  // six ticks compressed to three, preserving `grace < threshold`.
  pure val STALL_THRESHOLD = 3

  // `postInterruptionGrace = Duration(milliseconds: 1500)`.
  pure val GRACE = 2

  pure val MAX_TIME = 12

  // Non-absorption bound. A healthy loop reaches an emit within
  // `GRACE + STALL_THRESHOLD` ticks and then restarts, so five consecutive
  // no-progress ticks already refute "the watchdog always makes progress".
  pure val MAX_STALL = 5

  // iOS is documented (capture_resume_coordinator.dart:9-12) as sometimes
  // never delivering `onInterruptionEnd`.
  pure val MAX_INTERRUPT = 3

  pure val MAX_EMITS = 3

  // Abstraction of `_maxAutoResumesPerMinute = 4` (app_controller.dart:597).
  // One is enough: the defect is that the suppression branch is absorbing, not
  // how many restarts precede it, and a smaller bound keeps the Apalache
  // counterexample inside twelve steps.
  pure val MAX_AUTO_RESUMES = 1

  pure val REASON_NONE = 0
  pure val REASON_CAPTURE_ERROR = 1
  pure val REASON_INTERRUPTION_NOT_RESUMED = 2
  pure val REASON_STALLED = 3
  pure val REASONS: Set[int] = Set(0, 1, 2, 3)

  pure val STAGE_IDLE = 0
  pure val STAGE_STOPPING = 1
  pure val STAGE_STARTING = 2
  pure val STAGES: Set[int] = Set(0, 1, 2)

  var s: State

  pure def bump_stall(count: int): int =
    if (count < MAX_STALL + 1) count + 1 else MAX_STALL + 1

  pure def bump_interrupt(count: int): int =
    if (count < MAX_INTERRUPT + 1) count + 1 else MAX_INTERRUPT + 1

  pure def bump_emits(count: int): int =
    if (count < MAX_EMITS) count + 1 else MAX_EMITS

  // `tick`'s early return (capture_resume_coordinator.dart:118).
  pure def watchdog_stands_down(snapshot: State): bool =
    not(snapshot.recording)
      or snapshot.resume_pending
      or snapshot.interruption_active

  // `now.difference(lastChunk) < postInterruptionGrace`
  // (capture_resume_coordinator.dart:131-133).
  pure def resumed_within_grace(snapshot: State, at: int): bool =
    snapshot.last_chunk_at != NEVER and at - snapshot.last_chunk_at < GRACE

  // `now.difference(lastChunk) >= stallThreshold`
  // (capture_resume_coordinator.dart:141).
  pure def stalled_at(snapshot: State, at: int): bool =
    snapshot.last_chunk_at != NEVER
      and at - snapshot.last_chunk_at >= STALL_THRESHOLD

  action init: bool = {
    s' = {
      now: 0,
      intend_recording: false,
      recording: false,
      resume_pending: false,
      interruption_active: false,
      last_chunk_at: NEVER,
      resume_deadline: NEVER,
      emitted_count: 0,
      last_reason: REASON_NONE,
      request_inflight: false,
      consumer_stage: STAGE_IDLE,
      auto_resuming: false,
      recent_resumes: 0,
      rate_limited: false,
      restart_failed: false,
      guard_armed: false,
      stream_alive: false,
      stalled_ticks: 0,
      interrupted_ticks: 0,
      emitted_while_interrupted: false,
      interruption_completed: false,
    }
  }

  // ---------------------------------------------------------------------------
  // Recorder lifecycle (segment_recorder.dart)
  // ---------------------------------------------------------------------------

  // `startRecording()` -> `_startResumeGuard()` (segment_recorder.dart:646-670):
  // arms the interruption listener and the 1s watchdog and calls
  // `CaptureResumeCoordinator.start(now)` (coordinator:57-63).
  action user_starts_recording: bool = all {
    not(s.intend_recording),
    s.consumer_stage == STAGE_IDLE,
    s' = {
      ...s,
      intend_recording: true,
      recording: true,
      resume_pending: false,
      interruption_active: false,
      last_chunk_at: s.now,
      resume_deadline: NEVER,
      request_inflight: false,
      auto_resuming: false,
      guard_armed: true,
      stream_alive: true,
      stalled_ticks: 0,
      interrupted_ticks: 0,
    },
  }

  // `stopRecording()` -> `stop()` -> `_stopResumeGuard()`
  // (segment_recorder.dart:671-678) -> `CaptureResumeCoordinator.stop()`
  // (coordinator:66-72).
  action user_stops_recording: bool = all {
    s.intend_recording,
    s.consumer_stage == STAGE_IDLE,
    s' = {
      ...s,
      intend_recording: false,
      recording: false,
      resume_pending: false,
      interruption_active: false,
      last_chunk_at: NEVER,
      resume_deadline: NEVER,
      request_inflight: false,
      guard_armed: false,
      stream_alive: false,
      stalled_ticks: 0,
      interrupted_ticks: 0,
    },
  }

  // `_handlePcmBytes` -> `notifyChunk(now)` (segment_recorder.dart:756,
  // coordinator:75-82). Audio flowing clears the resume latch.
  action capture_chunk: bool = all {
    s.stream_alive,
    s.recording,
    s' = {
      ...s,
      last_chunk_at: s.now,
      resume_pending: false,
      resume_deadline: NEVER,
      stalled_ticks: 0,
    },
  }

  // Stream `onError` -> `onCaptureError(now)` (segment_recorder.dart:273, 351,
  // 400; coordinator:106-111). Emits immediately when nothing is latched.
  action capture_error_emits: bool = all {
    s.stream_alive,
    s.recording,
    not(s.resume_pending),
    s' = {
      ...s,
      stream_alive: false,
      resume_pending: true,
      resume_deadline: NEVER,
      emitted_count: bump_emits(s.emitted_count),
      last_reason: REASON_CAPTURE_ERROR,
      request_inflight: true,
      stalled_ticks: 0,
      emitted_while_interrupted:
        s.emitted_while_interrupted or s.interruption_active,
    },
  }

  // The same callback while `_resumePending` is already latched: swallowed
  // (coordinator:107-109). A second, genuine failure produces no request.
  action capture_error_suppressed: bool = all {
    s.stream_alive,
    or {
      not(s.recording),
      s.resume_pending,
    },
    s' = { ...s, stream_alive: false },
  }

  // `AudioInterruptionEvent(begin: true)` (segment_recorder.dart:659,
  // coordinator:86-91). The audio session belongs to the call/alarm.
  action interruption_begin: bool = all {
    s.recording,
    not(s.interruption_active),
    s' = {
      ...s,
      interruption_active: true,
      stream_alive: false,
      interrupted_ticks: 0,
    },
  }

  // `AudioInterruptionEvent(begin: false)` (segment_recorder.dart:661,
  // coordinator:96-102). `_interruptionActive` is cleared unconditionally,
  // then the grace deadline is armed only if nothing is latched.
  action interruption_end_arms_grace: bool = all {
    s.interruption_active,
    s.recording,
    not(s.resume_pending),
    s' = {
      ...s,
      interruption_active: false,
      resume_deadline: s.now + GRACE,
      interrupted_ticks: 0,
      interruption_completed: true,
    },
  }

  action interruption_end_while_latched: bool = all {
    s.interruption_active,
    s.resume_pending,
    s' = {
      ...s,
      interruption_active: false,
      interrupted_ticks: 0,
      interruption_completed: true,
    },
  }

  // The recorder plugin brought its own stream back inside the grace window,
  // which is exactly what `postInterruptionGrace` exists to wait for.
  action plugin_self_resume: bool = all {
    not(s.interruption_active),
    not(s.stream_alive),
    s.recording,
    s.resume_deadline != NEVER,
    s' = { ...s, stream_alive: true },
  }

  // ---------------------------------------------------------------------------
  // Watchdog tick (coordinator:117-144), one action per branch
  // ---------------------------------------------------------------------------

  // Branch 1: the early return at coordinator:118.
  action tick_stands_down: bool = all {
    s.guard_armed,
    s.now < MAX_TIME,
    watchdog_stands_down(s),
    s' = {
      ...s,
      now: s.now + 1,
      stalled_ticks: if (s.intend_recording and not(s.interruption_active))
        bump_stall(s.stalled_ticks)
      else
        s.stalled_ticks,
      interrupted_ticks: if (s.interruption_active)
        bump_interrupt(s.interrupted_ticks)
      else
        s.interrupted_ticks,
    },
  }

  // Branch 2: inside the post-interruption grace window (coordinator:123-128).
  action tick_inside_grace: bool = all {
    s.guard_armed,
    s.now < MAX_TIME,
    not(watchdog_stands_down(s)),
    s.resume_deadline != NEVER,
    s.now + 1 < s.resume_deadline,
    s' = { ...s, now: s.now + 1, stalled_ticks: bump_stall(s.stalled_ticks) },
  }

  // Branch 3: the grace expired and the plugin did not resume
  // (coordinator:129-137).
  action tick_interruption_did_not_resume: bool = all {
    s.guard_armed,
    s.now < MAX_TIME,
    not(watchdog_stands_down(s)),
    s.resume_deadline != NEVER,
    s.now + 1 >= s.resume_deadline,
    not(resumed_within_grace(s, s.now + 1)),
    s' = {
      ...s,
      now: s.now + 1,
      resume_pending: true,
      resume_deadline: NEVER,
      emitted_count: bump_emits(s.emitted_count),
      last_reason: REASON_INTERRUPTION_NOT_RESUMED,
      request_inflight: true,
      stalled_ticks: 0,
      emitted_while_interrupted:
        s.emitted_while_interrupted or s.interruption_active,
    },
  }

  // Branch 4: the plugin resumed inside the grace window, so the deadline is
  // cleared and control falls through to the generic stall watch
  // (coordinator:138-139) without tripping it.
  action tick_resumed_within_grace: bool = all {
    s.guard_armed,
    s.now < MAX_TIME,
    not(watchdog_stands_down(s)),
    s.resume_deadline != NEVER,
    s.now + 1 >= s.resume_deadline,
    resumed_within_grace(s, s.now + 1),
    not(stalled_at(s, s.now + 1)),
    s' = {
      ...s,
      now: s.now + 1,
      resume_deadline: NEVER,
      stalled_ticks: bump_stall(s.stalled_ticks),
    },
  }

  // Branch 5: the same fall-through tripping the stall watch. With the shipped
  // constants (`grace` 1.5s < `stallThreshold` 6s) this branch is unreachable,
  // because "resumed" and "stalled" cannot both hold; it is modelled so a
  // future constant change that makes `grace >= stallThreshold` shows up.
  action tick_resumed_then_stalled: bool = all {
    s.guard_armed,
    s.now < MAX_TIME,
    not(watchdog_stands_down(s)),
    s.resume_deadline != NEVER,
    s.now + 1 >= s.resume_deadline,
    resumed_within_grace(s, s.now + 1),
    stalled_at(s, s.now + 1),
    s' = {
      ...s,
      now: s.now + 1,
      resume_pending: true,
      resume_deadline: NEVER,
      emitted_count: bump_emits(s.emitted_count),
      last_reason: REASON_STALLED,
      request_inflight: true,
      stalled_ticks: 0,
      emitted_while_interrupted:
        s.emitted_while_interrupted or s.interruption_active,
    },
  }

  // Branch 6: the generic stall watch firing (coordinator:140-143).
  action tick_stall_detected: bool = all {
    s.guard_armed,
    s.now < MAX_TIME,
    not(watchdog_stands_down(s)),
    s.resume_deadline == NEVER,
    stalled_at(s, s.now + 1),
    s' = {
      ...s,
      now: s.now + 1,
      resume_pending: true,
      resume_deadline: NEVER,
      emitted_count: bump_emits(s.emitted_count),
      last_reason: REASON_STALLED,
      request_inflight: true,
      stalled_ticks: 0,
      emitted_while_interrupted:
        s.emitted_while_interrupted or s.interruption_active,
    },
  }

  // Branch 7: nothing to do.
  action tick_quiet: bool = all {
    s.guard_armed,
    s.now < MAX_TIME,
    not(watchdog_stands_down(s)),
    s.resume_deadline == NEVER,
    not(stalled_at(s, s.now + 1)),
    s' = { ...s, now: s.now + 1, stalled_ticks: bump_stall(s.stalled_ticks) },
  }

  // ---------------------------------------------------------------------------
  // Consumer (app_controller.dart:786-791, 3468-3497)
  // ---------------------------------------------------------------------------

  // `if (!_intendRecording || _autoResuming) return;` (app_controller.dart:3469).
  // The coordinator is never told, so `_resumePending` stays latched.
  action consumer_drops_request: bool = all {
    s.request_inflight,
    or {
      not(s.intend_recording),
      s.auto_resuming,
    },
    s' = { ...s, request_inflight: false },
  }

  // The rate-limit branch (app_controller.dart:3476-3486). It returns without
  // calling `restartRecording`, and without clearing `_resumePending`.
  action consumer_rate_limited: bool = all {
    s.request_inflight,
    s.intend_recording,
    not(s.auto_resuming),
    s.recent_resumes >= MAX_AUTO_RESUMES,
    s' = { ...s, request_inflight: false, rate_limited: true },
  }

  // `_recentAutoResumes.add(now); _autoResuming = true; await restartRecording`
  // (app_controller.dart:3487-3492).
  action consumer_begins_restart: bool = all {
    s.request_inflight,
    s.intend_recording,
    not(s.auto_resuming),
    s.recent_resumes < MAX_AUTO_RESUMES,
    s' = {
      ...s,
      request_inflight: false,
      auto_resuming: true,
      recent_resumes: s.recent_resumes + 1,
      consumer_stage: STAGE_STOPPING,
      stalled_ticks: 0,
    },
  }

  // `_recentAutoResumes.removeWhere(...)` (app_controller.dart:3473-3475).
  action rate_window_expires: bool = all {
    s.recent_resumes > 0,
    s' = { ...s, recent_resumes: 0 },
  }

  // `restartRecording` -> `stopRecording` -> `SegmentRecorder.stop()` reaching
  // `_stopResumeGuard()` (segment_recorder.dart:546), which calls
  // `CaptureResumeCoordinator.stop()`.
  action restart_stop_disarms_guard: bool = all {
    s.consumer_stage == STAGE_STOPPING,
    s' = {
      ...s,
      consumer_stage: STAGE_STARTING,
      recording: false,
      resume_pending: false,
      interruption_active: false,
      last_chunk_at: NEVER,
      resume_deadline: NEVER,
      guard_armed: false,
      stream_alive: false,
      stalled_ticks: 0,
      interrupted_ticks: 0,
    },
  }

  // `SegmentRecorder.stop()`'s early return at segment_recorder.dart:537-539:
  // when the stream already died, `_running` is false and there is no writer,
  // so `_stopResumeGuard()` and therefore `CaptureResumeCoordinator.stop()`
  // are never reached. The watchdog timer keeps running and the latch stays.
  action restart_stop_early_returns: bool = all {
    s.consumer_stage == STAGE_STOPPING,
    not(s.stream_alive),
    s' = { ...s, consumer_stage: STAGE_STARTING },
  }

  // `startRecording()` succeeding: `_startResumeGuard()` calls
  // `CaptureResumeCoordinator.start(now)`, which clears every latch.
  action restart_start_succeeds: bool = all {
    s.consumer_stage == STAGE_STARTING,
    s' = {
      ...s,
      consumer_stage: STAGE_IDLE,
      auto_resuming: false,
      recording: true,
      resume_pending: false,
      interruption_active: false,
      last_chunk_at: s.now,
      resume_deadline: NEVER,
      guard_armed: true,
      stream_alive: true,
      stalled_ticks: 0,
      interrupted_ticks: 0,
    },
  }

  // `catch (error) { _diagnostics.add('Auto-resume restart failed: $error.'); }`
  // (app_controller.dart:3490-3494). The failure is swallowed and the
  // coordinator is never told, so nothing it owns is cleared.
  action restart_start_fails: bool = all {
    s.consumer_stage == STAGE_STARTING,
    s' = {
      ...s,
      consumer_stage: STAGE_IDLE,
      auto_resuming: false,
      restart_failed: true,
      stream_alive: false,
    },
  }

  action idle: bool = s' = s

  action step: bool = any {
    user_starts_recording,
    user_stops_recording,
    capture_chunk,
    capture_error_emits,
    capture_error_suppressed,
    interruption_begin,
    interruption_end_arms_grace,
    interruption_end_while_latched,
    plugin_self_resume,
    tick_stands_down,
    tick_inside_grace,
    tick_interruption_did_not_resume,
    tick_resumed_within_grace,
    tick_resumed_then_stalled,
    tick_stall_detected,
    tick_quiet,
    consumer_drops_request,
    consumer_rate_limited,
    consumer_begins_restart,
    rate_window_expires,
    restart_stop_disarms_guard,
    restart_stop_early_returns,
    restart_start_succeeds,
    restart_start_fails,
    idle,
  }

  // ---------------------------------------------------------------------------
  // Structural invariants (expected to HOLD)
  // ---------------------------------------------------------------------------

  val domain_bounds = and {
    s.now >= 0,
    s.now <= MAX_TIME,
    s.last_chunk_at >= NEVER,
    s.last_chunk_at <= MAX_TIME,
    s.resume_deadline >= NEVER,
    s.resume_deadline <= MAX_TIME + GRACE,
    s.emitted_count >= 0,
    s.emitted_count <= MAX_EMITS,
    REASONS.contains(s.last_reason),
    STAGES.contains(s.consumer_stage),
    s.recent_resumes >= 0,
    s.recent_resumes <= MAX_AUTO_RESUMES,
    s.stalled_ticks >= 0,
    s.stalled_ticks <= MAX_STALL + 1,
    s.interrupted_ticks >= 0,
    s.interrupted_ticks <= MAX_INTERRUPT + 1,
    s.interruption_active.implies(s.recording),
    not(s.recording).implies(and {
      not(s.resume_pending),
      not(s.interruption_active),
      s.last_chunk_at == NEVER,
      s.resume_deadline == NEVER,
    }),
    s.recording.implies(s.intend_recording or s.consumer_stage != STAGE_IDLE),
    s.auto_resuming.implies(s.consumer_stage != STAGE_IDLE),
    (s.consumer_stage != STAGE_IDLE).implies(s.auto_resuming),
    (s.last_reason != REASON_NONE).implies(s.emitted_count > 0),
  }

  // The regression guard: what the shipped policy already gets right.
  val capture_resume_safety = and {
    domain_bounds,
    // A latched resume request can never re-arm the post-interruption grace
    // window; `onInterruptionEnd` checks `_resumePending` first.
    s.resume_pending.implies(s.resume_deadline == NEVER),
    // The watchdog never EMITS while an interruption is in progress: the audio
    // session belongs to the call/alarm and a restart there would only fail.
    //
    // This is stated over the emit EVENT, because that is what the sentence
    // above claims. The previous encoding here was over an outstanding
    // REQUEST (`interruption_active implies not request_inflight or
    // resume_pending`), which is a different proposition and is refutable at
    // depth 6; it now lives in `no_request_survives_into_interruption` below,
    // among the defect invariants where it belongs.
    //
    // HONESTLY STRUCTURAL: no reachable state falsifies this. Every emitting
    // `tick` branch sits behind `not(watchdog_stands_down(s))`, which is the
    // early return at capture_resume_coordinator.dart:118, and
    // `capture_error_emits` needs `stream_alive`, which `interruption_begin`
    // clears and which nothing restores while `interruption_active` holds.
    // The guard is the proof. NEGATION TEST: drop
    // `not(watchdog_stands_down(s))` from `tick_stall_detected` and this is
    // refuted at depth 5
    // (user_starts_recording; tick_quiet; tick_quiet; interruption_begin;
    // tick_stall_detected).
    not(s.emitted_while_interrupted),
    // A deliberate stop is never treated as something to recover from.
    not(s.recording).implies(not(s.resume_pending)),
    // Emitting is idempotent under the latch: while `_resumePending` is set,
    // `onCaptureError` and every `tick` branch are suppressed, so one latch
    // produces at most one request.
    s.resume_pending.implies(s.emitted_count > 0),
  }

  // ---------------------------------------------------------------------------
  // Defect invariants (each expected to produce a COUNTEREXAMPLE)
  // ---------------------------------------------------------------------------

  // NON-ABSORPTION, as a bounded safety property. From every reachable state
  // where recording is expected, some finite sequence of ticks must reach an
  // emitted resume request; a run of more than MAX_STALL no-progress ticks
  // refutes that. Catches every absorbing state below.
  val watchdog_makes_progress = s.stalled_ticks <= MAX_STALL

  // DEFECT A - `_resumePending` is latched by `_emit`
  // (capture_resume_coordinator.dart:146-150) and cleared only by
  // `start()`/`stop()`/`notifyChunk()`. The consumer can drop the request
  // (app_controller.dart:3469, 3476-3486) or fail the restart with the failure
  // swallowed (app_controller.dart:3490-3494), leaving the latch set forever.
  val resume_latch_has_an_owner =
    s.resume_pending.implies(s.request_inflight or s.consumer_stage != STAGE_IDLE)

  // DEFECT B - a failed restart that DID reach `CaptureResumeCoordinator.stop()`
  // leaves recording intended, capture dead, the watchdog disarmed and nobody
  // working on it.
  val recording_intent_is_live = s.intend_recording.implies(or {
    s.stream_alive,
    s.interruption_active,
    s.resume_deadline != NEVER,
    s.resume_pending,
    s.request_inflight,
    s.consumer_stage != STAGE_IDLE,
  })

  // DEFECT C - `_interruptionActive` is cleared only by an `onInterruptionEnd`
  // that iOS is documented (capture_resume_coordinator.dart:9-12) as sometimes
  // never delivering, and `tick` stands down for the whole time it is set.
  val interruption_is_bounded = s.interrupted_ticks <= MAX_INTERRUPT

  // DEFECT D - the rate-limit branch is absorbing rather than deferring: it
  // never clears `_resumePending` and never re-arms anything, so expiry of the
  // 60s window cannot revive the watchdog.
  val rate_limit_defers_rather_than_absorbs = and {
    s.rate_limited.implies(s.recent_resumes > 0 or not(s.resume_pending)),
  }

  // DEFECT E - a request emitted BEFORE an interruption is not withdrawn when
  // one begins. `_interruptionActive` gates future `tick` work
  // (capture_resume_coordinator.dart:118) but nothing cancels the request the
  // consumer is already holding, so `_handleResumeRequest` can call
  // `restartRecording` while the audio session belongs to the call/alarm --
  // exactly the restart the early return exists to avoid.
  //
  // Refuted at depth 6:
  //   user_starts_recording (now=0, last_chunk_at=0)
  //   tick_quiet            (now=1)
  //   tick_quiet            (now=2)
  //   tick_stall_detected   (now=3, emits, request_inflight=true)
  //   capture_chunk         (clears resume_pending, NOT request_inflight)
  //   interruption_begin    (interruption_active=true)
  // Final state: interruption_active and request_inflight and not
  // resume_pending.
  val no_request_survives_into_interruption =
    s.interruption_active.implies(not(s.request_inflight) or s.resume_pending)

  // ---------------------------------------------------------------------------
  // Liveness (needs `quint verify --temporal`)
  // ---------------------------------------------------------------------------

  // Non-absorption as a genuine temporal property: whenever recording is
  // intended and capture is not delivering, capture eventually comes back.
  temporal capture_eventually_recovers = always(
    (s.intend_recording and not(s.stream_alive)).implies(eventually(s.stream_alive))
  )

  // The resume latch is a request, not a terminal state.
  temporal resume_latch_eventually_clears = always(
    s.resume_pending.implies(eventually(not(s.resume_pending)))
  )

  // The interruption flag is an edge pair, not a terminal state.
  temporal interruption_eventually_ends = always(
    s.interruption_active.implies(eventually(not(s.interruption_active)))
  )

  // ---------------------------------------------------------------------------
  // Witnesses
  // ---------------------------------------------------------------------------

  val resume_emitted_reached = s.emitted_count >= 1
  val capture_error_resume_reached = s.last_reason == REASON_CAPTURE_ERROR
  val interruption_resume_reached =
    s.last_reason == REASON_INTERRUPTION_NOT_RESUMED
  val stall_resume_reached = s.last_reason == REASON_STALLED

  val healthy_auto_restart_reached = and {
    s.emitted_count >= 1,
    s.recording,
    s.stream_alive,
    not(s.resume_pending),
    s.consumer_stage == STAGE_IDLE,
  }

  // An interruption that BEGAN, ENDED, and was absorbed without a resume
  // request. The `interruption_completed` conjunct is the load-bearing one:
  // without it this witness was satisfied by `user_starts_recording` alone --
  // one step, no interruption anywhere in the trace -- and so was no evidence
  // that the seamless path had been exercised at all.
  //
  // Reachable at depth 5:
  //   user_starts_recording; interruption_begin; interruption_end_arms_grace;
  //   plugin_self_resume; capture_chunk.
  val seamless_interruption_reached = and {
    s.interruption_completed,
    not(s.interruption_active),
    s.recording,
    s.stream_alive,
    not(s.resume_pending),
    s.resume_deadline == NEVER,
    s.emitted_count == 0,
    s.last_chunk_at != NEVER,
  }

  // DEFECT E counterexample shape: an interruption running with a resume
  // request still outstanding at the consumer.
  val request_survives_interruption_reached = and {
    s.interruption_active,
    s.request_inflight,
    not(s.resume_pending),
  }

  // Absorbing state 1: latched resume, dead capture, idle consumer.
  val dead_resume_latch_reached = and {
    s.intend_recording,
    s.recording,
    s.resume_pending,
    not(s.stream_alive),
    not(s.request_inflight),
    s.consumer_stage == STAGE_IDLE,
  }

  val rate_limited_latch_reached = and {
    s.rate_limited,
    s.resume_pending,
    not(s.request_inflight),
    s.consumer_stage == STAGE_IDLE,
  }

  val swallowed_restart_failure_reached = and {
    s.restart_failed,
    s.intend_recording,
    not(s.stream_alive),
    s.consumer_stage == STAGE_IDLE,
  }

  // Absorbing state 2: an interruption that never ends.
  val interruption_never_ends_reached = s.interrupted_ticks > MAX_INTERRUPT

  val watchdog_stalled_reached = s.stalled_ticks > MAX_STALL
}
