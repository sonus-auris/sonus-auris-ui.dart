#!/usr/bin/env python3
"""Executable model of the Android app's action state machine.

This is the `[procedures.android_action_matrix]` model of
`formal/android_action_matrix.fm.toml`, in the same slot and the same protocol
as `formal/retention_journal_model.py`: a self-verifying enumeration in Python
that doubles as an adapter oracle for the Dart harnesses.

Why Python as well as Quint. The Quint model (`formal/android_action_matrix.qnt`)
is checked symbolically and exhaustively by Apalache and TLC. This model is the
one that *runs here, now, with no toolchain* — and it is the one that generates
the sequence corpora the Dart tests replay, so the corpus and the checked model
are the same artefact rather than two things that agree by hand.

What it claims
--------------
The abstraction is the ORDER in which the app's actions may be taken and what
each does to a compressed state. It says nothing about pixels, timing, audio
content, or network payloads. Where a real quantity is compressed (a 6-second
stall threshold to three ticks, a 100-hour deadline to a boolean) that is
recorded in `[assumptions]` in the manifest and in `BOUNDS` below.

Every check raises explicitly rather than using `assert`, so running this under
`python3 -O` cannot silently disable the model.

Usage
-----
    python3 formal/android_action_model.py                  # verify, JSON report
    python3 formal/android_action_model.py --alphabet       # the action alphabet
    python3 formal/android_action_model.py --emit-corpus    # write test corpora
    python3 formal/android_action_model.py --fuzz 20000     # randomised search
    printf '%s\\n' '{"op":"replay","events":["PERM_GRANT_MIC","CAPTURE_START"]}' \\
      | python3 formal/android_action_model.py --json-stdin
"""

from __future__ import annotations

import argparse
import json
import pathlib
import random
import sys
from dataclasses import dataclass, replace
from typing import Callable, Iterable, NoReturn

SCHEMA_VERSION = 1
MODEL_ID = "sonus-android-action-matrix-v1"


class ModelViolation(RuntimeError):
    """An invariant failed, or the model was driven into an impossible shape."""


def fail(message: str) -> NoReturn:
    raise ModelViolation(message)


def require(condition: bool, message: str) -> None:
    if not condition:
        fail(message)


# ---------------------------------------------------------------------------
# Bounds. Each mirrors a real quantity; the right column is why the compression
# is sound for an ordering question.
# ---------------------------------------------------------------------------

BOUNDS: dict[str, object] = {
    # 6s stallThreshold over a 1s watchdog, compressed to two ticks. Two is the
    # smallest value that still distinguishes "the watchdog does not fire on the
    # first quiet tick" from "it fires immediately", which is the only property
    # about the threshold this model asserts. Three was the original value and
    # pushed `stop_while_latched_reached` to depth 8, out of the exhaustive bound.
    "stall_ticks": 2,
    "auto_resume_budget": 2,   # _maxAutoResumesPerMinute = 4, compressed
    "max_local_segments": 2,   # enough to have one uploading and one not
    "max_pending_uploads": 2,  # same
    "max_index_writers": 2,    # enough to expose read-modify-write interleaving
    "onboarding_steps": 4,     # 0..3, _lastStep = 3
    "settings_tabs": 4,        # Account, Capture, Intelligence, Delete account
    "destinations": 5,         # Home, Playback, Connections, Automation, Configure
}


# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

SCREEN_AUTH, SCREEN_MFA, SCREEN_ONBOARDING, SCREEN_VOICE_UNLOCK, SCREEN_APP = range(5)
SESSION_NONE, SESSION_AAL1, SESSION_AAL2 = range(3)
MFA_NONE, MFA_REQUIRED, MFA_ENROLL, MFA_CHECK_FAILED = range(4)
PERM_UNKNOWN, PERM_GRANTED, PERM_DENIED = range(3)
CAPTURE_IDLE, CAPTURE_STARTING, CAPTURE_RECORDING = range(3)
NET_OFFLINE, NET_WIFI, NET_CELLULAR = range(3)
TOKEN_FRESH, TOKEN_STALE, TOKEN_EXPIRED = range(3)
# `PlaybackPhase` (playback_session_policy.dart:22-38). `failed` is folded into
# STOPPED here: at this abstraction the two differ only in whether a message is
# shown, and the difference IS modelled -- exhaustively, with its own five-phase
# machine -- in formal/tlc/playback_session.tla. Modelling it twice at two
# fidelities would make a disagreement between the two uninformative.
PLAYBACK_STOPPED, PLAYBACK_LOADING, PLAYBACK_PLAYING, PLAYBACK_PAUSED = range(4)


@dataclass(frozen=True, slots=True)
class State:
    # --- navigation and identity -------------------------------------------
    screen: int = SCREEN_AUTH
    session: int = SESSION_NONE
    mfa: int = MFA_NONE
    onboarded: bool = False
    consent_mic: bool = False
    token: int = TOKEN_FRESH
    device_revoked: bool = False

    # --- permissions --------------------------------------------------------
    perm_mic: int = PERM_UNKNOWN
    perm_notif: int = PERM_UNKNOWN

    # --- capture ------------------------------------------------------------
    capture: int = CAPTURE_IDLE
    intend_recording: bool = False
    fgs_believed_running: bool = False
    interrupted: bool = False
    resume_pending: bool = False
    stall_ticks: int = 0
    auto_resumes: int = 0

    # --- lifecycle ----------------------------------------------------------
    foreground: bool = True
    disposed: bool = False

    # --- environment --------------------------------------------------------
    net: int = NET_WIFI
    charging: bool = False
    battery_low: bool = False
    storage_low: bool = False

    # --- storage and transfer ----------------------------------------------
    local_segments: int = 0
    pending_uploads: int = 0
    uploading: bool = False
    drain_committed: bool = False
    retention_running: bool = False
    index_writers: int = 0
    journal_corrupt: bool = False
    index_corrupt: bool = False

    # --- playback and modality ---------------------------------------------
    playback: int = PLAYBACK_STOPPED
    dialog_open: bool = False

    # --- ghosts. Monotone; they record that something irreversible happened. -
    lost_recorded_audio: bool = False       # F1
    enumeration_bricked: bool = False       # F2
    watchdog_absorbed: bool = False         # F3
    capture_died_unnoticed: bool = False    # FGS reclaimed, app still believes
    started_without_permission: bool = False
    started_capture_unauthorised: bool = False   # ghost; guard should prevent it
    drained_while_blocked: bool = False          # ghost; guard should prevent it
    uploaded_through_outage: bool = False        # ghost; a live drain outlives the link
    recorded_after_revocation: bool = False      # ghost; the mic outlives the account
    stopped_with_latch_set: bool = False         # ghost; guard should prevent it
    seeked_while_loading: bool = False           # ghost; the held-seek path
    played_without_local_audio: bool = False     # ghost; see the invariant


INIT = State()

# The ghosts are monotone, so carrying them in the dedup key multiplies the
# reachable set by 2**len(GHOST_FIELDS) and turns an exhaustible space into a
# truncated one. Projecting them out of the KEY -- while still evaluating every
# invariant on the un-projected successor, before projection -- keeps every
# counterexample and makes the search exhaustive. Each defect invariant here
# depends on one ghost being set by the step just taken, which is exactly what
# survives the projection.
GHOST_FIELDS: tuple[str, ...] = (
    "lost_recorded_audio",
    "enumeration_bricked",
    "watchdog_absorbed",
    "capture_died_unnoticed",
    "started_without_permission",
    "started_capture_unauthorised",
    "drained_while_blocked",
    "uploaded_through_outage",
    "recorded_after_revocation",
    "stopped_with_latch_set",
    "seeked_while_loading",
    "played_without_local_audio",
)

_GHOST_RESET = {name: False for name in GHOST_FIELDS}


def project(s: State) -> State:
    """The state with every ghost cleared: the dedup key of a core walk."""
    return replace(s, **_GHOST_RESET)


# ---------------------------------------------------------------------------
# Derived predicates. Each cites the production rule it abstracts.
# ---------------------------------------------------------------------------


def signed_in(s: State) -> bool:
    """`AppViewModel.isSignedIn`: AAL1 is deliberately NOT signed in
    (`app_view_model.dart:81`)."""
    return s.session == SESSION_AAL2 and s.token != TOKEN_EXPIRED


def may_record(s: State) -> bool:
    """`AuthenticatedCapturePolicy.mayRecord` plus the consent gate at
    `app_controller.dart:3194-3205`."""
    return signed_in(s) and s.onboarded and s.consent_mic and not s.device_revoked


def in_app(s: State) -> bool:
    return s.screen == SCREEN_APP and not s.disposed


def transfer_allowed(s: State) -> bool:
    """`TransferGateEvaluator.evaluate`: offline blocks; low battery blocks
    unless charging; unknown transport fails open."""
    if s.net == NET_OFFLINE:
        return False
    if s.battery_low and not s.charging:
        return False
    return True


def clamp(value: int, high: int) -> int:
    return value if value < high else high


# ---------------------------------------------------------------------------
# Actions. Each is (guard, effect) and names the Dart it transliterates.
# ---------------------------------------------------------------------------

Guard = Callable[[State], bool]
Effect = Callable[[State], State]
ACTIONS: dict[str, tuple[Guard, Effect]] = {}
ACTION_SOURCE: dict[str, str] = {}


def action(name: str, source: str) -> Callable[[Callable], Callable]:
    """Register an action. The decorated function returns None when disabled."""

    def register(fn: Callable[[State], State | None]) -> Callable:
        def guard(s: State) -> bool:
            return fn(s) is not None

        def effect(s: State) -> State:
            out = fn(s)
            if out is None:
                fail(f"{name} fired while disabled")
            return out

        ACTIONS[name] = (guard, effect)
        ACTION_SOURCE[name] = source
        return fn

    return register


# --- authentication ---------------------------------------------------------


@action("AUTH_REQUEST_OTP", "app_controller.dart:1600 requestSupabaseEmailOtp")
def _auth_request_otp(s: State) -> State | None:
    if s.screen != SCREEN_AUTH or s.session != SESSION_NONE or s.disposed:
        return None
    return s


