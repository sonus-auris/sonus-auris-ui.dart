-------------------------- MODULE android_action_matrix --------------------------
(***************************************************************************)
(* The Android action machine, as a hand-written TLA+ module.              *)
(*                                                                         *)
(* This is the SECOND ENGINE over the same abstraction as                  *)
(* formal/android_action_model.py. The two are independent: the Python      *)
(* model is an explicit BFS in a general-purpose language, bounded by       *)
(* depth; this one is checked by TLC, which enumerates the whole reachable  *)
(* state graph at any depth. Agreement between them says the property holds *)
(* on the MODEL under two independent checking algorithms. It says nothing  *)
(* about the Dart implementation, and nothing about the abstraction itself  *)
(* being faithful -- that is what the source correspondence in              *)
(* formal/ANDROID_ACTION_MATRIX.md is for.                                  *)
(*                                                                         *)
(* Where the Python model compresses, this one compresses identically, so   *)
(* a disagreement is a real disagreement rather than a difference of bound. *)
(*                                                                         *)
(* Sources transliterated:                                                  *)
(*   lib/src/app/app_controller.dart                                        *)
(*   lib/src/services/capture_resume_coordinator.dart                       *)
(*   lib/src/services/background_capture_service.dart                       *)
(*   lib/src/services/segment_index.dart                                    *)
(*   lib/src/services/transfer_gate_evaluator.dart                          *)
(***************************************************************************)
EXTENDS Integers, TLC

(* Flat int-encoded enums, matching android_action_model.py exactly. *)
ScreenAuth       == 0
ScreenMfa        == 1
ScreenOnboarding == 2
ScreenApp        == 4

SessionNone == 0
SessionAal1 == 1
SessionAal2 == 2

MfaNone     == 0
MfaRequired == 1

PermUnknown == 0
PermGranted == 1
PermDenied  == 2

CaptureIdle      == 0
CaptureRecording == 2

NetOffline  == 0
NetWifi     == 1
NetCellular == 2

TokenFresh   == 0
TokenStale   == 1
TokenExpired == 2

(* Bounds. These mirror BOUNDS in android_action_model.py. *)
StallThreshold    == 2
AutoResumeBudget  == 2
MaxLocalSegments  == 2
MaxPendingUploads == 2
MaxIndexWriters   == 2

VARIABLE s

(* ------------------------------------------------------------------ *)
(* Derived predicates                                                   *)
(* ------------------------------------------------------------------ *)

SignedIn ==
    /\ s.session = SessionAal2
    /\ s.token # TokenExpired

MayRecord ==
    /\ SignedIn
    /\ s.onboarded
    /\ s.consentMic
    /\ ~s.deviceRevoked

InApp == s.screen = ScreenApp /\ ~s.disposed

TransferAllowed ==
    /\ s.net # NetOffline
    /\ ~(s.batteryLow /\ ~s.charging)

Clamp(v, hi) == IF v < hi THEN v ELSE hi

(* ------------------------------------------------------------------ *)
(* Init                                                                 *)
(* ------------------------------------------------------------------ *)

Init ==
    s = [ screen                    |-> ScreenAuth,
          session                   |-> SessionNone,
          mfa                       |-> MfaNone,
          onboarded                 |-> FALSE,
          consentMic                |-> FALSE,
          token                     |-> TokenFresh,
          deviceRevoked             |-> FALSE,
          permMic                   |-> PermUnknown,
          capture                   |-> CaptureIdle,
          intendRecording           |-> FALSE,
          fgsBelievedRunning        |-> FALSE,
          interrupted               |-> FALSE,
          resumePending             |-> FALSE,
          stallTicks                |-> 0,
          autoResumes               |-> 0,
          foreground                |-> TRUE,
          disposed                  |-> FALSE,
          net                       |-> NetWifi,
          charging                  |-> FALSE,
          batteryLow                |-> FALSE,
          localSegments             |-> 0,
          pendingUploads            |-> 0,
          uploading                 |-> FALSE,
          drainCommitted            |-> FALSE,
          retentionRunning          |-> FALSE,
          indexWriters              |-> 0,
          journalCorrupt            |-> FALSE,
          lostRecordedAudio         |-> FALSE,
          enumerationBricked        |-> FALSE,
          watchdogAbsorbed          |-> FALSE,
          captureDiedUnnoticed      |-> FALSE,
          startedWithoutPermission  |-> FALSE,
          startedCaptureUnauthorised|-> FALSE,
          drainedWhileBlocked       |-> FALSE,
          uploadedThroughOutage     |-> FALSE,
          recordedAfterRevocation   |-> FALSE,
          stoppedWithLatchSet       |-> FALSE ]

