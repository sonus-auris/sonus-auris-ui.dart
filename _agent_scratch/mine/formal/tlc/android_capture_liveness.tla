------------------------ MODULE android_capture_liveness ------------------------
(***************************************************************************)
(* Does capture come back?                                                 *)
(*                                                                         *)
(* `android_action_matrix.tla` answers safety questions over the whole      *)
(* action alphabet. This module answers the one LIVENESS question that      *)
(* matters for an always-on recorder, over a deliberately small slice of    *)
(* the same machine: when the user intends to record and capture is not     *)
(* running, does capture eventually resume?                                 *)
(*                                                                         *)
(* Why a separate module. Liveness checking explores the behaviour graph    *)
(* rather than the state graph, so it is far more expensive, and TLC's      *)
(* VIEW -- which is what makes the full matrix exhaustible -- interacts     *)
(* badly with it. Dropping the ghosts and everything unrelated to capture   *)
(* leaves a model small enough to check exhaustively with fairness, which   *)
(* is the only way a temporal property means anything at all.               *)
(*                                                                         *)
(* THE FAIRNESS IS THE ARGUMENT. A temporal property with no fairness is    *)
(* vacuous (a run that simply stops satisfies nothing), and a property with *)
(* too much fairness is vacuously TRUE -- assume the fix and it holds. The  *)
(* fairness below is deliberately asymmetric and each choice is justified:  *)
(*                                                                         *)
(*   FAIR:     ConsumerRestarts, WatchdogFires, PluginDelivers,             *)(*
*)
(*             InterruptionEnds, RateWindowExpires                          *)
(*             -- these are timers and callbacks the platform runs on its   *)
(*                own. Assuming they eventually happen is assuming a        *)
(*                working device, not assuming the bug away.                *)
(*                                                                         *)
(*   NOT FAIR: RestartFails, MicRevoked, InterruptionBegins                 *)
(*             -- these are the environment and the failures under test.    *)
(*                Making them fair would force them to keep happening;      *)
(*                making them unfair lets the checker choose to stop them,  *)
(*                which is exactly the benign world in which capture SHOULD *)
(*                recover. If the property still fails there, the defect is *)
(*                in the app, not in an adversarial environment.            *)
(*                                                                         *)
(* Sources:                                                                 *)
(*   lib/src/services/capture_resume_coordinator.dart                       *)
(*   lib/src/app/app_controller.dart  (_handleAutoResume, :3468-3497)        *)
(***************************************************************************)
EXTENDS Integers

StallThreshold   == 2
AutoResumeBudget == 2

(***************************************************************************)
(* THE LATCH AND THE REQUEST ARE DIFFERENT THINGS, and conflating them is  *)
(* what hides this defect.                                                 *)
(*                                                                         *)
(*   latched  is the coordinator's `_resumePending`. Its job is to SUPPRESS *)
(*            further emissions: while it is set, every `tick` branch and   *)
(*            `onCaptureError` return early (capture_resume_coordinator     *)
(*            .dart:118). It is cleared only by start, stop, or notifyChunk.*)
(*                                                                         *)
(*   request  is a resume request that has been PUSHED onto `resumeRequests`*)
(*            and not yet handled. The consumer is a stream subscriber      *)
(*            (app_controller.dart:786), not a poller: it acts once, when   *)
(*            the event arrives, and never again for that event.            *)
(*                                                                         *)
(* So a consumer that handles a request and fails consumes the request but  *)
(* leaves the latch set -- and with the latch set the coordinator can never *)
(* emit another one. That is the whole of F3, and a model with a single     *)
(* `latched` variable cannot state it.                                      *)
(***************************************************************************)
VARIABLES
    recording,      \* the PCM stream is delivering
    intend,         \* _intendRecording
    interrupted,    \* _interruptionActive
    latched,        \* _resumePending -- suppresses further emissions
    request,        \* an emitted resume request the consumer has not handled
    stall,          \* ticks since the last chunk
    resumes,        \* auto-resumes spent in the current rate window
    micDenied       \* the runtime permission was revoked

vars ==
    << recording, intend, interrupted, latched, request, stall, resumes,
       micDenied >>

Init ==
    /\ recording   = TRUE
    /\ intend      = TRUE
    /\ interrupted = FALSE
    /\ latched     = FALSE
    /\ request     = FALSE
    /\ stall       = 0
    /\ resumes     = 0
    /\ micDenied   = FALSE

TypeOK ==
    /\ recording   \in BOOLEAN
    /\ intend      \in BOOLEAN
    /\ interrupted \in BOOLEAN
    /\ latched     \in BOOLEAN
    /\ request     \in BOOLEAN
    /\ micDenied   \in BOOLEAN
    /\ stall       \in 0..StallThreshold
    /\ resumes     \in 0..AutoResumeBudget

(* ---------------------------------------------------------------- *)
(* Environment -- deliberately NOT fair                              *)
(* ---------------------------------------------------------------- *)

InterruptionBegins ==
    /\ recording
    /\ ~interrupted
    /\ interrupted' = TRUE
    /\ UNCHANGED << recording, intend, latched, request, stall, resumes, micDenied >>

MicRevoked ==
    /\ recording
    /\ ~micDenied
    /\ ~latched
    /\ micDenied'  = TRUE
    /\ recording'  = FALSE
    /\ latched'    = TRUE
    /\ request'    = TRUE
    /\ stall'      = 0
    /\ UNCHANGED << intend, interrupted, resumes >>

StreamErrors ==
    /\ recording
    /\ ~latched
    /\ recording' = FALSE
    /\ latched'   = TRUE
    /\ request'   = TRUE
    /\ stall'     = 0
    /\ UNCHANGED << intend, interrupted, resumes, micDenied >>

(* ---------------------------------------------------------------- *)
(* Platform callbacks and timers -- fair                             *)
(* ---------------------------------------------------------------- *)

InterruptionEnds ==
    /\ interrupted
    /\ interrupted' = FALSE
    /\ UNCHANGED << recording, intend, latched, request, stall, resumes, micDenied >>

\* A PCM buffer arrives. This is the only thing that clears the latch while
\* capture is up, and it cannot arrive while capture is down.
PluginDelivers ==
    /\ recording
    /\ ~interrupted
    /\ stall'   = 0
    /\ latched' = FALSE
    /\ UNCHANGED << recording, intend, interrupted, request, resumes, micDenied >>

\* The one-second watchdog. A stall is not a stop: the stream is still open and
\* the app still believes it is recording, which is why the watchdog exists.
\* Note the `~latched` guard -- that is the early return at
\* capture_resume_coordinator.dart:118, and it is what makes the latch fatal.
WatchdogFires ==
    /\ recording
    /\ ~interrupted
    /\ ~latched
    /\ IF stall + 1 < StallThreshold
         THEN /\ stall'   = stall + 1
              /\ latched' = FALSE
              /\ request' = request
         ELSE /\ stall'   = 0
              /\ latched' = TRUE
              /\ request' = TRUE
    /\ UNCHANGED << recording, intend, interrupted, resumes, micDenied >>

\* The rate-limit window rolls over. `_maxAutoResumesPerMinute` is a sliding
\* 60-second window, so the budget does come back on its own.
RateWindowExpires ==
    /\ resumes > 0
    /\ resumes' = 0
    /\ UNCHANGED << recording, intend, interrupted, latched, request, stall, micDenied >>

\* The user re-grants the permission from Settings.
MicRegranted ==
    /\ micDenied
    /\ micDenied' = FALSE
    /\ UNCHANGED << recording, intend, interrupted, latched, request, stall, resumes >>

(* ---------------------------------------------------------------- *)
(* The consumer -- app_controller.dart:3468 _handleAutoResume        *)
(*                                                                   *)
(* Every branch CONSUMES the request. Only the success branch clears  *)
(* the latch, and it does so indirectly: the restart produces chunks, *)
(* and `notifyChunk` is what clears `_resumePending`.                 *)
(* ---------------------------------------------------------------- *)

ConsumerRateLimited ==
    /\ request
    /\ intend
    /\ resumes >= AutoResumeBudget
    /\ request' = FALSE
    /\ UNCHANGED << recording, intend, interrupted, latched, stall, resumes, micDenied >>

\* The restart throws -- the microphone check fails. The consumer catches it and
\* never tells the coordinator (app_controller.dart:3490).
ConsumerRestartFails ==
    /\ request
    /\ intend
    /\ resumes < AutoResumeBudget
    /\ micDenied
    /\ request' = FALSE
    /\ resumes' = resumes + 1
    /\ UNCHANGED << recording, intend, interrupted, latched, stall, micDenied >>

ConsumerRestarts ==
    /\ request
    /\ intend
    /\ resumes < AutoResumeBudget
    /\ ~micDenied
    /\ ~interrupted
    /\ resumes'   = resumes + 1
    /\ recording' = TRUE
    /\ latched'   = FALSE
    /\ request'   = FALSE
    /\ stall'     = 0
    /\ UNCHANGED << intend, interrupted, micDenied >>

Next ==
    \/ InterruptionBegins \/ MicRevoked \/ StreamErrors
    \/ InterruptionEnds \/ PluginDelivers \/ WatchdogFires \/ RateWindowExpires
    \/ ConsumerRateLimited \/ ConsumerRestartFails \/ ConsumerRestarts
    \/ MicRegranted

(***************************************************************************)
(* Strong fairness on the consumer, not weak.                              *)
(*                                                                         *)
(* WF would require the action to be CONTINUOUSLY enabled before it must be *)
(* taken, and an interruption that flickers on and off makes it only        *)
(* intermittently enabled -- so WF is satisfied by a behaviour in which the *)
(* consumer simply never runs. That is a modelling artefact, not a defect:  *)
(* the consumer is a stream subscriber and does act whenever a request is   *)
(* outstanding and the gate is open. SF says exactly that: an action        *)
(* infinitely often enabled is eventually taken.                            *)
(*                                                                         *)
(* Everything else stays weakly fair, and the three environment actions and *)
(* both consumer FAILURE branches stay unfair -- the checker is free to     *)
(* stop them, which is the benign world in which capture SHOULD recover.    *)
(***************************************************************************)
Fairness ==
    /\ SF_vars(ConsumerRestarts)
    /\ WF_vars(WatchdogFires)
    /\ WF_vars(PluginDelivers)
    /\ WF_vars(InterruptionEnds)
    /\ WF_vars(RateWindowExpires)
    /\ WF_vars(MicRegranted)

Spec == Init /\ [][Next]_vars /\ Fairness

(* ---------------------------------------------------------------- *)
(* Properties                                                        *)
(* ---------------------------------------------------------------- *)

\* EXPECTED TO HOLD. With the environment quiescent and the platform running,
\* a latch that is not blocked by anything is eventually consumed. This is the
\* control: if it fails, the fairness is wrong and nothing below means anything.
RequestIsEventuallyHandled ==
    []( request => <>(~request) )

\* EXPECTED TO FAIL -- this is F3 stated as liveness.
\* Whenever capture is intended and not delivering, capture comes back.
CaptureEventuallyRecovers ==
    [](  (intend /\ ~recording) => <>(recording) )

\* EXPECTED TO FAIL. The coordinator's latch is always eventually released, so
\* the watchdog can arm again. `notifyChunk` is the only thing that clears it,
\* and it cannot arrive while capture is down -- so a consumer branch that
\* consumes the request without restarting capture makes it permanent.
WatchdogCanAlwaysArmAgain == []( latched => <>(~latched) )

=============================================================================