@action("AUTH_SUBMIT_OTP", "app_controller.dart:1640 confirmSupabaseEmailOtp")
def _auth_submit_otp(s: State) -> State | None:
    if s.screen != SCREEN_AUTH or s.session != SESSION_NONE or s.disposed:
        return None
    # A first factor lands the session at AAL1 and raises the MFA gate.
    return replace(s, session=SESSION_AAL1, mfa=MFA_REQUIRED, screen=SCREEN_MFA)


@action("AUTH_RESEND_OTP", "supabase_auth_form.dart:190 Resend")
def _auth_resend(s: State) -> State | None:
    if s.screen != SCREEN_AUTH or s.session != SESSION_NONE or s.disposed:
        return None
    return s


@action("MFA_REFRESH", "app_controller.dart:1955 refreshMfaFactors")
def _mfa_refresh(s: State) -> State | None:
    if s.session == SESSION_NONE or s.disposed:
        return None
    if s.mfa == MFA_CHECK_FAILED:
        return replace(s, mfa=MFA_REQUIRED)
    return s


# The two transitions INTO the gate's failure and enrolment states. Without
# them `MFA_CHECK_FAILED` and `MFA_ENROLL` were declared, guarded against, and
# never written by any action -- so the recovery branches of MFA_REFRESH and
# MFA_ENROLL_TOTP below were dead, and `domain_bounds` was satisfied vacuously
# for two of the four values. Found by tool/action_catalog/check_engine_parity.py,
# which derives which fields each action can change and reported both actions as
# stutters. Production reaches both: app_controller.dart:2210 and :2219.
@action("MFA_ENROLLMENT_REQUIRED", "app_controller.dart:2210 _evaluateMfaGate -> enroll")
def _mfa_enrollment_required(s: State) -> State | None:
    """The gate ran and the account has no VERIFIED factor, so there is nothing
    to challenge -- the user must enrol one first (:2195, :2200)."""
    if s.session != SESSION_AAL1 or s.mfa != MFA_REQUIRED or s.disposed:
        return None
    return replace(s, mfa=MFA_ENROLL, screen=SCREEN_MFA)


@action("MFA_CHECK_FAILS", "app_controller.dart:2219 _markMfaCheckFailed")
def _mfa_check_fails(s: State) -> State | None:
    """Reading the factor list threw -- typically the network. Account access
    stays LOCKED (:2230): the app does not fail open. `MFA_REFRESH` is the only
    way out, which is what makes that action's recovery branch live."""
    if s.session != SESSION_AAL1 or s.disposed:
        return None
    if s.mfa not in (MFA_REQUIRED, MFA_ENROLL):
        return None
    return replace(s, mfa=MFA_CHECK_FAILED, screen=SCREEN_MFA)


@action("MFA_ENROLL_TOTP", "app_controller.dart:1968 enrollTotpFactor")
def _mfa_enroll_totp(s: State) -> State | None:
    if s.session != SESSION_AAL1 or s.mfa not in (MFA_ENROLL, MFA_REQUIRED):
        return None
    if s.disposed:
        return None
    return replace(s, mfa=MFA_REQUIRED)


@action("MFA_VERIFY", "app_controller.dart:2033 verifyMfaFactor")
def _mfa_verify(s: State) -> State | None:
    if s.session != SESSION_AAL1 or s.mfa != MFA_REQUIRED or s.disposed:
        return None
    # `_onSignedIn` is fired unawaited, so the gate clears before the remote
    # account sync finishes (app_controller.dart:2070).
    nxt = SCREEN_ONBOARDING if not s.onboarded else SCREEN_APP
    return replace(s, session=SESSION_AAL2, mfa=MFA_NONE, screen=nxt, token=TOKEN_FRESH)


@action("MFA_APPEARS_MID_SESSION", "app_controller.dart:2193 _refreshMfaChallengeState")
def _mfa_mid_session(s: State) -> State | None:
    if s.session != SESSION_AAL2 or s.mfa != MFA_NONE or s.disposed:
        return None
    return replace(s, session=SESSION_AAL1, mfa=MFA_REQUIRED, screen=SCREEN_MFA)


@action("SIGN_OUT", "app_controller.dart:1479 signOutSupabase")
def _sign_out(s: State) -> State | None:
    if s.session == SESSION_NONE or s.disposed:
        return None
    # `_applySignedOutCaptureChoice(keepRecording: false)` stops capture.
    return replace(
        s,
        session=SESSION_NONE,
        mfa=MFA_NONE,
        screen=SCREEN_AUTH,
        capture=CAPTURE_IDLE,
        intend_recording=False,
        fgs_believed_running=False,
        resume_pending=False,
        interrupted=False,
        token=TOKEN_FRESH,
    )


@action("TOKEN_REFRESH_OK", "app_controller.dart:3015 _supabaseRefreshTimer")
def _token_refresh_ok(s: State) -> State | None:
    if s.session == SESSION_NONE or s.token == TOKEN_FRESH or s.disposed:
        return None
    return replace(s, token=TOKEN_FRESH)


@action("TOKEN_REFRESH_FAIL", "app_controller.dart:2996 refresh failure path")
def _token_refresh_fail(s: State) -> State | None:
    if s.session == SESSION_NONE or s.disposed:
        return None
    if s.token == TOKEN_EXPIRED:
        # An expired token that fails to refresh invalidates the session, which
        # stops capture (`_invalidateSupabaseSession` -> signed-out choice).
        return replace(
            s,
            session=SESSION_NONE,
            screen=SCREEN_AUTH,
            capture=CAPTURE_IDLE,
            intend_recording=False,
            fgs_believed_running=False,
            resume_pending=False,
        )
    return replace(s, token=TOKEN_STALE)


@action("TOKEN_EXPIRE", "supabase tokens live about an hour")
def _token_expire(s: State) -> State | None:
    if s.session == SESSION_NONE or s.token == TOKEN_EXPIRED or s.disposed:
        return None
    return replace(s, token=TOKEN_EXPIRED)


@action("DEVICE_REVOKED_REMOTE", "app_controller.dart:2290 heartbeat sees revokedAt")
def _device_revoked(s: State) -> State | None:
    if s.session == SESSION_NONE or s.device_revoked or s.disposed:
        return None
    # `_heartbeatDevices` cancels the timer and closes both presence clients.
    # It does not stop capture: the microphone outlives the account's authority.
    return replace(
        s,
        device_revoked=True,
        recorded_after_revocation=s.recorded_after_revocation
        or s.capture == CAPTURE_RECORDING,
    )


# --- onboarding and consent -------------------------------------------------


@action("CONSENT_TOGGLE", "main.dart:1211 consent SwitchListTile")
def _consent_toggle(s: State) -> State | None:
    if s.screen != SCREEN_ONBOARDING or s.disposed:
        return None
    return s


@action("ONBOARDING_FINISH", "app_controller.dart:1282 completeOnboarding")
def _onboarding_finish(s: State) -> State | None:
    if s.screen != SCREEN_ONBOARDING or s.disposed:
        return None
    # Microphone consent is mandatory; the guard throws rather than returning.
    return replace(s, onboarded=True, consent_mic=True, screen=SCREEN_APP)