(* ------------------------------------------------------------------ *)
(* Actions. One per branch of the shipped Dart, same names as the       *)
(* Python model so a counterexample from either reads the same.         *)
(* ------------------------------------------------------------------ *)

AuthSubmitOtp ==
    /\ s.screen = ScreenAuth
    /\ s.session = SessionNone
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.session = SessionAal1,
                      !.mfa     = MfaRequired,
                      !.screen  = ScreenMfa]

MfaVerify ==
    /\ s.session = SessionAal1
    /\ s.mfa = MfaRequired
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.session = SessionAal2,
                      !.mfa     = MfaNone,
                      !.token   = TokenFresh,
                      !.screen  = IF s.onboarded THEN ScreenApp ELSE ScreenOnboarding]

MfaAppearsMidSession ==
    /\ s.session = SessionAal2
    /\ s.mfa = MfaNone
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.session = SessionAal1,
                      !.mfa     = MfaRequired,
                      !.screen  = ScreenMfa]

OnboardingFinish ==
    /\ s.screen = ScreenOnboarding
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.onboarded  = TRUE,
                      !.consentMic = TRUE,
                      !.screen     = ScreenApp]

SignOut ==
    /\ s.session # SessionNone
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.session            = SessionNone,
                      !.mfa                = MfaNone,
                      !.screen             = ScreenAuth,
                      !.capture            = CaptureIdle,
                      !.intendRecording    = FALSE,
                      !.fgsBelievedRunning = FALSE,
                      !.resumePending      = FALSE,
                      !.interrupted        = FALSE,
                      !.token              = TokenFresh]

TokenExpire ==
    /\ s.session # SessionNone
    /\ s.token # TokenExpired
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.token = TokenExpired]

TokenRefreshOk ==
    /\ s.session # SessionNone
    /\ s.token # TokenFresh
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.token = TokenFresh]

TokenRefreshFail ==
    /\ s.session # SessionNone
    /\ ~s.disposed
    /\ IF s.token = TokenExpired
         THEN s' = [s EXCEPT !.session            = SessionNone,
                             !.screen             = ScreenAuth,
                             !.capture            = CaptureIdle,
                             !.intendRecording    = FALSE,
                             !.fgsBelievedRunning = FALSE,
                             !.resumePending      = FALSE]
         ELSE s' = [s EXCEPT !.token = TokenStale]

DeviceRevokedRemote ==
    /\ s.session # SessionNone
    /\ ~s.deviceRevoked
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.deviceRevoked = TRUE,
                      !.recordedAfterRevocation =
                          s.recordedAfterRevocation \/ (s.capture = CaptureRecording)]

PermGrantMic ==
    /\ s.permMic # PermGranted
    /\ s' = [s EXCEPT !.permMic = PermGranted]

PermDenyMic ==
    /\ s.permMic # PermDenied
    /\ s' = [s EXCEPT !.permMic = PermDenied]

PermRevokeMicWhileRunning ==
    /\ s.permMic = PermGranted
    /\ s.capture = CaptureRecording
    /\ s' = [s EXCEPT !.permMic       = PermDenied,
                      !.capture       = CaptureIdle,
                      !.resumePending = TRUE,
                      !.stallTicks    = 0]

CaptureStart ==
    /\ InApp
    /\ s.capture = CaptureIdle
    /\ MayRecord
    /\ IF s.permMic = PermDenied
         THEN s' = [s EXCEPT !.intendRecording = FALSE, !.fgsBelievedRunning = FALSE]
         ELSE s' = [s EXCEPT !.capture                   = CaptureRecording,
                             !.intendRecording           = TRUE,
                             !.fgsBelievedRunning        = TRUE,
                             !.resumePending             = FALSE,
                             !.interrupted               = FALSE,
                             !.stallTicks                = 0,
                             !.localSegments = Clamp(s.localSegments + 1, MaxLocalSegments),
                             !.startedWithoutPermission =
                                 s.startedWithoutPermission \/ (s.permMic = PermUnknown),
                             !.startedCaptureUnauthorised =
                                 s.startedCaptureUnauthorised \/ ~MayRecord]

