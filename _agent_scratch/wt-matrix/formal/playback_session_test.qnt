module playback_session_test {
  import playback_session.* from "./playback_session"

  // --- Happy path --------------------------------------------------------
  // request -> load -> pause -> play -> seek -> ack -> pause -> stop.
  // `loadSucceeded` always starts playing (playback_session_policy.dart:286-289),
  // so `play` needs a `pause` before it; there is no "loaded but never started"
  // phase to reach it from.
  run happyPathRequestLoadPlaySeekPauseStopTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(pause)
      .then(play)
      .then(seek_resolves_on_timeline(2))
      .then(seek_applied)
      .then(pause)
      .then(stop)
      .expect(and {
        s.phase == PHASE_IDLE,
        s.generation == 2,
        s.position == 0,
        tl_is_empty(s.timeline),
        not(s.has_pending_seek),
        s.request == REQUEST_NONE,
        s.loads_in_flight == Set(),
        idle_reached,
        loaded_has_a_timeline,
        seek_ack_matches_its_seek,
        playback_session_safety,
      })

  // The seek in the middle of that path resolves onto the timeline and holds
  // the latch until the engine acknowledges it.
  run seekOnALoadedSessionHoldsTheLatchUntilAcknowledgedTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(seek_resolves_on_timeline(2))
      .expect(and {
        s.position == 2,
        s.pending_seek == 2,
        s.has_pending_seek,
        s.seek_acks == 1,
        held_seek_is_applied_or_dropped_with_its_load,
        playback_session_safety,
      })

  // The engine's own transport change (end of playlist, route change, an
  // interruption) moves the phase without any command being issued.
  run transportChangedPausesWithoutACommandTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(transport_changed_to_paused)
      .expect(and {
        s.phase == PHASE_PAUSED,
        s.generation == 1,
        paused_reached,
        loaded_has_a_timeline,
        playback_session_safety,
      })

  // --- Held seek ---------------------------------------------------------
  // A seek issued while loading is held (no effect is emitted) and applied
  // when the load lands: the user dragged the scrubber and is entitled to land
  // where they let go (playback_session_policy.dart:269-281).
  run heldSeekIsAppliedWhenTheLoadLandsTest =
    init
      .then(request_new_playlist(1))
      .then(seek_held_while_loading(4))
      .expect(and {
        s.phase == PHASE_LOADING,
        s.has_pending_seek,
        s.pending_seek == 4,
        // Deliberately no effect while loading, so nothing can acknowledge it.
        s.seek_acks == 0,
        loading_reached,
        held_seek_is_applied_or_dropped_with_its_load,
        playback_session_safety,
      })

  run heldSeekLandsClampedIntoTheNewTimelineTest =
    init
      .then(request_new_playlist(1))
      .then(seek_held_while_loading(4))
      .then(load_succeeded_applies_held_seek(1, TL_PAIR))
      .expect(and {
        s.phase == PHASE_PLAYING,
        // TL_PAIR totals 3; the held target of 4 clamps to the end.
        s.position == 3,
        // `pendingSeek` keeps the RAW held value (:273, :296) while `position`
        // gets the resolved one (:277). Benign, but an adapter comparing the
        // field verbatim would see it.
        s.pending_seek == 4,
        s.has_pending_seek,
        s.seek_acks == 1,
        held_seek_applied_reached,
        playing_reached,
        held_seek_is_applied_or_dropped_with_its_load,
        position_within_timeline,
        playback_session_safety,
      })

  // The other half: a held seek dies with the load it was held for.
  run heldSeekIsDroppedWhenTheLoadFailsTest =
    init
      .then(request_new_playlist(1))
      .then(seek_held_while_loading(2))
      .then(load_failed(1))
      .expect(and {
        s.phase == PHASE_FAILED,
        s.error == ERROR_LOAD,
        not(s.has_pending_seek),
        tl_is_empty(s.timeline),
        s.position == 0,
        held_seek_dropped_reached,
        failed_reached,
        failed_has_a_reason,
        held_seek_is_applied_or_dropped_with_its_load,
        playback_session_safety,
      })

  // --- Stale results -----------------------------------------------------
  // Tapping a second row while the first is still loading supersedes it: the
  // generation is allocated before the load is issued (:242-253), so the first
  // load is dead before its result can arrive.
  run staleLoadIsDroppedTest =
    init
      .then(request_new_playlist(1))
      .then(request_new_playlist(2))
      .then(load_succeeded_stale(1))
      .expect(and {
        s.phase == PHASE_LOADING,
        s.generation == 2,
        s.request == 2,
        s.loads_in_flight == Set(2),
        live_loads == 1,
        tl_is_empty(s.timeline),
        stale_load_dropped_reached,
        no_stale_result_commits,
        single_flight_load,
        playback_session_safety,
      })

  // The superseded load's result cannot install itself even when it carries a
  // perfectly good timeline: `loadSucceeded` matches on the generation first.
  run supersededLoadCannotInstallItsTimelineTest =
    init
      .then(request_new_playlist(1))
      .then(request_new_playlist(2))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .fail()

  // A seek acknowledgement outstanding under a superseded generation is
  // dropped on arrival (:359).
  run supersededSeekAckIsDroppedTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(seek_resolves_on_timeline(1))
      .then(request_new_playlist(2))
      .then(seek_applied_stale)
      .expect(and {
        s.phase == PHASE_LOADING,
        s.generation == 2,
        s.seek_acks == 0,
        s.stale_seek_acks == 0,
        not(s.has_pending_seek),
        stale_load_dropped_reached,
        no_stale_result_commits,
        playback_session_safety,
      })

  // --- Stop racing an in-flight load -------------------------------------
  // `stop` allocates a fresh generation (:417) precisely so a load still in
  // flight cannot install itself afterwards.
  run stopDuringLoadRetiresTheLoadTest =
    init
      .then(request_new_playlist(1))
      .then(stop)
      .expect(and {
        s.phase == PHASE_IDLE,
        s.generation == 2,
        s.stopped_through == 1,
        s.loads_in_flight == Set(1),
        // The load is still outstanding, and already dead.
        loads_outliving_a_stop == 1,
        live_loads == 0,
        stop_raced_load_reached,
        idle_is_quiescent,
        single_flight_load,
        stop_prevents_late_install,
        playback_session_safety,
      })

  run stopPreventsLateInstallTest =
    init
      .then(request_new_playlist(1))
      .then(stop)
      .then(load_succeeded_stale(1))
      .expect(and {
        s.phase == PHASE_IDLE,
        s.generation == 2,
        s.loads_in_flight == Set(),
        tl_is_empty(s.timeline),
        s.position == 0,
        stale_load_dropped_reached,
        idle_is_quiescent,
        stop_prevents_late_install,
        no_stale_result_commits,
        playback_session_safety,
      })

  // The refusal the invariant rests on, as a run: the pre-stop load cannot
  // take the committing branch at all.
  run loadCannotInstallAfterStopTest =
    init
      .then(request_new_playlist(1))
      .then(stop)
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .fail()

  // --- Refusals ----------------------------------------------------------
  // `seek` on a session with nothing loaded is a no-op (:332-335).
  run seekIsRefusedWhenNothingIsLoadedTest =
    init
      .then(seek_resolves_on_timeline(1))
      .fail()

  // `play` is transport, not a restart: it is refused unless the session is
  // paused (:391-393).
  run playIsRefusedWhenAlreadyPlayingTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(play)
      .fail()

  // `stop` on an idle session is a no-op (:414-416).
  run stopIsRefusedWhenAlreadyIdleTest =
    init
      .then(stop)
      .fail()

  // --- Suppression and no-ops that matter --------------------------------
  // While a seek is outstanding, engine-reported positions are ignored, so the
  // scrubber does not snap back to where the audio still is (:169-173, :380).
  run positionReportIsSuppressedByAnOutstandingSeekTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(seek_resolves_on_timeline(1))
      .then(position_reported_suppressed)
      .expect(and {
        s.position == 1,
        s.has_pending_seek,
        position_report_suppressed_reached,
        playback_session_safety,
      })

  // Tapping the row that is already playing does not rebuild the playlist
  // (:239-241): same generation, same timeline, no new load.
  run reRequestingTheLoadedPlaylistIsANoOpTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(request_same_playlist_ignored(1))
      .expect(and {
        s.phase == PHASE_PLAYING,
        s.generation == 1,
        s.timeline == TL_PAIR,
        s.loads_in_flight == Set(),
        same_request_ignored_reached,
        single_flight_load,
        playback_session_safety,
      })

  // A zero-length leading entry is skipped: the tie at
  // playback_timeline.dart:108-109 resolves to the later index.
  run zeroLengthLeadingEntryIsSkippedTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_LEADING_ZERO))
      .then(seek_resolves_on_timeline(0))
      .expect(and {
        s.position == 0,
        tl_locate(s.timeline, 0).index == 1,
        tl_locate(s.timeline, 0).offset == 0,
        timeline_mapping_is_total,
        mapping_roundtrips,
        cursor_offset_within_entry,
        playback_session_safety,
      })

  // --- DEFECT 1: a successful EMPTY load lands in `playing` ---------------
  // playback_session_policy.dart:258-301 has no empty-timeline guard. The
  // session reports isLoaded, isPlaying and canSeek over a timeline whose
  // total is zero.
  run emptySuccessfulLoadLandsInPlayingTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_empty_timeline(1))
      .expect(and {
        s.phase == PHASE_PLAYING,
        tl_is_empty(s.timeline),
        s.position == 0,
        s.error == ERROR_NONE,
        loaded_empty_timeline_reached,
        not(loaded_has_a_timeline),
        // Everything else still holds: this is a real state of a well-formed
        // machine, which is what makes it worth reporting rather than a
        // modelling artefact.
        playback_session_safety,
      })

  // ...and it is a trap: every scrub is discarded at :345 because `locate`
  // returns null, and only `request` or `stop` can leave.
  run emptyTimelineSessionRefusesEverySeekTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_empty_timeline(1))
      .then(seek_ignored_without_timeline)
      .expect(and {
        s.phase == PHASE_PLAYING,
        tl_is_empty(s.timeline),
        s.position == 0,
        empty_timeline_refuses_seek_reached,
        not(loaded_has_a_timeline),
        playback_session_safety,
      })

  // A held seek is dropped rather than applied when the load that lands is
  // empty -- the `timeline.isNotEmpty` test at :274 is what sends it down the
  // else branch at :282-284.
  run heldSeekIsDroppedByAnEmptyLoadTest =
    init
      .then(request_new_playlist(1))
      .then(seek_held_while_loading(2))
      .then(load_succeeded_empty_timeline(1))
      .expect(and {
        s.phase == PHASE_PLAYING,
        not(s.has_pending_seek),
        s.seek_acks == 0,
        held_seek_dropped_reached,
        loaded_empty_timeline_reached,
        not(loaded_has_a_timeline),
        held_seek_is_applied_or_dropped_with_its_load,
        playback_session_safety,
      })

  // --- DEFECT 2: an ack identifies a generation, not a seek ---------------
  // Two seeks under one generation. The first acknowledgement to arrive clears
  // the latch the second, still outstanding, seek is relying on.
  run staleSeekAckClearsALiveSeekTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(seek_resolves_on_timeline(1))
      .then(seek_resolves_on_timeline(3))
      .then(seek_applied)
      .expect(and {
        s.position == 3,
        not(s.has_pending_seek),
        // One acknowledgement -- the one for the seek that is actually live --
        // is still outstanding, and the latch is already gone.
        s.seek_acks == 1,
        stale_ack_cleared_live_seek_reached,
        not(seek_ack_matches_its_seek),
        playback_session_safety,
      })

  // ...and the consequence: `positionReported` re-opens against an engine that
  // has not moved yet, and the scrubber snaps back under the user's finger --
  // the exact behaviour the comment at :169-173 says the latch prevents.
  run staleAckLetsThePositionSnapBackTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(seek_resolves_on_timeline(1))
      .then(seek_resolves_on_timeline(3))
      .then(seek_applied)
      .then(position_reported(0))
      .expect(and {
        // The user let go at 3. The scrubber is at 0.
        s.position == 0,
        not(s.has_pending_seek),
        stale_ack_cleared_live_seek_reached,
        not(seek_ack_matches_its_seek),
        playback_session_safety,
      })

  // The tail: the acknowledgement for the seek that was actually live arrives
  // second and does nothing, because the earlier one consumed the latch.
  run liveSeekAckArrivesSecondAndDoesNothingTest =
    init
      .then(request_new_playlist(1))
      .then(load_succeeded_without_seek(1, TL_PAIR))
      .then(seek_resolves_on_timeline(1))
      .then(seek_resolves_on_timeline(3))
      .then(seek_applied)
      .then(seek_applied_ignored)
      .expect(and {
        s.seek_acks == 0,
        not(s.has_pending_seek),
        s.position == 3,
        not(seek_ack_matches_its_seek),
        playback_session_safety,
      })
}
