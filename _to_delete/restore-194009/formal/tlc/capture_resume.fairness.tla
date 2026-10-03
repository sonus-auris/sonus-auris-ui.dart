\* Fairness wrapper for TLC's temporal checks on `capture_resume`.
\*
\* WHY THIS FILE EXISTS. capture_resume.fm.toml records, under
\* `[verification] temporal_note`:
\*
\*   "liveness needs `quint verify --temporal`; weak fairness on the tick
\*    branches and on restart_start_succeeds is assumed and is NOT yet
\*    expressed in the module"
\*
\* This change is not permitted to modify capture_resume.qnt, so the fairness is
\* stated here instead, in a module that EXTENDS the compiled one.
\*
\* NOT EXECUTED, AND NOT PARSED. There was no toolchain available. The operator
\* names below are the names as they appear in the .qnt; whether
\* `quint compile --target=tlaplus` preserves them is an ASSUMPTION.
\* check-tlc.sh resolves @@INIT@@ and @@STEP@@ against the compiled module and
\* fails loudly if those are missing, but it cannot check the names below.
\*
\* check-tlc.sh substitutes @@MAIN@@, @@INIT@@ and @@STEP@@ before handing this
\* to TLC. Do not substitute them by hand.
---------------------------- MODULE @@MAIN@@_TLC ----------------------------
EXTENDS @@MAIN@@

TLCVars == << s >>

\* The watchdog is a `Timer.periodic`: it fires whether or not anything else
\* happens, so every one of its seven mutually-exclusive branches gets weak
\* fairness. Only one branch is enabled in any given state (they are guarded
\* disjointly on the coordinator's phase), so this is fairness on "the watchdog
\* tick happens", expressed branch by branch because the model has no single
\* tick action to attach it to.
WatchdogFairness ==
    /\ WF_TLCVars(tick_stands_down)
    /\ WF_TLCVars(tick_inside_grace)
    /\ WF_TLCVars(tick_interruption_did_not_resume)
    /\ WF_TLCVars(tick_resumed_within_grace)
    /\ WF_TLCVars(tick_resumed_then_stalled)
    /\ WF_TLCVars(tick_stall_detected)
    /\ WF_TLCVars(tick_quiet)

\* The consumer side of a resume request. `consumer_begins_restart` and
\* `restart_stop_disarms_guard` are the steps that carry a latched request
\* toward a restart; `restart_start_succeeds` is the one the manifest names.
\*
\* Deliberately NOT fair on `restart_start_fails`, `consumer_drops_request`,
\* `consumer_rate_limited`, `restart_stop_early_returns`, `capture_error_emits`,
\* `interruption_begin` or `plugin_self_resume`. Those are the failure and
\* environment actions, and three of them ARE the defects the model exists to
\* expose. Making any of them fair would hide the counterexample.
\*
\* REVIEW POINT -- `capture_eventually_recovers` says that whenever recording is
\* intended and the stream is dead, the stream eventually comes back. Under this
\* fairness the swallowed-start-failure defect
\* (app_controller.dart:3493-3494, `swallowed_restart_failure_reached`) can
\* still be exhibited, because `restart_start_fails` is not excluded -- it is
\* only not *required*. Check that the counterexample TLC produces is that one,
\* and not a stuttering artefact.
ConsumerFairness ==
    /\ WF_TLCVars(consumer_begins_restart)
    /\ WF_TLCVars(restart_stop_disarms_guard)
    /\ WF_TLCVars(restart_start_succeeds)
    /\ WF_TLCVars(rate_window_expires)

\* `interruption_eventually_ends` is about the iOS callback that
\* capture_resume_coordinator.dart:9-12 documents as "may never be delivered".
\* That is exactly what the property is testing, so `interruption_end_arms_grace`
\* and `interruption_end_while_latched` are deliberately NOT fair here. Expect
\* that property to be refuted; a pass would mean the fairness below is wrong.
Fairness == WatchdogFairness /\ ConsumerFairness

Spec == @@INIT@@ /\ [][@@STEP@@]_TLCVars /\ Fairness

=============================================================================