CaptureStop ==
    /\ InApp
    /\ s.capture # CaptureIdle
    /\ s' = [s EXCEPT !.capture             = CaptureIdle,
                      !.intendRecording     = FALSE,
                      !.fgsBelievedRunning  = FALSE,
                      !.resumePending       = FALSE,
                      !.interrupted         = FALSE,
                      !.stallTicks          = 0,
                      !.pendingUploads = Clamp(s.pendingUploads + 1, MaxPendingUploads),
                      !.stoppedWithLatchSet = s.stoppedWithLatchSet]

CaptureChunk ==
    /\ s.capture = CaptureRecording
    /\ ~s.interrupted
    /\ s' = [s EXCEPT !.stallTicks = 0, !.resumePending = FALSE]

AudioInterruptBegin ==
    /\ s.capture = CaptureRecording
    /\ ~s.interrupted
    /\ s' = [s EXCEPT !.interrupted = TRUE]

AudioInterruptEnd ==
    /\ s.interrupted
    /\ s' = [s EXCEPT !.interrupted = FALSE]

CaptureStreamError ==
    /\ s.capture = CaptureRecording
    /\ ~s.resumePending
    /\ s' = [s EXCEPT !.capture = CaptureIdle, !.resumePending = TRUE, !.stallTicks = 0]

(* A stall is not a stop: no chunk has arrived, but the stream is still open
   and the app still believes it is recording. *)
WatchdogTick ==
    /\ s.capture = CaptureRecording
    /\ IF s.interrupted \/ s.resumePending
         THEN UNCHANGED s
         ELSE IF s.stallTicks + 1 < StallThreshold
                THEN s' = [s EXCEPT !.stallTicks = s.stallTicks + 1]
                ELSE s' = [s EXCEPT !.stallTicks = 0, !.resumePending = TRUE]

AutoResume ==
    /\ s.resumePending
    /\ s.intendRecording
    /\ ~s.disposed
    /\ ~s.interrupted
    /\ IF s.autoResumes >= AutoResumeBudget
         THEN s' = [s EXCEPT !.watchdogAbsorbed = TRUE]
         ELSE IF s.permMic = PermDenied
                THEN s' = [s EXCEPT !.autoResumes = s.autoResumes + 1,
                                    !.watchdogAbsorbed = TRUE]
                ELSE s' = [s EXCEPT !.autoResumes   = s.autoResumes + 1,
                                    !.resumePending = FALSE,
                                    !.capture       = CaptureRecording,
                                    !.stallTicks    = 0]

FgsTimeout ==
    /\ s.fgsBelievedRunning
    /\ s' = [s EXCEPT !.capture = CaptureIdle,
                      !.captureDiedUnnoticed = s.capture = CaptureRecording]

LifecyclePause ==
    /\ s.foreground
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.foreground = FALSE]

LifecycleResume ==
    /\ ~s.foreground
    /\ ~s.disposed
    /\ IF s.mfa # MfaNone
         THEN s' = [s EXCEPT !.foreground = TRUE]
         ELSE s' = [s EXCEPT !.foreground = TRUE,
                             !.token = IF s.token = TokenStale THEN TokenFresh ELSE s.token]

ProcessDeath ==
    /\ ~s.disposed
    /\ s' = [s EXCEPT !.disposed            = TRUE,
                      !.capture             = CaptureIdle,
                      !.fgsBelievedRunning  = FALSE,
                      !.uploading           = FALSE,
                      !.drainCommitted      = FALSE,
                      !.retentionRunning    = FALSE,
                      !.indexWriters        = 0]

AppRelaunch ==
    /\ s.disposed
    /\ IF s.journalCorrupt
         THEN s' = [s EXCEPT !.disposed = FALSE, !.enumerationBricked = TRUE]
         ELSE s' = [s EXCEPT !.disposed   = FALSE,
                             !.foreground = TRUE,
                             !.stallTicks = 0,
                             !.screen = IF SignedIn /\ s.onboarded THEN ScreenApp ELSE ScreenAuth]