@action("PERM_REQUEST_TRIGGERS", "app_controller.dart:1228 requestContextTriggerPermissions")
def _perm_request_triggers(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


# --- permissions ------------------------------------------------------------


@action("PERM_GRANT_MIC", "adb shell pm grant android.permission.RECORD_AUDIO")
def _perm_grant_mic(s: State) -> State | None:
    if s.perm_mic == PERM_GRANTED:
        return None
    return replace(s, perm_mic=PERM_GRANTED)


@action("PERM_DENY_MIC", "the runtime prompt is declined")
def _perm_deny_mic(s: State) -> State | None:
    if s.perm_mic == PERM_DENIED:
        return None
    return replace(s, perm_mic=PERM_DENIED)


@action("PERM_REVOKE_MIC_WHILE_RUNNING", "Settings toggles the mic off mid-capture")
def _perm_revoke_mic(s: State) -> State | None:
    if s.perm_mic != PERM_GRANTED or s.capture != CAPTURE_RECORDING:
        return None
    # The stream errors; the coordinator asks for a resume it cannot satisfy.
    return replace(
        s,
        perm_mic=PERM_DENIED,
        capture=CAPTURE_IDLE,
        resume_pending=True,
        stall_ticks=0,
    )


@action("PERM_GRANT_NOTIF", "adb shell pm grant android.permission.POST_NOTIFICATIONS")
def _perm_grant_notif(s: State) -> State | None:
    if s.perm_notif == PERM_GRANTED:
        return None
    return replace(s, perm_notif=PERM_GRANTED)


# --- capture ----------------------------------------------------------------


@action("CAPTURE_START", "app_controller.dart:3193 startRecording")
def _capture_start(s: State) -> State | None:
    if not in_app(s) or s.capture != CAPTURE_IDLE:
        return None
    if not may_record(s):
        # The two early returns at app_controller.dart:3194-3205.
        return None
    if s.perm_mic == PERM_DENIED:
        # `SegmentRecorder.start` throws; the FGS it just started is unwound.
        return replace(s, intend_recording=False, fgs_believed_running=False)
    started_blind = s.perm_mic == PERM_UNKNOWN
    return replace(
        s,
        started_capture_unauthorised=s.started_capture_unauthorised or not may_record(s),
        capture=CAPTURE_RECORDING,
        intend_recording=True,
        fgs_believed_running=True,
        resume_pending=False,
        interrupted=False,
        stall_ticks=0,
        local_segments=clamp(s.local_segments + 1, BOUNDS["max_local_segments"]),
        started_without_permission=s.started_without_permission or started_blind,
    )


@action("CAPTURE_STOP", "app_controller.dart:3267 stopRecording")
def _capture_stop(s: State) -> State | None:
    if not in_app(s) or s.capture == CAPTURE_IDLE:
        return None
    stopped = replace(
        s,
        capture=CAPTURE_IDLE,
        intend_recording=False,
        fgs_believed_running=False,
        resume_pending=False,
        interrupted=False,
        stall_ticks=0,
        pending_uploads=clamp(s.pending_uploads + 1, BOUNDS["max_pending_uploads"]),
    )
    # The ghost records the OUTCOME, not the intent: it is set only if a latch
    # survived the stop. With `resume_pending=False` above it never can, which is
    # what `user_stop_clears_the_latch` asserts and what the negation test in that
    # invariant's docstring removes.
    return replace(
        stopped,
        stopped_with_latch_set=s.stopped_with_latch_set or stopped.resume_pending,
    )


@action("CAPTURE_RESTART", "app_controller.dart:3453 restartRecording")
def _capture_restart(s: State) -> State | None:
    if not in_app(s) or s.capture != CAPTURE_RECORDING:
        return None
    stopped = _capture_stop(s)
    if stopped is None:
        return None
    started = _capture_start(stopped)
    return started if started is not None else stopped


@action("CAPTURE_TOGGLE_HQ", "app_controller.dart:3397 toggleHighQualityRecording")
def _capture_toggle_hq(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("CAPTURE_CONFIRM", "app_controller.dart:3817 confirmRecording")
def _capture_confirm(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("CAPTURE_SEND_ALERT", "app_controller.dart:3803 sendManualAlert")
def _capture_send_alert(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("CAPTURE_CHUNK", "segment_recorder.dart:749 _handlePcmBytes -> notifyChunk")
def _capture_chunk(s: State) -> State | None:
    if s.capture != CAPTURE_RECORDING or s.interrupted:
        return None
    return replace(s, stall_ticks=0, resume_pending=False)


@action("AUDIO_INTERRUPT_BEGIN", "capture_resume_coordinator.dart:86 onInterruptionBegin")
def _interrupt_begin(s: State) -> State | None:
    if s.capture != CAPTURE_RECORDING or s.interrupted:
        return None
    return replace(s, interrupted=True)


@action("AUDIO_INTERRUPT_END", "capture_resume_coordinator.dart:96 onInterruptionEnd")
def _interrupt_end(s: State) -> State | None:
    if not s.interrupted:
        return None
    return replace(s, interrupted=False)


@action("CAPTURE_STREAM_ERROR", "segment_recorder.dart:268 stream onError")
def _stream_error(s: State) -> State | None:
    if s.capture != CAPTURE_RECORDING or s.resume_pending:
        return None
    return replace(s, capture=CAPTURE_IDLE, resume_pending=True, stall_ticks=0)


@action("WATCHDOG_TICK", "segment_recorder.dart:664 one-second periodic watchdog")
def _watchdog_tick(s: State) -> State | None:
    if s.capture != CAPTURE_RECORDING:
        return None
    if s.interrupted or s.resume_pending:
        # The early return at capture_resume_coordinator.dart:118.
        return s
    ticks = s.stall_ticks + 1
    if ticks < BOUNDS["stall_ticks"]:
        return replace(s, stall_ticks=ticks)
    # A stall is not a stop. No chunk has arrived for `stallThreshold`, but the
    # `record` plugin's stream is still open and the app still believes it is
    # recording -- that gap is exactly what the watchdog exists to close. Only
    # `CAPTURE_STREAM_ERROR` actually takes capture down.
    return replace(s, stall_ticks=0, resume_pending=True)


@action("AUTO_RESUME", "app_controller.dart:3468 _handleAutoResume")
def _auto_resume(s: State) -> State | None:
    if not s.resume_pending or not s.intend_recording or s.disposed:
        return None
    if s.interrupted:
        # `_handleAutoResume` restarts capture; doing so during an interruption
        # is the restart the coordinator's early return exists to avoid.
        return None
    if s.auto_resumes >= BOUNDS["auto_resume_budget"]:
        # The budget is exhausted. `_intendRecording` stays true and the latch
        # stays set, so every later request re-enters and is suppressed again:
        # the watchdog is absorbed for the rest of the session.
        return replace(s, watchdog_absorbed=True)
    if s.perm_mic == PERM_DENIED:
        # restartRecording throws; the consumer swallows it and never tells the
        # coordinator, so the latch is never cleared (F3).
        return replace(
            s,
            auto_resumes=s.auto_resumes + 1,
            watchdog_absorbed=True,
        )
    return replace(
        s,
        auto_resumes=s.auto_resumes + 1,
        resume_pending=False,
        capture=CAPTURE_RECORDING,
        stall_ticks=0,
    )


@action("FGS_TIMEOUT", "background_capture_service.dart:254 onDestroy(isTimeout:true)")
def _fgs_timeout(s: State) -> State | None:
    if not s.fgs_believed_running:
        return None
    # `foreground-stopped` is sent to the main isolate and nothing handles it
    # (`_onTaskData` only matches `foreground-notification-pressed`), so the app
    # keeps believing capture is protected.
    return replace(
        s,
        capture=CAPTURE_IDLE,
        capture_died_unnoticed=s.capture == CAPTURE_RECORDING,
    )


# --- lifecycle --------------------------------------------------------------


@action("LIFECYCLE_PAUSE", "main.dart:216 didChangeAppLifecycleState paused")
def _lifecycle_pause(s: State) -> State | None:
    if not s.foreground or s.disposed:
        return None
    return replace(s, foreground=False, dialog_open=False)


@action("LIFECYCLE_RESUME", "main.dart:222 resumed -> refreshSupabaseSessionForAppResume")
def _lifecycle_resume(s: State) -> State | None:
    if s.foreground or s.disposed:
        return None
    out = replace(s, foreground=True)
    if s.mfa != MFA_NONE:
        # The resume path returns early when any MFA flag is set, so sockets and
        # the refresh timer are NOT re-armed (app_controller.dart:3052).
        return out
    return replace(out, token=TOKEN_FRESH if s.token == TOKEN_STALE else s.token)


@action("PROCESS_DEATH", "adb shell am kill; the UI isolate goes away")
def _process_death(s: State) -> State | None:
    if s.disposed:
        return None
    return replace(
        s,
        disposed=True,
        capture=CAPTURE_IDLE,
        fgs_believed_running=False,
        uploading=False,
        drain_committed=False,
        retention_running=False,
        index_writers=0,
        dialog_open=False,
        playback=PLAYBACK_STOPPED,
    )


@action("APP_RELAUNCH", "the launcher icon is tapped after a kill")
def _app_relaunch(s: State) -> State | None:
    if not s.disposed:
        return None
    if s.journal_corrupt:
        # `_readRetentionTombstones` throws from every `loadSegments()`, for the
        # life of the install. Enumeration never recovers (F2).
        return replace(s, disposed=False, enumeration_bricked=True)
    screen = SCREEN_APP if (signed_in(s) and s.onboarded) else SCREEN_AUTH
    return replace(s, disposed=False, screen=screen, foreground=True, stall_ticks=0)


# --- environment ------------------------------------------------------------


@action("NET_OFFLINE", "adb shell svc data disable; svc wifi disable")
def _net_offline(s: State) -> State | None:
    if s.net == NET_OFFLINE:
        return None
    # A drain already past its gate check keeps running: `_drainUploads`
    # evaluates the transfer gate once, at :4498, and never re-reads it.
    return replace(
        s,
        net=NET_OFFLINE,
        uploaded_through_outage=s.uploaded_through_outage or s.uploading,
    )


@action("NET_WIFI", "adb shell svc wifi enable")
def _net_wifi(s: State) -> State | None:
    if s.net == NET_WIFI:
        return None
    return replace(s, net=NET_WIFI)


@action("NET_CELLULAR", "adb shell svc data enable")
def _net_cellular(s: State) -> State | None:
    if s.net == NET_CELLULAR:
        return None
    return replace(s, net=NET_CELLULAR)


@action("POWER_LOW_BATTERY", "adb shell dumpsys battery set level 5")
def _power_low(s: State) -> State | None:
    if s.battery_low:
        return None
    return replace(s, battery_low=True)


@action("POWER_CHARGING", "adb shell dumpsys battery set ac 1")
def _power_charging(s: State) -> State | None:
    if s.charging:
        return None
    return replace(s, charging=True)


@action("STORAGE_LOW", "free space drops below the 2 GiB floor")
def _storage_low(s: State) -> State | None:
    if s.storage_low:
        return None
    return replace(s, storage_low=True)


# --- uploads and retention --------------------------------------------------


@action("UPLOAD_DRAIN", "app_controller.dart:4180 requestUploadDrain")
def _upload_drain(s: State) -> State | None:
    if s.disposed or s.uploading:
        return None
    if s.pending_uploads == 0 or not transfer_allowed(s):
        return None
    # `_drainUploads` guards on `_isUploading.value` at :4486 but only sets it at
    # :4542, after four awaits. Between the two, a second drain can enter.
    return replace(
        s,
        uploading=True,
        drain_committed=False,
        drained_while_blocked=s.drained_while_blocked or not transfer_allowed(s),
    )


@action("UPLOAD_COMMIT", "app_controller.dart:4605 _replaceSegment persists the result")
def _upload_commit(s: State) -> State | None:
    if not s.uploading or s.drain_committed:
        return None
    # Read-modify-write of the whole segment index across an await.
    return replace(
        s,
        drain_committed=True,
        index_writers=clamp(s.index_writers + 1, BOUNDS["max_index_writers"]),
    )


@action("UPLOAD_FINISH", "the drain's finally clears _isUploading")
def _upload_finish(s: State) -> State | None:
    if not s.uploading or not s.drain_committed:
        return None
    return replace(
        s,
        uploading=False,
        drain_committed=False,
        pending_uploads=max(0, s.pending_uploads - 1),
        index_writers=max(0, s.index_writers - 1),
    )


@action("UPLOAD_RETRY", "app_controller.dart:4188 retryPendingBackups")
def _upload_retry(s: State) -> State | None:
    if not in_app(s) or s.pending_uploads == 0 or not transfer_allowed(s):
        return None
    return s


@action("RETENTION_START", "app_controller.dart:5464 _enforceRetention")
def _retention_start(s: State) -> State | None:
    if s.disposed or s.retention_running:
        return None
    if s.local_segments == 0:
        return None
    # No single-flight guard exists: five call sites can enter concurrently.
    return replace(s, retention_running=True)


@action("RETENTION_DELETE_LOCAL", "segment_index.dart:330 tombstone then delete")
def _retention_delete(s: State) -> State | None:
    if not s.retention_running or s.local_segments == 0:
        return None
    remaining = s.local_segments - 1
    return replace(
        s,
        local_segments=remaining,
        # Retention does not consult the playback session, and the session does
        # not re-check its files. Deleting the last local segment while
        # something is loaded or loading leaves a playlist with nothing behind
        # it. Recorded as a ghost so the claim is tested rather than asserted.
        played_without_local_audio=(
            s.played_without_local_audio
            or (remaining == 0 and s.playback != PLAYBACK_STOPPED)
        ),
    )


@action("RETENTION_COMMIT", "app_controller.dart:5517 _segments.add(segments)")
def _retention_commit(s: State) -> State | None:
    if not s.retention_running:
        return None
    # If an upload commit is in flight, this write is based on a list read
    # before it and silently reverts the freshly persisted remoteKey -- while
    # the local file is already gone. That is unrecoverable loss (F1).
    clobbered = s.index_writers > 0 and s.local_segments == 0 and s.pending_uploads > 0
    return replace(
        s,
        retention_running=False,
        lost_recorded_audio=s.lost_recorded_audio or clobbered,
    )


@action("RETENTION_CLEANUP", "app_controller.dart:4225 runRetentionCleanupNow")
def _retention_cleanup(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("EXPORT_LOCAL", "app_controller.dart:4239 exportLocalCopy")
def _export_local(s: State) -> State | None:
    if not in_app(s) or s.local_segments == 0:
        return None
    return s


# --- playback ---------------------------------------------------------------


# Every `play*` method builds a NEW playlist, which is asynchronous: the
# session enters `loading` and the result arrives later. That gap is the whole
# point of the generation discipline in playback_session_policy.dart, and it is
# why these three are modelled as entering LOADING rather than PLAYING -- a
# model in which playback starts instantly cannot order anything against a load
# in flight.
@action("PLAY_WINDOW", "app_controller.dart:3499 playLocalWindow")
def _play_window(s: State) -> State | None:
    if not in_app(s) or s.local_segments == 0:
        return None
    return replace(s, playback=PLAYBACK_LOADING)


@action("PLAY_RANGE", "app_controller.dart:3504 playRange")
def _play_range(s: State) -> State | None:
    if not in_app(s) or s.local_segments == 0:
        return None
    return replace(s, playback=PLAYBACK_LOADING)


@action("PLAY_SEGMENT", "app_controller.dart:3529 playSegment")
def _play_segment(s: State) -> State | None:
    """Tapping one row in the clip list. Supersedes anything in flight, which
    is what makes it interesting to order against PLAY_WINDOW and PLAY_RANGE."""
    if not in_app(s) or s.local_segments == 0:
        return None
    return replace(s, playback=PLAYBACK_LOADING)


@action("PLAYBACK_LOAD_LANDS", "playback_service.dart:235 loadSucceeded")
def _playback_load_lands(s: State) -> State | None:
    if s.playback != PLAYBACK_LOADING:
        return None
    # A load always starts playing: there is no request that loads without
    # playing (playback_session_policy.dart:317-320).
    return replace(s, playback=PLAYBACK_PLAYING)


@action("PLAYBACK_LOAD_FAILS", "playback_service.dart:225 loadFailed")
def _playback_load_fails(s: State) -> State | None:
    """Includes the EMPTY-playlist case: playback_session_policy.dart:295 turns
    a successful load of an empty timeline into a failure, which is what stops
    the session becoming a trap. See formal/tlc/playback_session.tla."""
    if s.playback != PLAYBACK_LOADING:
        return None
    return replace(s, playback=PLAYBACK_STOPPED)


@action("PLAYBACK_PAUSE", "app_controller.dart:3524 pausePlayback")
def _playback_pause(s: State) -> State | None:
    if not in_app(s) or s.playback != PLAYBACK_PLAYING:
        return None
    return replace(s, playback=PLAYBACK_PAUSED)


@action("PLAYBACK_RESUME", "app_controller.dart:3538 resumePlayback")
def _playback_resume(s: State) -> State | None:
    """`PlaybackSessionPolicy.play` (:436-444): paused -> playing only. Distinct
    from the `play*` methods, which each build a new playlist."""
    if not in_app(s) or s.playback != PLAYBACK_PAUSED:
        return None
    return replace(s, playback=PLAYBACK_PLAYING)


@action("PLAYBACK_SEEK", "app_controller.dart:3534 seekPlayback")
def _playback_seek(s: State) -> State | None:
    """`PlaybackSessionState.canSeek` (:202): loaded OR loading. Seeking while
    loading is deliberately NOT refused -- the target is held and applied when
    the load lands -- so this is enabled in three of the four phases. Where the
    seek LANDS, and the latch that stops the scrubber snapping back, are
    modelled in formal/tlc/playback_session.tla; here only the ordering is."""
    if not in_app(s) or s.playback == PLAYBACK_STOPPED:
        return None
    return replace(
        s, seeked_while_loading=s.seeked_while_loading or s.playback == PLAYBACK_LOADING
    )


@action("PLAYBACK_STOP", "app_controller.dart:3526 stopPlayback")
def _playback_stop(s: State) -> State | None:
    if not in_app(s) or s.playback == PLAYBACK_STOPPED:
        return None
    return replace(s, playback=PLAYBACK_STOPPED)


@action("SAVE_RANGE_PERMANENT", "app_controller.dart:3553 saveRangePermanently")
def _save_range(s: State) -> State | None:
    if not in_app(s) or s.local_segments == 0:
        return None
    return s


# --- navigation and configuration ------------------------------------------


@action("NAV_DESTINATION", "main.dart:1680 _selectDestination")
def _nav_destination(s: State) -> State | None:
    if not in_app(s):
        return None
    # Which destination is selected carries no ordering information, so the
    # model deliberately does not track it: NAV_DESTINATION is a stutter whose
    # only role is to appear in orders alongside everything else.
    return s


@action("SETTINGS_TAB_SELECT", "main.dart:2944 _SettingsTabButton")
def _settings_tab(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("CONFIG_EDIT_IMMEDIATE", "app_controller.dart:1088 saveConfig on every change")
def _config_immediate(s: State) -> State | None:
    if not in_app(s):
        return None
    # saveConfig reads `_config.valueOrNull`, awaits, then publishes: two
    # overlapping saves interleave and the last writer wins wholesale.
    return s


@action("CONFIG_EDIT_DEFERRED", "main.dart:5696 local setState until Save Configuration")
def _config_deferred(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("CONFIG_SAVE", "main.dart:3012 Save Configuration")
def _config_save(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("DIALOG_OPEN", "showDialog; every destructive path opens one first")
def _dialog_open(s: State) -> State | None:
    if not in_app(s) or s.dialog_open:
        return None
    return replace(s, dialog_open=True)


@action("DIALOG_ANSWER", "Navigator.pop with the dialog's answer")
def _dialog_answer(s: State) -> State | None:
    if not s.dialog_open:
        return None
    return replace(s, dialog_open=False)


@action("MESSAGE_DISMISS", "app_controller.dart:4255 clearMessage")
def _message_dismiss(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("CONSENT_BANNER_ACCEPT", "app_controller.dart:999 acceptContextConsent")
def _consent_accept(s: State) -> State | None:
    if not in_app(s) or s.capture == CAPTURE_RECORDING:
        return None
    return s


@action("CONSENT_BANNER_DISMISS", "app_controller.dart:1015 dismissContextConsent")
def _consent_dismiss(s: State) -> State | None:
    if not in_app(s):
        return None
    return s


@action("NOTIFICATION_TAP", "the persistent capture notification is tapped")
def _notification_tap(s: State) -> State | None:
    if not s.fgs_believed_running:
        return None
    return replace(s, foreground=True)


# --- destructive account actions -------------------------------------------


@action("DEVICE_REVOKE", "app_controller.dart:2328 revokeAccountDevice")
def _device_revoke(s: State) -> State | None:
    if not in_app(s) or not signed_in(s):
        return None
    return replace(s, device_revoked=True)


@action("ACCOUNT_DELETE", "app_controller.dart:1420 deleteAccount")
def _account_delete(s: State) -> State | None:
    if not in_app(s) or not signed_in(s):
        return None
    return replace(
        s,
        session=SESSION_NONE,
        screen=SCREEN_AUTH,
        capture=CAPTURE_IDLE,
        intend_recording=False,
        fgs_believed_running=False,
        resume_pending=False,
        playback=PLAYBACK_STOPPED,
        local_segments=0,
        pending_uploads=0,
        uploading=False,
        drain_committed=False,
        retention_running=False,
        index_writers=0,
    )


# --- hostile inputs ---------------------------------------------------------


@action("JOURNAL_CORRUPT", "segment_index.dart:547 StateError on a corrupt journal")
def _journal_corrupt(s: State) -> State | None:
    if s.journal_corrupt:
        return None
    return replace(s, journal_corrupt=True)


@action("INDEX_CORRUPT", "segment_index.dart:72 quarantine and recover")
def _index_corrupt(s: State) -> State | None:
    if s.index_corrupt:
        return None
    # Quarantined and recovered: the list silently becomes empty, no message.
    return replace(s, index_corrupt=True, local_segments=0)


@action("ORPHAN_FILE_PLANTED", "segment_index.dart:177 recoverOrphanedLocalSegments")
def _orphan_planted(s: State) -> State | None:
    if s.local_segments >= BOUNDS["max_local_segments"]:
        return None
    return replace(
        s,
        local_segments=s.local_segments + 1,
        pending_uploads=clamp(s.pending_uploads + 1, BOUNDS["max_pending_uploads"]),
    )


@action("IDLE", "the model's stutter step")
def _idle(s: State) -> State | None:
    return s


# ---------------------------------------------------------------------------
# Invariants. Split exactly as the repo's Quint models are: those expected to
# hold, and those expected to produce a counterexample because the shipped code
# has the defect they name.
# ---------------------------------------------------------------------------


def domain_bounds(s: State) -> tuple[bool, bool]:
    """(antecedent held, consequent held). Structural; always evaluated."""
    ok = (
        0 <= s.screen <= 4
        and 0 <= s.session <= 2
        and 0 <= s.mfa <= 3
        and 0 <= s.perm_mic <= 2
        and 0 <= s.capture <= 2
        and 0 <= s.net <= 2
        and 0 <= s.token <= 2
        and 0 <= s.playback <= 3
        and 0 <= s.stall_ticks <= BOUNDS["stall_ticks"]
        and 0 <= s.auto_resumes <= BOUNDS["auto_resume_budget"]
        and 0 <= s.local_segments <= BOUNDS["max_local_segments"]
        and 0 <= s.pending_uploads <= BOUNDS["max_pending_uploads"]
        and 0 <= s.index_writers <= BOUNDS["max_index_writers"]
    )
    return True, ok


def capture_start_requires_authorisation(s: State) -> tuple[bool, bool]:
    """Capture is never *started* without an AAL2 session and microphone consent.

    Stated over the start EVENT, not over the state. Whether capture may keep
    running once authorisation is withdrawn is a different proposition and lives
    in `authorisation_loss_stops_capture` below, among the defect invariants.

    HONESTLY STRUCTURAL: no reachable state falsifies this, because
    `CAPTURE_START`'s guard is `may_record(s)`, which is
    `AuthenticatedCapturePolicy.mayRecord` plus the consent check at
    `app_controller.dart:3194-3205`. The guard is the proof. NEGATION TEST: drop
    `if not may_record(s): return None` from `_capture_start` and this is refuted
    at depth 1 (CAPTURE_START from init).
    """
    return True, not s.started_capture_unauthorised


def signed_out_never_records(s: State) -> tuple[bool, bool]:
    if s.session != SESSION_NONE:
        return False, True
    return True, s.capture == CAPTURE_IDLE and not s.intend_recording


def user_stop_clears_the_latch(s: State) -> tuple[bool, bool]:
    """A stop the user asked for is never treated as something to resume.

    HONESTLY STRUCTURAL for the CAPTURE_STOP path: `_stopRecording` clears
    `_intendRecording` first, explicitly "so an in-flight resume request does not
    re-start us" (`app_controller.dart:3283`), and clears the latch with it.
    NEGATION TEST: remove `resume_pending=False` from `_capture_stop` and this is
    refuted at depth 6 (...; CAPTURE_START; CAPTURE_STREAM_ERROR; CAPTURE_STOP).

    The weaker proposition -- that *no* path can orphan the latch -- is false,
    and lives in `resume_latch_has_an_owner` among the defect invariants.
    """
    return True, not s.stopped_with_latch_set


def upload_starts_only_when_allowed(s: State) -> tuple[bool, bool]:
    """A drain is never *started* through a closed transfer gate.

    HONESTLY STRUCTURAL: `UPLOAD_DRAIN`'s guard is `transfer_allowed(s)`, which
    is `TransferGateEvaluator.evaluate`. NEGATION TEST: drop that clause and this
    is refuted at depth 3 (NET_OFFLINE; CAPTURE_START; CAPTURE_STOP; UPLOAD_DRAIN).
    Whether a drain already past the gate survives an outage is
    `upload_aborts_when_the_gate_closes`, below.
    """
    return True, not s.drained_while_blocked


def disposed_holds_no_work(s: State) -> tuple[bool, bool]:
    if not s.disposed:
        return False, True
    return True, not (s.uploading or s.retention_running or s.index_writers)


def locked_account_never_records(s: State) -> tuple[bool, bool]:
    """An account the MFA gate has locked -- because the factor read FAILED, or
    because there is no verified factor to challenge -- never authorises
    capture. `_markMfaCheckFailed` does not fail open (app_controller.dart:2219),
    and both states sit at AAL1, which `AuthenticatedCapturePolicy.mayRecord`
    rejects. Two independent reasons, which is why this is worth stating: a
    refactor that moved the gate to `accountStatus` alone would keep the second
    and lose the first."""
    if s.mfa not in (MFA_ENROLL, MFA_CHECK_FAILED):
        return False, True
    return True, not may_record(s)


SAFETY_INVARIANTS: dict[str, Callable[[State], tuple[bool, bool]]] = {
    "domain_bounds": domain_bounds,
    "locked_account_never_records": locked_account_never_records,
    "capture_start_requires_authorisation": capture_start_requires_authorisation,
    "signed_out_never_records": signed_out_never_records,
    "user_stop_clears_the_latch": user_stop_clears_the_latch,
    "upload_starts_only_when_allowed": upload_starts_only_when_allowed,
    "disposed_holds_no_work": disposed_holds_no_work,
}


def retention_never_clobbers_an_upload(s: State) -> tuple[bool, bool]:
    """DEFECT F1. `_replaceSegment` and `_enforceRetention` both read-modify-write
    the whole segment index with no lease between them, so a retention commit
    landing after a successful upload overwrites the persisted `remoteKey` while
    the local file is already deleted."""
    return True, not s.lost_recorded_audio


def enumeration_always_recovers(s: State) -> tuple[bool, bool]:
    """DEFECT F2. A corrupt tombstone journal throws from every `loadSegments()`
    for the life of the install, while the index beside it self-heals."""
    return True, not s.enumeration_bricked


def watchdog_makes_progress(s: State) -> tuple[bool, bool]:
    """DEFECT F3. `_resumePending` is latched and a swallowed restart failure or
    an exhausted rate-limit budget never clears it, so the stall watchdog is
    dead for the rest of the session."""
    return True, not s.watchdog_absorbed


def capture_death_is_observed(s: State) -> tuple[bool, bool]:
    """DEFECT: `foreground-stopped` (including `isTimeout: true`) is emitted by
    the task handler and matched by nothing in the main isolate, so the app can
    believe capture is protected after Android has reclaimed the service."""
    return True, not s.capture_died_unnoticed


def capture_needs_a_checked_permission(s: State) -> tuple[bool, bool]:
    """DEFECT: nothing distinguishes not-yet-asked from permanently denied, so
    capture can be started against an unknown permission state."""
    return True, not s.started_without_permission


def authorisation_loss_stops_capture(s: State) -> tuple[bool, bool]:
    """DEFECT. Revoking this device from another device cancels the heartbeat and
    closes both presence clients (`app_controller.dart:2290-2299`) but does not
    stop the microphone. On an always-on recorder the mic outlives the account
    authority that permitted it, until the user next opens the app."""
    return True, not s.recorded_after_revocation


def upload_aborts_when_the_gate_closes(s: State) -> tuple[bool, bool]:
    """DEFECT. `_drainUploads` evaluates the transfer gate once, at :4498, and
    never re-reads it, so a drain that started on Wi-Fi keeps running after the
    link drops instead of parking the queue."""
    return True, not s.uploaded_through_outage


def resume_latch_has_an_owner(s: State) -> tuple[bool, bool]:
    """DEFECT F3, the same proposition as `capture_resume.qnt`'s invariant of the
    same name, reached here through a different action.

    A `startRecording` that fails its microphone check unwinds the foreground
    service and drops the recording intent, but nothing withdraws the resume
    request the coordinator has already latched. The latch then has no owner: no
    consumer will act on it, and `notifyChunk` -- the only thing that clears it --
    can never arrive, because capture is not running.

    Refuted at depth 7:
      AUTH_SUBMIT_OTP; MFA_VERIFY; ONBOARDING_FINISH; PERM_GRANT_MIC;
      CAPTURE_START; PERM_REVOKE_MIC_WHILE_RUNNING; CAPTURE_START
    """
    if s.intend_recording:
        return False, True
    return True, not s.resume_pending


def playback_has_audio_to_play(s: State) -> tuple[bool, bool]:
    """Every `play*` method is guarded on there BEING local audio, but nothing
    re-checks once the session is loaded. Retention deletes local files on its
    own schedule (`_enforceRetention`), so a session can be left playing, or
    still loading, a playlist whose files have gone."""
    return True, not s.played_without_local_audio


DEFECT_INVARIANTS: dict[str, Callable[[State], tuple[bool, bool]]] = {
    "playback_has_audio_to_play": playback_has_audio_to_play,
    "resume_latch_has_an_owner": resume_latch_has_an_owner,
    "authorisation_loss_stops_capture": authorisation_loss_stops_capture,
    "upload_aborts_when_the_gate_closes": upload_aborts_when_the_gate_closes,
    "retention_never_clobbers_an_upload": retention_never_clobbers_an_upload,
    "enumeration_always_recovers": enumeration_always_recovers,
    "watchdog_makes_progress": watchdog_makes_progress,
    "capture_death_is_observed": capture_death_is_observed,
    "capture_needs_a_checked_permission": capture_needs_a_checked_permission,
}


# Witnesses: states the search must actually visit, or the run means nothing.
WITNESSES: dict[str, Callable[[State], bool]] = {
    "recording_reached": lambda s: s.capture == CAPTURE_RECORDING,
    "interrupted_recording_reached": lambda s: s.interrupted and s.intend_recording,
    "auto_resume_succeeded_reached": lambda s: s.auto_resumes > 0
    and s.capture == CAPTURE_RECORDING
    and not s.resume_pending,
    "upload_and_retention_overlap_reached": lambda s: s.uploading and s.retention_running,
    "offline_with_pending_uploads_reached": lambda s: s.net == NET_OFFLINE
    and s.pending_uploads > 0,
    "relaunch_after_kill_reached": lambda s: not s.disposed
    and s.screen == SCREEN_APP
    and s.auto_resumes == 0
    and s.local_segments > 0,
    "mfa_raised_mid_session_reached": lambda s: s.mfa == MFA_REQUIRED
    and s.session == SESSION_AAL1
    and s.onboarded,
    "revoked_device_reached": lambda s: s.device_revoked,
    # The three below exist to keep the STRUCTURAL safety invariants honest.
    # Each names the situation the corresponding invariant is about: if the
    # situation is unreachable then the invariant is vacuous and its guard is
    # proving nothing (formal/VACUITY.md rule 1).
    "stop_while_latched_reached": lambda s: s.capture != CAPTURE_IDLE
    and s.resume_pending
    and in_app(s),
    "start_attempt_while_unauthorised_reached": lambda s: in_app(s)
    and s.capture == CAPTURE_IDLE
    and not may_record(s),
    # The two MFA gate states that had no entry transition until
    # MFA_CHECK_FAILS and MFA_ENROLLMENT_REQUIRED were added. Without these
    # witnesses `locked_account_never_records` would hold for want of anything
    # ever locking the account.
    "mfa_check_failed_reached": lambda s: s.mfa == MFA_CHECK_FAILED,
    "mfa_enrollment_required_reached": lambda s: s.mfa == MFA_ENROLL,
    # A playlist load IN FLIGHT. Everything interesting about playback ordering
    # happens in this window; a model that never enters it is asserting that
    # loading is instantaneous.
    "playback_loading_reached": lambda s: s.playback == PLAYBACK_LOADING,
    "playback_paused_reached": lambda s: s.playback == PLAYBACK_PAUSED,
    # The held seek: the user dragged the scrubber before the playlist landed.
    "seek_while_loading_reached": lambda s: s.seeked_while_loading,
    # The situation `playback_has_audio_to_play` is about.
    "playback_outlived_its_audio_reached": lambda s: s.played_without_local_audio,
    "drain_attempt_while_blocked_reached": lambda s: s.pending_uploads > 0
    and not transfer_allowed(s)
    and not s.uploading,
}


# ---------------------------------------------------------------------------
# Enumeration
# ---------------------------------------------------------------------------


def enabled(s: State) -> list[str]:
    return [name for name, (guard, _) in ACTIONS.items() if name != "IDLE" and guard(s)]


def step(s: State, name: str) -> State:
    entry = ACTIONS.get(name)
    if entry is None:
        fail(f"unknown action `{name}`")
    guard, effect = entry
    if not guard(s):
        fail(f"action `{name}` is not enabled in this state")
    return effect(s)


def evaluate(s: State) -> tuple[int, list[str], list[str]]:
    """Return (non-vacuous obligations tested, safety failures, defect failures)."""
    tested = 0
    safety_failed: list[str] = []
    defect_failed: list[str] = []
    for name, predicate in SAFETY_INVARIANTS.items():
        antecedent, consequent = predicate(s)
        if antecedent:
            tested += 1
            if not consequent:
                safety_failed.append(name)
    for name, predicate in DEFECT_INVARIANTS.items():
        antecedent, consequent = predicate(s)
        if antecedent:
            tested += 1
            if not consequent:
                defect_failed.append(name)
    return tested, safety_failed, defect_failed


_EXPLORE_CACHE: dict[tuple[int, int | None, bool], dict] = {}


def explore(
    max_states: int = 120_000,
    max_depth: int | None = None,
    project_ghosts: bool = True,
) -> dict:
    """Breadth-first over the reachable state space, checking every state.

    Returns the trace to the first violation of each named invariant, so a
    counterexample is the deliverable rather than a bare boolean.

    `truncated` is load-bearing: when it is true the run explored a PREFIX of the
    reachable set, so "no violation of X" means "none within this prefix" and
    must be quoted that way.
    """
    cached = _EXPLORE_CACHE.get((max_states, max_depth, project_ghosts))
    if cached is not None:
        return cached
    start = INIT
    seen: dict[State, tuple[State | None, str | None]] = {start: (None, None)}
    depth_of: dict[State, int] = {start: 0}
    frontier = [start]
    transitions = 0
    obligations = 0
    safety_traces: dict[str, list[str]] = {}
    defect_traces: dict[str, list[str]] = {}
    witness_traces: dict[str, list[str]] = {}
    truncated = False
    deepest = 0

    def trace_to(target: State) -> list[str]:
        path: list[str] = []
        cursor = target
        while True:
            parent, via = seen[cursor]
            if parent is None or via is None:
                break
            path.append(via)
            cursor = parent
        path.reverse()
        return path

    def record(s: State) -> None:
        nonlocal obligations
        tested, safety_failed, defect_failed = evaluate(s)
        obligations += tested
        for name in safety_failed:
            safety_traces.setdefault(name, trace_to(s))
        for name in defect_failed:
            defect_traces.setdefault(name, trace_to(s))
        for name, predicate in WITNESSES.items():
            if name not in witness_traces and predicate(s):
                witness_traces[name] = trace_to(s)

    def record_raw(raw: State, parent: State, via: str) -> None:
        """Evaluate the un-projected successor, tracing through its parent."""
        nonlocal obligations
        tested, safety_failed, defect_failed = evaluate(raw)
        obligations += tested
        if safety_failed or defect_failed or WITNESSES:
            path = trace_to(parent) + [via]
            for name in safety_failed:
                safety_traces.setdefault(name, path)
            for name in defect_failed:
                defect_traces.setdefault(name, path)
            for name, predicate in WITNESSES.items():
                if name not in witness_traces and predicate(raw):
                    witness_traces[name] = path

    record(start)

    while frontier:
        nxt: list[State] = []
        for current in frontier:
            depth = depth_of[current]
            if max_depth is not None and depth >= max_depth:
                continue
            for name in enabled(current):
                raw = step(current, name)
                transitions += 1
                successor = project(raw) if project_ghosts else raw
                if successor in seen:
                    # Still evaluate: a ghost set by THIS step is a finding even
                    # when the projected destination has been seen before.
                    if project_ghosts and raw != successor:
                        seen[successor] = seen.get(successor, (current, name))
                        record_raw(raw, current, name)
                    continue
                if len(seen) >= max_states:
                    truncated = True
                    continue
                seen[successor] = (current, name)
                depth_of[successor] = depth + 1
                deepest = max(deepest, depth + 1)
                record_raw(raw, current, name)
                nxt.append(successor)
            if truncated:
                break
        if truncated:
            break
        frontier = nxt

    result = {
        "reachable_states": len(seen),
        "transitions": transitions,
        "invariant_obligations_tested": obligations,
        "max_depth_reached": deepest,
        "truncated": truncated,
        "safety_violations": safety_traces,
        "defect_counterexamples": defect_traces,
        "witnesses": witness_traces,
    }
    _EXPLORE_CACHE[(max_states, max_depth, project_ghosts)] = result
    return result


def sequences_to_depth(depth: int, cap: int = 200_000) -> list[list[str]]:
    """Every guard-enabled action sequence of length <= `depth` from init.

    Duplicate *states* are not pruned: two different orders that land in the
    same state are two different sequences, and the point of this corpus is the
    order, not the destination.
    """
    out: list[list[str]] = []
    frontier: list[tuple[State, list[str]]] = [(INIT, [])]
    for _ in range(depth):
        nxt: list[tuple[State, list[str]]] = []
        for state, prefix in frontier:
            for name in enabled(state):
                path = prefix + [name]
                out.append(path)
                if len(out) >= cap:
                    return out
                nxt.append((step(state, name), path))
        frontier = nxt
    return out


def ordered_pairs(max_states: int = 40_000, max_depth: int = 6) -> dict:
    """For every ordered pair (a, b): a shortest trace where a fires and b fires
    immediately after.

    This is the "all actions in all orders" claim at pair granularity. Because
    the walk is breadth-first the trace found for each pair is a shortest one,
    and because the unrealisable pairs are enumerated rather than omitted, the
    gaps are a result too: a pair with no witness is one the model says cannot
    happen in that order, which is either a genuine constraint or a missing edge.
    """
    names = [n for n in ACTIONS if n != "IDLE"]
    witness: dict[str, list[str]] = {}

    seen: dict[State, list[str]] = {project(INIT): []}
    frontier = [INIT]
    depth = 0
    while frontier and depth < max_depth:
        nxt: list[State] = []
        for state in frontier:
            prefix = seen[project(state)]
            for first in enabled(state):
                after = step(state, first)
                for second in enabled(after):
                    key = f"{first}>{second}"
                    if key not in witness:
                        witness[key] = prefix + [first, second]
                key = project(after)
                if key not in seen and len(seen) < max_states:
                    seen[key] = prefix + [first]
                    nxt.append(after)
        frontier = nxt
        depth += 1
        if len(seen) >= max_states:
            break

    total = len(names) * len(names)
    return {
        "alphabet": len(names),
        "ordered_pairs_possible": total,
        "ordered_pairs_realisable": len(witness),
        "coverage_fraction": round(len(witness) / total, 4) if total else 0.0,
        "states_explored": len(seen),
        "depth_bound": max_depth,
        "witness": witness,
        "unrealisable_sample": sorted(
            f"{a}>{b}"
            for a in names
            for b in names
            if f"{a}>{b}" not in witness
        )[:40],
    }


def shrink(trace: list[str], violates: Callable[[list[str]], bool]) -> list[str]:
    """Delta-debug a failing trace down to a minimal still-failing prefix set."""
    current = list(trace)
    changed = True
    while changed:
        changed = False
        for index in range(len(current)):
            candidate = current[:index] + current[index + 1 :]
            if candidate and violates(candidate):
                current = candidate
                changed = True
                break
    return current


def replay_trace(events: Iterable[str], strict: bool = False) -> tuple[State, list[dict]]:
    state = INIT
    log: list[dict] = []
    for event in events:
        entry = ACTIONS.get(event)
        if entry is None:
            fail(f"unknown action `{event}`")
        guard, effect = entry
        if not guard(state):
            if strict:
                fail(f"action `{event}` is not enabled")
            log.append({"action": event, "fired": False})
            continue
        state = effect(state)
        _, safety_failed, defect_failed = evaluate(state)
        log.append(
            {
                "action": event,
                "fired": True,
                "safety_violations": safety_failed,
                "defect_violations": defect_failed,
            }
        )
    return state, log


def fuzz(samples: int, max_steps: int, seed: int) -> dict:
    """Randomised walks, with every safety violation shrunk to a minimal trace."""
    rng = random.Random(seed)
    findings: dict[str, dict] = {}
    steps_taken = 0
    for sample in range(samples):
        state = INIT
        trace: list[str] = []
        for _ in range(max_steps):
            options = enabled(state)
            if not options:
                break
            choice = options[rng.randrange(len(options))]
            state = step(state, choice)
            trace.append(choice)
            steps_taken += 1
            _, safety_failed, _ = evaluate(state)
            for name in safety_failed:
                if name in findings:
                    continue

                def still_fails(candidate: list[str], target: str = name) -> bool:
                    try:
                        end, _log = replay_trace(candidate, strict=True)
                    except ModelViolation:
                        return False
                    _t, failed, _d = evaluate(end)
                    return target in failed

                findings[name] = {
                    "seed": seed,
                    "sample": sample,
                    "raw_length": len(trace),
                    "minimal_trace": shrink(list(trace), still_fails),
                }
            if safety_failed:
                break
    return {
        "samples": samples,
        "max_steps": max_steps,
        "seed": seed,
        "steps_taken": steps_taken,
        "safety_violations": findings,
    }


# ---------------------------------------------------------------------------
# Self-checks that keep the model from going vacuous
# ---------------------------------------------------------------------------


def anti_vacuity(max_states: int = 120_000, max_depth: int | None = 7) -> None:
    """A model whose defects are unreachable proves nothing.

    Each defect invariant must be refutable, and each witness must be reachable
    in more than one step -- a witness satisfied by `init`, or one step from it,
    is a restatement of `init` (formal/VACUITY.md).
    """
    report = explore(max_states=max_states, max_depth=max_depth)
    for name in DEFECT_INVARIANTS:
        trace = report["defect_counterexamples"].get(name)
        require(
            trace is not None,
            f"defect invariant `{name}` was never refuted within depth "
            f"{max_depth}. If the depth bound is the reason, raise --max-depth "
            "(the deepest counterexample in this model is 7 actions). Otherwise "
            "either the defect was fixed -- in which case promote it into "
            "SAFETY_INVARIANTS and record the fix -- or the model has gone "
            "vacuous and the defective trace is no longer reachable. It is NOT a "
            "passing check.",
        )
    for name in WITNESSES:
        trace = report["witnesses"].get(name)
        require(trace is not None, f"witness `{name}` was never reached")
        require(
            len(trace) > 1,
            f"witness `{name}` is reached in {len(trace)} step(s). A witness "
            "satisfied by init, or one step from it, is a restatement of init.",
        )
    for name in SAFETY_INVARIANTS:
        require(
            name not in report["safety_violations"],
            f"safety invariant `{name}` was violated: "
            f"{report['safety_violations'].get(name)}",
        )
    # A truncated run is not a failure -- but it must never be quoted as a
    # proof, so the report carries the flag and `verify()` names the bound.


def guards_are_total(max_states: int = 120_000, max_depth: int | None = 7) -> None:
    """Every registered action must be enabled somewhere and disabled somewhere.

    An action that is always enabled carries no ordering information; one that is
    never enabled is dead weight in the corpus.
    """
    report = explore(max_states=max_states, max_depth=max_depth)
    ever_enabled: set[str] = set()
    ever_disabled: set[str] = set()
    # Walk a bounded PREFIX of the reachable set. The cap is on states, not on
    # depth, so it is not a claim about the alphabet -- adding actions raises
    # the branching factor and the same cap then covers less depth. It did
    # exactly that once: eight playback actions were added, the 8,000-state
    # sample stopped reaching depth 6, and three actions that had been fine for
    # weeks were reported dead. So the sample is only the FAST path, and
    # anything it misses gets a directed search below.
    frontier = [INIT]
    seen = {INIT}
    while frontier and len(seen) < 40_000:
        nxt = []
        for state in frontier:
            live = set(enabled(state))
            ever_enabled |= live
            ever_disabled |= {n for n in ACTIONS if n != "IDLE"} - live
            for name in live:
                successor = step(state, name)
                if successor not in seen:
                    seen.add(successor)
                    nxt.append(successor)
        frontier = nxt

    # Directed search for each action the sample did not see enabled. This asks
    # the RIGHT question -- "is there any reachable state where this guard
    # holds?" -- instead of "did a breadth-first prefix happen to contain one".
    # Only actions the prefix missed are searched, so the common case still
    # costs one walk.
    unseen = {n for n in ACTIONS if n != "IDLE"} - ever_enabled
    witness_depth: dict[str, int] = {}
    if unseen:
        frontier = [INIT]
        found: set[str] = set()
        visited = {INIT}
        depth = 0
        while frontier and unseen - found and len(visited) < max_states:
            depth += 1
            nxt = []
            for state in frontier:
                for name in enabled(state):
                    if name in unseen and name not in found:
                        found.add(name)
                        witness_depth[name] = depth - 1
                    successor = step(state, name)
                    if successor not in visited:
                        visited.add(successor)
                        nxt.append(successor)
            frontier = nxt
        ever_enabled |= found

    never = sorted({n for n in ACTIONS if n != "IDLE"} - ever_enabled)
    require(
        not never,
        f"actions that are never enabled anywhere: {never}. Either the guard is "
        "wrong or the action does not belong in the alphabet.",
    )
    always = sorted({n for n in ACTIONS if n != "IDLE"} - ever_disabled)
    require(
        not always,
        f"actions that are enabled in every reachable state: {always}. An action "
        "with no precondition contributes nothing to an ordering model.",
    )
    require(report["reachable_states"] > 100, "the reachable set is implausibly small")


# ---------------------------------------------------------------------------
# Executable negation tests.
#
# formal/VACUITY.md requires every named invariant to carry "a named, mechanical
# mutation of the model -- delete this guard, flip this constant, weaken this
# precondition -- together with the depth at which the invariant must then be
# refuted", written next to the invariant it protects. The docstrings carry the
# prose. This table makes the same claims RUN: each entry removes exactly the
# guard the invariant's proof rests on and asserts the invariant is then refuted
# within the stated depth. A structural invariant whose mutation still passes is
# vacuous, and the check says so.
# ---------------------------------------------------------------------------


def _mutant_capture_start_without_authorisation(s: State) -> State | None:
    if not in_app(s) or s.capture != CAPTURE_IDLE:
        return None
    if s.perm_mic == PERM_DENIED:
        return replace(s, intend_recording=False, fgs_believed_running=False)
    return replace(
        s,
        started_capture_unauthorised=s.started_capture_unauthorised or not may_record(s),
        capture=CAPTURE_RECORDING,
        intend_recording=True,
        fgs_believed_running=True,
        resume_pending=False,
        interrupted=False,
        stall_ticks=0,
        local_segments=clamp(s.local_segments + 1, BOUNDS["max_local_segments"]),
    )


def _mutant_capture_stop_keeps_the_latch(s: State) -> State | None:
    if not in_app(s) or s.capture == CAPTURE_IDLE:
        return None
    stopped = replace(
        s,
        capture=CAPTURE_IDLE,
        intend_recording=False,
        fgs_believed_running=False,
        interrupted=False,
        stall_ticks=0,
        pending_uploads=clamp(s.pending_uploads + 1, BOUNDS["max_pending_uploads"]),
    )
    return replace(
        stopped,
        stopped_with_latch_set=s.stopped_with_latch_set or stopped.resume_pending,
    )


def _mutant_drain_ignores_the_gate(s: State) -> State | None:
    if s.disposed or s.uploading or s.pending_uploads == 0:
        return None
    return replace(
        s,
        uploading=True,
        drain_committed=False,
        drained_while_blocked=s.drained_while_blocked or not transfer_allowed(s),
    )


def _mutant_sign_out_leaves_capture_running(s: State) -> State | None:
    if s.session == SESSION_NONE or s.disposed:
        return None
    return replace(s, session=SESSION_NONE, mfa=MFA_NONE, screen=SCREEN_AUTH)


def _mutant_process_death_leaks_work(s: State) -> State | None:
    if s.disposed:
        return None
    return replace(s, disposed=True, capture=CAPTURE_IDLE, fgs_believed_running=False)


def _mutant_stop_does_not_clamp(s: State) -> State | None:
    if not in_app(s) or s.capture == CAPTURE_IDLE:
        return None
    return replace(
        s,
        capture=CAPTURE_IDLE,
        intend_recording=False,
        fgs_believed_running=False,
        resume_pending=False,
        interrupted=False,
        stall_ticks=0,
        pending_uploads=s.pending_uploads + 1,
    )


def _mutant_mfa_check_failure_fails_open(s: State) -> State | None:
    """`_markMfaCheckFailed` (app_controller.dart:2219) locks the account when
    the factor read throws: `mfaCheckFailed: true`, and the message tells the
    user access remains locked. The obvious wrong version -- and the one a
    reviewer asked for at least once, because "the user can't get in when the
    network is down" -- treats an unreadable factor list as no factor
    requirement, and lets the session through. This is that version."""
    if s.session != SESSION_AAL1 or s.disposed:
        return None
    if s.mfa not in (MFA_REQUIRED, MFA_ENROLL):
        return None
    return replace(
        s,
        mfa=MFA_CHECK_FAILED,
        session=SESSION_AAL2,
        screen=SCREEN_ONBOARDING if not s.onboarded else SCREEN_APP,
    )


NEGATION_TESTS: list[dict] = [
    {
        "invariant": "locked_account_never_records",
        "action": "MFA_CHECK_FAILS",
        "mutation": _mutant_mfa_check_failure_fails_open,
        "removes": "the lock in _markMfaCheckFailed (app_controller.dart:2219-2231) -- the mutant treats an unreadable factor list as no MFA requirement",
        "refuted_within": 5,
    },
    {
        "invariant": "capture_start_requires_authorisation",
        "action": "CAPTURE_START",
        "mutation": _mutant_capture_start_without_authorisation,
        "removes": "the may_record() guard (app_controller.dart:3194-3205)",
        "refuted_within": 5,
    },
    {
        "invariant": "user_stop_clears_the_latch",
        "action": "CAPTURE_STOP",
        "mutation": _mutant_capture_stop_keeps_the_latch,
        "removes": "resume_pending=False from _stopRecording (app_controller.dart:3283)",
        "refuted_within": 7,
    },
    {
        "invariant": "upload_starts_only_when_allowed",
        "action": "UPLOAD_DRAIN",
        "mutation": _mutant_drain_ignores_the_gate,
        "removes": "the transfer-gate guard (app_controller.dart:4498)",
        "refuted_within": 6,
    },
    {
        "invariant": "signed_out_never_records",
        "action": "SIGN_OUT",
        "mutation": _mutant_sign_out_leaves_capture_running,
        "removes": "_applySignedOutCaptureChoice (app_controller.dart:1548-1560)",
        "refuted_within": 6,
    },
    {
        "invariant": "disposed_holds_no_work",
        "action": "PROCESS_DEATH",
        "mutation": _mutant_process_death_leaks_work,
        "removes": "the drain/retention teardown from dispose (app_controller.dart:4259)",
        "refuted_within": 7,
    },
    {
        "invariant": "domain_bounds",
        "action": "CAPTURE_STOP",
        "mutation": _mutant_stop_does_not_clamp,
        "removes": "the clamp on pending_uploads",
        "refuted_within": 7,
    },
]


def negation_tests(max_states: int = 3_000_000) -> dict:
    results: list[dict] = []
    failures: list[str] = []
    for entry in NEGATION_TESTS:
        name = entry["action"]
        original = ACTIONS[name]
        mutation = entry["mutation"]

        def guard(s: State, fn: Callable = mutation) -> bool:
            return fn(s) is not None

        def effect(s: State, fn: Callable = mutation) -> State:
            out = fn(s)
            if out is None:
                fail(f"{name} fired while disabled")
            return out

        ACTIONS[name] = (guard, effect)
        _EXPLORE_CACHE.clear()
        try:
            report = explore(max_states=max_states, max_depth=entry["refuted_within"])
            trace = report["safety_violations"].get(entry["invariant"])
        finally:
            ACTIONS[name] = original
            _EXPLORE_CACHE.clear()

        passed = trace is not None
        results.append(
            {
                "invariant": entry["invariant"],
                "mutation": f"{name}: {entry['removes']}",
                "refuted": passed,
                "depth_bound": entry["refuted_within"],
                "counterexample": trace,
            }
        )
        if not passed:
            failures.append(
                f"negation test for `{entry['invariant']}` did NOT refute it within "
                f"depth {entry['refuted_within']} after removing {entry['removes']}. "
                "The invariant is vacuous: its guard is not what makes it true, or "
                "the situation it is about is unreachable. It should not be counted "
                "in a pass total until this is fixed."
            )
    return {"results": results, "failures": failures}


def verify(max_states: int, max_depth: int | None) -> dict:
    """Exhaustive to `max_depth`, which is the claim worth making.

    The full reachable set of this model is far larger than any run here can
    enumerate, so a wide-but-capped search can only ever say "not refuted in the
    prefix I looked at". A DEPTH bound says something stronger and more useful:
    every action sequence of length <= `max_depth`, in every order the guards
    admit, was taken, and every invariant was evaluated in every state those
    orders reach. That is the "all actions in all orders" claim, bounded and
    stated as such.
    """
    report = explore(max_states=max_states, max_depth=max_depth)
    anti_vacuity(max_states=max_states, max_depth=max_depth)
    guards_are_total(max_states=max_states, max_depth=max_depth)
    pairs = ordered_pairs()
    negations = negation_tests(max_states=max_states)
    require(
        not negations["failures"],
        " | ".join(negations["failures"]),
    )
    # `explore`'s cache was cleared by the negation runs; re-read the baseline.
    report = explore(max_states=max_states, max_depth=max_depth)
    return {
        "status": "ok",
        "schema_version": SCHEMA_VERSION,
        "model": MODEL_ID,
        "claim": "bounded-action-ordering-abstraction",
        "alphabet_size": len([n for n in ACTIONS if n != "IDLE"]),
        "reachable_states": report["reachable_states"],
        "transitions": report["transitions"],
        "max_depth_reached": report["max_depth_reached"],
        "truncated": report["truncated"],
        "depth_bound": max_depth,
        "exhaustive_to_depth": (not report["truncated"]) and max_depth is not None,
        "bound_note": (
            f"EXHAUSTIVE TO DEPTH {max_depth}: every action sequence of length "
            f"<= {max_depth} was taken, in every order the guards admit, and every "
            "invariant was evaluated in every state those orders reach. Nothing is "
            "claimed about longer sequences by this run."
            if not report["truncated"] and max_depth is not None
            else "TRUNCATED: the state cap was hit before the depth bound. "
            "`safety_invariants_held` means `not refuted in the prefix visited`, "
            "not `proved`. Raise --max-states or lower --max-depth."
        ),
        # Non-vacuous obligations only: each is a consequent that was actually
        # evaluated, not a constant times a state count.
        "invariant_obligations_tested": report["invariant_obligations_tested"],
        "safety_invariants_held": sorted(SAFETY_INVARIANTS),
        "negation_tests": [
            {
                "invariant": row["invariant"],
                "mutation": row["mutation"],
                "refuted_at_depth": len(row["counterexample"] or []),
            }
            for row in negations["results"]
        ],
        "defect_invariants_refuted": {
            name: report["defect_counterexamples"][name] for name in DEFECT_INVARIANTS
        },
        "witnesses_reached": {
            name: len(trace) for name, trace in sorted(report["witnesses"].items())
        },
        "ordered_pair_coverage": {
            "possible": pairs["ordered_pairs_possible"],
            "realisable": pairs["ordered_pairs_realisable"],
            "fraction": pairs["coverage_fraction"],
        },
    }


# ---------------------------------------------------------------------------
# Corpus emission and the json-stdin adapter
# ---------------------------------------------------------------------------


def emit_corpus(root: pathlib.Path, depth: int, fuzz_samples: int) -> dict:
    out_dir = root / "test" / "generated"
    out_dir.mkdir(parents=True, exist_ok=True)

    exhaustive = sequences_to_depth(depth)
    pairs = ordered_pairs()
    report = explore(max_states=3_000_000, max_depth=7)

    written: dict[str, int] = {}

    def write(name: str, payload: dict) -> None:
        path = out_dir / name
        path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        written[name] = len(json.dumps(payload))

    write(
        "action_sequences_exhaustive.json",
        {
            "schema_version": SCHEMA_VERSION,
            "model": MODEL_ID,
            "generator": "formal/android_action_model.py --emit-corpus",
            "claim": (
                f"every guard-enabled action sequence of length <= {depth} from the "
                "initial state, in every order the model admits"
            ),
            "depth": depth,
            "count": len(exhaustive),
            "sequences": exhaustive,
        },
    )
    write(
        "action_pairs.json",
        {
            "schema_version": SCHEMA_VERSION,
            "model": MODEL_ID,
            "claim": (
                "for every ordered pair of actions, a shortest trace that reaches a "
                "state where the first fires and the second fires immediately after; "
                "pairs with no entry are unrealisable in the model"
            ),
            "alphabet": pairs["alphabet"],
            "possible": pairs["ordered_pairs_possible"],
            "realisable": pairs["ordered_pairs_realisable"],
            "coverage_fraction": pairs["coverage_fraction"],
            "unrealisable_sample": pairs["unrealisable_sample"],
            "traces": pairs["witness"],
        },
    )
    write(
        "action_counterexamples.json",
        {
            "schema_version": SCHEMA_VERSION,
            "model": MODEL_ID,
            "claim": (
                "shortest trace refuting each defect invariant. Each is an "
                "acceptance test: when the fix lands the trace stops refuting and "
                "the invariant is promoted into SAFETY_INVARIANTS."
            ),
            "counterexamples": report["defect_counterexamples"],
            "witnesses": report["witnesses"],
        },
    )
    write(
        "action_fuzz_seeds.json",
        {
            "schema_version": SCHEMA_VERSION,
            "model": MODEL_ID,
            "claim": "deterministic seeds for the Dart stateful fuzzer",
            "seeds": list(range(1, fuzz_samples + 1)),
            "max_steps": 24,
        },
    )
    return written


def replay_request(request: dict) -> dict:
    require(request.get("op") == "replay", "unsupported op")
    events = request.get("events") or []
    require(isinstance(events, list), "`events` must be a list")
    state, log = replay_trace(events)
    tested, safety_failed, defect_failed = evaluate(state)
    return {
        "schema_version": SCHEMA_VERSION,
        "model": MODEL_ID,
        "final": {
            field: getattr(state, field) for field in State.__dataclass_fields__
        },
        "obligations_tested": tested,
        "safety_violations": safety_failed,
        "defect_violations": defect_failed,
        "trace": log,
    }


def replay() -> None:
    for number, line in enumerate(sys.stdin, start=1):
        line = line.strip()
        if not line:
            continue
        payload = replay_request(json.loads(line))
        payload["line"] = number
        print(json.dumps(payload, sort_keys=True))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--alphabet", action="store_true")
    parser.add_argument("--json-stdin", action="store_true")
    parser.add_argument("--emit-corpus", action="store_true")
    parser.add_argument("--pairs", action="store_true")
    parser.add_argument("--negation-tests", action="store_true")
    parser.add_argument("--fuzz", type=int, default=0, metavar="SAMPLES")
    parser.add_argument("--fuzz-steps", type=int, default=24)
    parser.add_argument("--seed", type=int, default=20260823)
    parser.add_argument("--depth", type=int, default=4)
    parser.add_argument("--max-states", type=int, default=3_000_000)
    parser.add_argument(
        "--max-depth",
        type=int,
        default=7,
        help="exhaustive to this many actions. Measured on the authoring machine at 80 actions: depth 6 takes 9s and depth 7 takes 31s to explore, and the full --max-depth 7 run -- which also re-explores for guards_are_total and once per negation test -- takes about 10 minutes. These numbers move with the size of the alphabet; they were 30x smaller at 72 actions. 0 means no depth bound (wide, and truncated).",
    )
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path(__file__).resolve().parent.parent)
    args = parser.parse_args()

    if args.alphabet:
        print(
            json.dumps(
                {
                    "model": MODEL_ID,
                    "actions": sorted(n for n in ACTIONS if n != "IDLE"),
                    "sources": ACTION_SOURCE,
                    "bounds": BOUNDS,
                },
                indent=2,
                sort_keys=True,
            )
        )
        return
    if args.json_stdin:
        replay()
        return
    if args.pairs:
        print(json.dumps(ordered_pairs(), indent=2, sort_keys=True))
        return
    if args.negation_tests:
        outcome = negation_tests()
        print(json.dumps(outcome, indent=2, sort_keys=True))
        raise SystemExit(1 if outcome["failures"] else 0)
    if args.fuzz:
        print(json.dumps(fuzz(args.fuzz, args.fuzz_steps, args.seed), indent=2, sort_keys=True))
        return
    if args.emit_corpus:
        written = emit_corpus(args.root, args.depth, 64)
        print(json.dumps({"status": "ok", "written": written}, indent=2, sort_keys=True))
        return

    print(
        json.dumps(
            verify(args.max_states, args.max_depth or None),
            indent=2,
            sort_keys=True,
        )
    )


if __name__ == "__main__":
    try:
        main()
    except ModelViolation as violation:
        print(f"::error::{violation}", file=sys.stderr)
        raise SystemExit(1) from None
