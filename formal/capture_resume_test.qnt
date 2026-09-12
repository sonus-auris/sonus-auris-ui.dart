module capture_resume_test {
  import capture_resume.* from "./capture_resume"

  // --- Healthy policy ----------------------------------------------------

  // A Siri ding: the plugin resumes its own stream inside the grace window and
  // nothing is emitted at all.
  run seamlessShortInterruptionTest =
    init
      .then(user_starts_recording)
      .then(interruption_begin)
      .then(interruption_end_arms_grace)
      .then(tick_inside_grace)
      .then(plugin_self_resume)
      .then(capture_chunk)
      .then(tick_resumed_within_grace)
      .expect(and {
        s.recording,
        s.stream_alive,
        not(s.resume_pending),
        not(s.interruption_active),
        s.resume_deadline == NEVER,
        s.emitted_count == 0,
        seamless_interruption_reached,
        watchdog_makes_progress,
        resume_latch_has_an_owner,
        recording_intent_is_live,
        interruption_is_bounded,
        capture_resume_safety,
      })

  // An interruption that ends without the plugin resuming: the grace expires
  // and the watchdog asks for a restart.
  run interruptionThatNeverResumesEmitsTest =
    init
      .then(user_starts_recording)
      .then(interruption_begin)
      .then(interruption_end_arms_grace)
      .then(tick_inside_grace)
      .then(tick_interruption_did_not_resume)
      .expect(and {
        s.last_reason == REASON_INTERRUPTION_NOT_RESUMED,
        s.resume_pending,
        s.request_inflight,
        s.emitted_count == 1,
        s.resume_deadline == NEVER,
        interruption_resume_reached,
        resume_latch_has_an_owner,
        watchdog_makes_progress,
        capture_resume_safety,
      })

  run stallEmitsAfterThresholdTest =
    init
      .then(user_starts_recording)
      .then(tick_quiet)
      .then(tick_quiet)
      .then(tick_stall_detected)
      .expect(and {
        s.now == 3,
        s.last_reason == REASON_STALLED,
        s.resume_pending,
        s.request_inflight,
        s.stalled_ticks == 0,
        stall_resume_reached,
        resume_latch_has_an_owner,
        watchdog_makes_progress,
        capture_resume_safety,
      })

  run stallDoesNotFireBeforeThresholdTest =
    init
      .then(user_starts_recording)
      .then(tick_stall_detected)
      .fail()

  // The audio session belongs to the call/alarm; a restart there would fail.
  run watchdogStandsDownDuringInterruptionTest =
    init
      .then(user_starts_recording)
      .then(interruption_begin)
      .then(tick_stall_detected)
      .fail()

  run deliberateStopDisarmsTheWatchdogTest =
    init
      .then(user_starts_recording)
      .then(user_stops_recording)
      .then(tick_stall_detected)
      .fail()

  // The intended loop: emit -> restart -> `start()` clears every latch.
  run healthyAutoRestartTest =
    init
      .then(user_starts_recording)
      .then(capture_error_emits)
      .then(consumer_begins_restart)
      .then(restart_stop_early_returns)
      .then(restart_start_succeeds)
      .expect(and {
        s.recording,
        s.stream_alive,
        not(s.resume_pending),
        not(s.request_inflight),
        s.consumer_stage == STAGE_IDLE,
        not(s.auto_resuming),
        s.recent_resumes == 1,
        healthy_auto_restart_reached,
        capture_error_resume_reached,
        watchdog_makes_progress,
        resume_latch_has_an_owner,
        recording_intent_is_live,
        interruption_is_bounded,
        rate_limit_defers_rather_than_absorbs,
        capture_resume_safety,
      })

  // While the latch is set, a second genuine capture error produces no request.
  run secondCaptureErrorUnderLatchIsSwallowedTest =
    init
      .then(user_starts_recording)
      .then(tick_quiet)
      .then(tick_quiet)
      .then(tick_stall_detected)
      .then(capture_error_suppressed)
      .expect(and {
        s.emitted_count == 1,
        s.last_reason == REASON_STALLED,
        not(s.stream_alive),
        s.resume_pending,
        capture_resume_safety,
      })

  // --- DEFECT A: `_resumePending` is an absorbing latch -------------------
  // capture_resume_coordinator.dart:146-150 latches it; app_controller.dart:3490
  // swallows the failed `restartRecording`, and segment_recorder.dart:537-539
  // means `CaptureResumeCoordinator.stop()` was never reached either.
  run swallowedRestartFailureLatchesResumeForeverTest =
    init
      .then(user_starts_recording)
      .then(capture_error_emits)
      .then(consumer_begins_restart)
      .then(restart_stop_early_returns)
      .then(restart_start_fails)
      .expect(and {
        s.intend_recording,
        s.recording,
        s.resume_pending,
        s.restart_failed,
        not(s.stream_alive),
        not(s.request_inflight),
        s.consumer_stage == STAGE_IDLE,
        s.guard_armed,
        dead_resume_latch_reached,
        not(resume_latch_has_an_owner),
        recording_intent_is_live,
        capture_resume_safety,
      })

  // ... and from there the watchdog fires forever without ever doing anything.
  run latchedWatchdogNeverFiresAgainTest =
    init
      .then(user_starts_recording)
      .then(capture_error_emits)
      .then(consumer_begins_restart)
      .then(restart_stop_early_returns)
      .then(restart_start_fails)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .expect(and {
        s.now == 6,
        s.emitted_count == 1,
        s.stalled_ticks == 6,
        s.resume_pending,
        watchdog_stalled_reached,
        not(watchdog_makes_progress),
        not(resume_latch_has_an_owner),
        capture_resume_safety,
      })

  // --- DEFECT B: a failed restart after a clean stop ---------------------
  // `CaptureResumeCoordinator.stop()` did run, so nothing is latched; but the
  // watchdog is disarmed, capture is dead and recording is still intended.
  run failedRestartAfterCleanStopLeavesNoOwnerTest =
    init
      .then(user_starts_recording)
      .then(capture_error_emits)
      .then(consumer_begins_restart)
      .then(restart_stop_disarms_guard)
      .then(restart_start_fails)
      .expect(and {
        s.intend_recording,
        not(s.recording),
        not(s.guard_armed),
        not(s.stream_alive),
        not(s.resume_pending),
        s.consumer_stage == STAGE_IDLE,
        s.restart_failed,
        swallowed_restart_failure_reached,
        not(recording_intent_is_live),
        watchdog_makes_progress,
        resume_latch_has_an_owner,
        capture_resume_safety,
      })

  // --- DEFECT C: `_interruptionActive` never cleared ----------------------
  // capture_resume_coordinator.dart:9-12 documents iOS sometimes never
  // delivering the end edge; `tick` stands down for as long as the flag is set.
  run interruptionThatNeverEndsFreezesTheWatchdogTest =
    init
      .then(user_starts_recording)
      .then(interruption_begin)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .then(tick_stands_down)
      .expect(and {
        s.interruption_active,
        s.interrupted_ticks == 4,
        s.emitted_count == 0,
        s.stalled_ticks == 0,
        interruption_never_ends_reached,
        not(interruption_is_bounded),
        watchdog_makes_progress,
        capture_resume_safety,
      })

  // --- DEFECT D: the rate-limit branch is absorbing ----------------------
  // app_controller.dart:3476-3486 returns without telling the coordinator.
  run rateLimitedRequestIsAbsorbingTest =
    init
      .then(user_starts_recording)
      .then(capture_error_emits)
      .then(consumer_begins_restart)
      .then(restart_stop_early_returns)
      .then(restart_start_succeeds)
      .then(capture_error_emits)
      .then(consumer_rate_limited)
      .expect(and {
        s.rate_limited,
        s.resume_pending,
        not(s.request_inflight),
        s.consumer_stage == STAGE_IDLE,
        s.recent_resumes == 1,
        rate_limited_latch_reached,
        not(resume_latch_has_an_owner),
        rate_limit_defers_rather_than_absorbs,
        capture_resume_safety,
      })

  // Expiring the 60s window frees the rate limiter but not the coordinator.
  run rateWindowExpiryDoesNotClearTheLatchTest =
    init
      .then(user_starts_recording)
      .then(capture_error_emits)
      .then(consumer_begins_restart)
      .then(restart_stop_early_returns)
      .then(restart_start_succeeds)
      .then(capture_error_emits)
      .then(consumer_rate_limited)
      .then(rate_window_expires)
      .expect(and {
        s.recent_resumes == 0,
        s.resume_pending,
        not(s.request_inflight),
        s.rate_limited,
        not(rate_limit_defers_rather_than_absorbs),
        not(resume_latch_has_an_owner),
        capture_resume_safety,
      })
}