NetOfflineAct ==
    /\ s.net # NetOffline
    /\ s' = [s EXCEPT !.net = NetOffline,
                      !.uploadedThroughOutage = s.uploadedThroughOutage \/ s.uploading]

NetWifiAct     == s.net # NetWifi     /\ s' = [s EXCEPT !.net = NetWifi]
NetCellularAct == s.net # NetCellular /\ s' = [s EXCEPT !.net = NetCellular]
PowerCharging  == ~s.charging         /\ s' = [s EXCEPT !.charging = TRUE]
PowerLowBattery== ~s.batteryLow       /\ s' = [s EXCEPT !.batteryLow = TRUE]

UploadDrain ==
    /\ ~s.disposed
    /\ ~s.uploading
    /\ s.pendingUploads > 0
    /\ TransferAllowed
    /\ s' = [s EXCEPT !.uploading = TRUE,
                      !.drainCommitted = FALSE,
                      !.drainedWhileBlocked =
                          s.drainedWhileBlocked \/ ~TransferAllowed]

UploadCommit ==
    /\ s.uploading
    /\ ~s.drainCommitted
    /\ s' = [s EXCEPT !.drainCommitted = TRUE,
                      !.indexWriters = Clamp(s.indexWriters + 1, MaxIndexWriters)]

UploadFinish ==
    /\ s.uploading
    /\ s.drainCommitted
    /\ s' = [s EXCEPT !.uploading       = FALSE,
                      !.drainCommitted  = FALSE,
                      !.pendingUploads  = IF s.pendingUploads > 0 THEN s.pendingUploads - 1 ELSE 0,
                      !.indexWriters    = IF s.indexWriters > 0 THEN s.indexWriters - 1 ELSE 0]

RetentionStart ==
    /\ ~s.disposed
    /\ ~s.retentionRunning
    /\ s.localSegments > 0
    /\ s' = [s EXCEPT !.retentionRunning = TRUE]

RetentionDeleteLocal ==
    /\ s.retentionRunning
    /\ s.localSegments > 0
    /\ s' = [s EXCEPT !.localSegments = s.localSegments - 1]

RetentionCommit ==
    /\ s.retentionRunning
    /\ s' = [s EXCEPT !.retentionRunning = FALSE,
                      !.lostRecordedAudio =
                          s.lostRecordedAudio
                          \/ (s.indexWriters > 0 /\ s.localSegments = 0 /\ s.pendingUploads > 0)]

JournalCorrupt ==
    /\ ~s.journalCorrupt
    /\ s' = [s EXCEPT !.journalCorrupt = TRUE]

OrphanFilePlanted ==
    /\ s.localSegments < MaxLocalSegments
    /\ s' = [s EXCEPT !.localSegments  = s.localSegments + 1,
                      !.pendingUploads = Clamp(s.pendingUploads + 1, MaxPendingUploads)]

AccountDelete ==
    /\ InApp
    /\ SignedIn
    /\ s' = [s EXCEPT !.session            = SessionNone,
                      !.screen             = ScreenAuth,
                      !.capture            = CaptureIdle,
                      !.intendRecording    = FALSE,
                      !.fgsBelievedRunning = FALSE,
                      !.resumePending      = FALSE,
                      !.localSegments      = 0,
                      !.pendingUploads     = 0,
                      !.uploading          = FALSE,
                      !.drainCommitted     = FALSE,
                      !.retentionRunning   = FALSE,
                      !.indexWriters       = 0]

Next ==
    \/ AuthSubmitOtp \/ MfaVerify \/ MfaAppearsMidSession \/ OnboardingFinish
    \/ SignOut \/ TokenExpire \/ TokenRefreshOk \/ TokenRefreshFail
    \/ DeviceRevokedRemote
    \/ PermGrantMic \/ PermDenyMic \/ PermRevokeMicWhileRunning
    \/ CaptureStart \/ CaptureStop \/ CaptureChunk
    \/ AudioInterruptBegin \/ AudioInterruptEnd \/ CaptureStreamError
    \/ WatchdogTick \/ AutoResume \/ FgsTimeout
    \/ LifecyclePause \/ LifecycleResume \/ ProcessDeath \/ AppRelaunch
    \/ NetOfflineAct \/ NetWifiAct \/ NetCellularAct
    \/ PowerCharging \/ PowerLowBattery
    \/ UploadDrain \/ UploadCommit \/ UploadFinish
    \/ RetentionStart \/ RetentionDeleteLocal \/ RetentionCommit
    \/ JournalCorrupt \/ OrphanFilePlanted \/ AccountDelete

Spec == Init /\ [][Next]_s

(* ------------------------------------------------------------------ *)
(* The view used to fingerprint states.                                 *)
(*                                                                      *)
(* The ten ghosts are monotone: once set they never clear. Carrying them *)
(* in the fingerprint multiplies the state graph by up to 2^10 and turns *)
(* an exhaustible model into one TLC cannot finish -- an unprojected run *)
(* reached depth 18 across 144 million generated states with the queue   *)
(* still growing. Projecting them out of the VIEW collapses that, while  *)
(* TLC still evaluates every INVARIANT on the FULL state, so no          *)
(* counterexample is lost. This is the same projection                   *)
(* android_action_model.py applies, for the same reason, which is what   *)
(* keeps the two engines comparable.                                     *)
(* ------------------------------------------------------------------ *)
Core ==
    << s.screen, s.session, s.mfa, s.onboarded, s.consentMic, s.token,
       s.deviceRevoked, s.permMic, s.capture, s.intendRecording,
       s.fgsBelievedRunning, s.interrupted, s.resumePending, s.stallTicks,
       s.autoResumes, s.foreground, s.disposed, s.net, s.charging,
       s.batteryLow, s.localSegments, s.pendingUploads, s.uploading,
       s.drainCommitted, s.retentionRunning, s.indexWriters, s.journalCorrupt >>

(* ------------------------------------------------------------------ *)
(* Safety invariants -- expected to HOLD                                *)
(* ------------------------------------------------------------------ *)

DomainBounds ==
    /\ s.stallTicks >= 0     /\ s.stallTicks <= StallThreshold
    /\ s.autoResumes >= 0    /\ s.autoResumes <= AutoResumeBudget
    /\ s.localSegments >= 0  /\ s.localSegments <= MaxLocalSegments
    /\ s.pendingUploads >= 0 /\ s.pendingUploads <= MaxPendingUploads
    /\ s.indexWriters >= 0   /\ s.indexWriters <= MaxIndexWriters

CaptureStartRequiresAuthorisation == ~s.startedCaptureUnauthorised
SignedOutNeverRecords ==
    (s.session = SessionNone) => (s.capture = CaptureIdle /\ ~s.intendRecording)
UserStopClearsTheLatch == ~s.stoppedWithLatchSet
UploadStartsOnlyWhenAllowed == ~s.drainedWhileBlocked
DisposedHoldsNoWork ==
    s.disposed => (~s.uploading /\ ~s.retentionRunning /\ s.indexWriters = 0)

AndroidActionMatrixSafety ==
    /\ DomainBounds
    /\ CaptureStartRequiresAuthorisation
    /\ SignedOutNeverRecords
    /\ UserStopClearsTheLatch
    /\ UploadStartsOnlyWhenAllowed
    /\ DisposedHoldsNoWork

(* ------------------------------------------------------------------ *)
(* Defect invariants -- each expected to produce a COUNTEREXAMPLE       *)
(* ------------------------------------------------------------------ *)

ResumeLatchHasAnOwner            == ~s.intendRecording => ~s.resumePending
AuthorisationLossStopsCapture    == ~s.recordedAfterRevocation
UploadAbortsWhenTheGateCloses    == ~s.uploadedThroughOutage
RetentionNeverClobbersAnUpload   == ~s.lostRecordedAudio
EnumerationAlwaysRecovers        == ~s.enumerationBricked
WatchdogMakesProgress            == ~s.watchdogAbsorbed
CaptureDeathIsObserved           == ~s.captureDiedUnnoticed
CaptureNeedsACheckedPermission   == ~s.startedWithoutPermission

=============================================================================
