#!/usr/bin/env python3
"""The curated half of the action catalog.

`extract_affordances.py` and `extract_commands.py` establish *what exists*
mechanically. This module says *what each thing means*: which surface it lives
on, which abstract action of the formal model it realises, and whether an
automated matrix may fire it on a real device.

Everything here is either a rule over mechanically-extracted facts or an
explicitly anchored override. `verify_catalog.py` fails when a rule stops
matching, when an override's anchor no longer appears at its line, or when any
extracted affordance ends up unclassified — so this file cannot rot silently.
"""

from __future__ import annotations

# ---------------------------------------------------------------------------
# Surfaces. Derived from the widget class that owns the affordance, not from
# line ranges, so inserting code above a section cannot misfile it.
# ---------------------------------------------------------------------------

SURFACE_BY_CLASS: dict[str, str] = {
    "_AudioDashcamRootState": "root",
    "_AccountAccessGateState": "auth_gate",
    "_SupabaseAuthFormState": "auth_form",
    "_SupabaseAuthPanelState": "dead_code",
    "_SupabaseMfaGateState": "mfa_gate",
    "_VoiceUnlockGateState": "voice_unlock",
    "_OnboardingFlowState": "onboarding",
    "_SettingsPageState": "app_chrome",
    "_TopLevelNavigationRail": "app_chrome",
    "_SettingsTabButton": "settings_shell",
    "_ConfigureActionBar": "settings_shell",
    "_HomeView": "home",
    "_StatusSection": "home",
    "SonusGradientButton": "home",
    "_RetentionExpiryBannerState": "home",
    "_PlaybackViewState": "playback",
    "_AccountSectionState": "configure_account",
    "_AccountDeletionSectionState": "configure_delete_account",
    "_CaptureSection": "configure_capture",
    "_TransferPolicySectionState": "configure_capture",
    "_AudioTuningSectionState": "configure_capture",
    "_SecretTextFieldState": "connections_cloud",
    "_AcousticSectionState": "configure_intelligence",
    "_VoiceIdSectionState": "configure_intelligence",
    "_MusicMemoriesSectionState": "configure_intelligence",
    "_DevicesSectionState": "connections_devices",
    "_TrustedAccessSectionState": "connections_devices",
    "_CloudLinkSectionState": "connections_cloud",
    "_CloudSection": "connections_cloud",
    "_ScheduleSectionState": "automation",
    "_DayRow": "automation",
    "_DayTimelineState": "automation",
    "_ContextTriggersSection": "automation",
}

# Which top-level destination each surface is reachable from. The on-device
# driver needs this to navigate before it can tap.
DESTINATION_BY_SURFACE: dict[str, str | None] = {
    "root": None,
    "auth_gate": None,
    "auth_form": None,
    "dead_code": None,
    "mfa_gate": None,
    "voice_unlock": None,
    "onboarding": None,
    "app_chrome": "any",
    "settings_shell": "any",
    "home": "home",
    "playback": "playback",
    "configure_account": "configure/Account",
    "configure_capture": "configure/Capture",
    "configure_intelligence": "configure/Intelligence",
    "configure_delete_account": "configure/Delete account",
    "connections_devices": "connections/Devices",
    "connections_cloud": "connections/Connections",
    "automation": "automation/Automation",
}

# ---------------------------------------------------------------------------
# The abstract alphabet: what the formal model reasons about. Many concrete
# affordances collapse onto one abstract action (every immediate-save toggle is
# CONFIG_EDIT_IMMEDIATE); a few concrete affordances are the only realisation of
# their abstract action.
# ---------------------------------------------------------------------------

ABSTRACT_BY_COMMAND: dict[str, str] = {
    # capture
    "startRecording": "CAPTURE_START",
    "stopRecording": "CAPTURE_STOP",
    "restartRecording": "CAPTURE_RESTART",
    "toggleHighQualityRecording": "CAPTURE_TOGGLE_HQ",
    "setHighQualityRecording": "CAPTURE_TOGGLE_HQ",
    "confirmRecording": "CAPTURE_CONFIRM",
    "sendManualAlert": "CAPTURE_SEND_ALERT",
    "pauseRecordingFor": "CAPTURE_PAUSE_FOR",
    "selectInputDevice": "CAPTURE_SELECT_INPUT",
    "listInputDevices": "CAPTURE_LIST_INPUTS",
    # playback
    "playLocalWindow": "PLAY_WINDOW",
    "playRange": "PLAY_RANGE",
    "pausePlayback": "PLAYBACK_PAUSE",
    "stopPlayback": "PLAYBACK_STOP",
    # Added by the stitched-playback / scrubbing work of 2026-08-23. The clip
    # list plays one segment, and the user scrubs across the stitched run as if
    # it were a single track (lib/src/services/playback_timeline.dart).
    "playSegment": "PLAY_SEGMENT",
    "seekPlayback": "PLAYBACK_SEEK",
    "resumePlayback": "PLAYBACK_RESUME",
    "playbackSegmentIdAt": "PLAYBACK_TIMELINE_QUERY",
    "saveRangePermanently": "SAVE_RANGE_PERMANENT",
    # config
    "saveConfig": "CONFIG_EDIT_IMMEDIATE",
    "saveSecrets": "SECRETS_SAVE",
    "completeOnboarding": "ONBOARDING_FINISH",
    "requestOnboardingPermissions": "PERM_REQUEST_ONBOARDING",
    "requestContextTriggerPermissions": "PERM_REQUEST_TRIGGERS",
    # uploads and retention
    "requestUploadDrain": "UPLOAD_DRAIN",
    "retryPendingBackups": "UPLOAD_RETRY",
    "runRetentionCleanupNow": "RETENTION_CLEANUP",
    "exportLocalCopy": "EXPORT_LOCAL",
    "syncIcloudBackups": "ICLOUD_SYNC",
    # auth
    "requestSupabaseEmailOtp": "AUTH_REQUEST_OTP",
    "confirmSupabaseEmailOtp": "AUTH_SUBMIT_OTP",
    "consumeSupabaseMagicLink": "AUTH_MAGIC_LINK",
    "handleSupabaseAuthCallback": "AUTH_CALLBACK",
    "handleIncomingAppLink": "DEEP_LINK",
    "signOutSupabase": "SIGN_OUT",
    "refreshSupabaseSessionForAppResume": "SESSION_REFRESH_ON_RESUME",
    "deleteAccount": "ACCOUNT_DELETE",
    # mfa
    "refreshMfaFactors": "MFA_REFRESH",
    "enrollTotpFactor": "MFA_ENROLL_TOTP",
    "enrollPhoneFactor": "MFA_ENROLL_PHONE",
    "challengeMfaFactor": "MFA_CHALLENGE",
    "verifyMfaFactor": "MFA_VERIFY",
    "unenrollMfaFactor": "MFA_UNENROLL",
    # account group and devices
    "refreshAccountGroup": "GROUP_REFRESH",
    "createAccountInvite": "INVITE_CREATE",
    "acceptAccountInvite": "INVITE_ACCEPT",
    "revokeAccountMember": "MEMBER_REVOKE",
    "revokeAccountInvitation": "INVITE_REVOKE",
    "refreshAccountDevices": "DEVICES_REFRESH",
    "revokeAccountDevice": "DEVICE_REVOKE",
    "renameAccountDevice": "DEVICE_RENAME",
    # cloud and music
    "loadCloudConnections": "CLOUD_LIST",
    "syncDirectStorageConnection": "CLOUD_SYNC_DIRECT",
    "unlinkDirectStorageConnections": "CLOUD_UNLINK_DIRECT",
    "linkICloud": "CLOUD_LINK",
    "startProviderLink": "CLOUD_LINK",
    "linkCloudProvider": "CLOUD_LINK",
    "completeProviderLink": "CLOUD_LINK_COMPLETE",
    "revokeCloudConnection": "CLOUD_REVOKE",
    "linkSpotify": "MUSIC_LINK",
    "linkSoundCloud": "MUSIC_LINK",
    "unlinkSpotify": "MUSIC_UNLINK",
    "unlinkSoundCloud": "MUSIC_UNLINK",
    # voice
    "enrollVoiceSample": "VOICE_SAMPLE_ADD",
    "removeVoiceSample": "VOICE_SAMPLE_REMOVE",
    "renameVoiceSample": "VOICE_SAMPLE_RENAME",
    "updateVoiceSampleColor": "VOICE_SAMPLE_RECOLOR",
    "enrollVoiceUnlock": "VOICE_UNLOCK_ENROLL",
    "verifyVoiceUnlock": "VOICE_UNLOCK_VERIFY",
    "disableVoiceUnlock": "VOICE_UNLOCK_DISABLE",
    "recoverVoiceUnlockWithAccount": "VOICE_UNLOCK_RECOVER",
    # billing
    "plusProducts": "BILLING_LIST",
    "purchasePlus": "BILLING_PURCHASE",
    "restorePlusPurchases": "BILLING_RESTORE",
    # lifecycle and diagnostics
    "init": "APP_INIT",
    "dispose": "APP_DISPOSE",
    "clearMessage": "MESSAGE_DISMISS",
    "acceptContextConsent": "CONSENT_BANNER_ACCEPT",
    "dismissContextConsent": "CONSENT_BANNER_DISMISS",
    "consumePendingCaptureNotificationTap": "NOTIFICATION_TAP_CONSUME",
    "recordFlutterError": "DIAG_FLUTTER_ERROR",
    "recordUnhandledError": "DIAG_UNHANDLED_ERROR",
}

# Public members of AppController that are fields or constants, not commands.
NOT_COMMANDS = frozenset(
    {
        "AppController",
        "deviceStorageInfo",
        "voiceProfiles",
        "voiceUnlock",
        "minFreeDiskBytes",
        "mediumQualitySampleRate",
        "highQualitySampleRate",
    }
)

# ---------------------------------------------------------------------------
# Flags. `device_safe: false` means an automated matrix must not fire this
# against a real account on a real handset without an explicit opt-in.
# ---------------------------------------------------------------------------

DESTRUCTIVE = frozenset(
    {
        "ACCOUNT_DELETE",
        "DEVICE_REVOKE",
        "MEMBER_REVOKE",
        "INVITE_REVOKE",
        "CLOUD_REVOKE",
        "CLOUD_UNLINK_DIRECT",
        "MUSIC_UNLINK",
        "VOICE_SAMPLE_REMOVE",
        "VOICE_UNLOCK_DISABLE",
        "VOICE_UNLOCK_RECOVER",
        "SIGN_OUT",
        "MFA_UNENROLL",
        "RETENTION_CLEANUP",
    }
)

# Reaches a paid, rate-limited, or third-party service, or leaves the app.
EXTERNAL = frozenset(
    {
        "AUTH_REQUEST_OTP",
        "AUTH_SUBMIT_OTP",
        "MFA_ENROLL_PHONE",
        "MFA_CHALLENGE",
        "MFA_VERIFY",
        "INVITE_CREATE",
        "CLOUD_LINK",
        "CLOUD_LINK_COMPLETE",
        "MUSIC_LINK",
        "BILLING_PURCHASE",
        "BILLING_RESTORE",
        "OPEN_PUBLIC_PAGE",
        "COPY_TOTP_SECRET",
    }
)

# Rendered on Android but only functional on Apple platforms, or absent there.
APPLE_ONLY = frozenset({"ICLOUD_SYNC"})

# Abstract actions with no UI affordance on Android at all.
NO_ANDROID_UI = frozenset(
    {
        "CAPTURE_PAUSE_FOR",
        "CAPTURE_SELECT_INPUT",
        "CAPTURE_LIST_INPUTS",
        "MFA_UNENROLL",
        "VOICE_UNLOCK_ENROLL",
        "VOICE_UNLOCK_DISABLE",
        "BILLING_LIST",
        "BILLING_PURCHASE",
        "BILLING_RESTORE",
        "CLOUD_LIST",
        "CLOUD_SYNC_DIRECT",
        "CLOUD_UNLINK_DIRECT",
        "CLOUD_LINK_COMPLETE",
        "INVITE_ACCEPT",
        "GROUP_REFRESH",
        "AUTH_MAGIC_LINK",
        "AUTH_CALLBACK",
        "DEEP_LINK",
        "SESSION_REFRESH_ON_RESUME",
        "APP_INIT",
        "APP_DISPOSE",
        "NOTIFICATION_TAP_CONSUME",
        "DIAG_FLUTTER_ERROR",
        "DIAG_UNHANDLED_ERROR",
        "PERM_REQUEST_ONBOARDING",
        "CAPTURE_PAUSE_FOR",
    }
)

# ---------------------------------------------------------------------------
# Label-driven rules for affordances that never reach the controller: they
# navigate, mutate local widget state, or answer a dialog. Matched against the
# extracted labels, most specific first.
# ---------------------------------------------------------------------------

LABEL_RULES: list[tuple[str, str]] = [
    ("Resume playback", "PLAYBACK_RESUME"),
    ("Save Configuration", "CONFIG_SAVE"),
    ("Continue offline (development)", "ONBOARDING_OFFLINE_CONTINUE"),
    ("Use a different email", "AUTH_CHANGE_EMAIL"),
    ("Resend", "AUTH_RESEND_OTP"),
    ("Email me a 6-digit code", "AUTH_REQUEST_OTP"),
    ("Sign in", "AUTH_SUBMIT_OTP"),
    ("Retry security check", "MFA_REFRESH"),
    ("Use an authenticator app", "MFA_ENROLL_TOTP"),
    ("Use this verified phone", "MFA_ENROLL_PHONE"),
    ("Verify and continue", "MFA_VERIFY"),
    ("Copy secret", "COPY_TOTP_SECRET"),
    ("Speak to unlock", "VOICE_UNLOCK_VERIFY"),
    ("Privacy policy", "OPEN_PUBLIC_PAGE"),
    ("Account & data deletion", "OPEN_PUBLIC_PAGE"),
    ("Account deletion", "OPEN_PUBLIC_PAGE"),
    ("Deletion help", "OPEN_PUBLIC_PAGE"),
    ("Support", "OPEN_PUBLIC_PAGE"),
    ("Privacy", "OPEN_PUBLIC_PAGE"),
    ("Delete permanently", "ACCOUNT_DELETE"),
    ("Verify and review deletion", "ACCOUNT_DELETE_REVIEW"),
    ("Send phone verification code", "MFA_CHALLENGE"),
    ("Start authenticator verification", "MFA_CHALLENGE"),
    ("Add SMS 2FA", "MFA_ENROLL_PHONE"),
    ("Invite email", "INVITE_CREATE"),
    ("Invite by phone", "INVITE_CREATE"),
    ("Refresh devices", "DEVICES_REFRESH"),
    ("Rename", "DEVICE_RENAME"),
    ("Revoke access", "DEVICE_REVOKE"),
    ("Revoke", "DEVICE_REVOKE"),
    ("Link iCloud", "CLOUD_LINK"),
    ("Sync iCloud now", "ICLOUD_SYNC"),
    ("Link Google Drive", "CLOUD_LINK"),
    ("Link OneDrive", "CLOUD_LINK"),
    ("Link Dropbox", "CLOUD_LINK"),
    ("Retry uploads", "UPLOAD_DRAIN"),
    ("Retry backup", "UPLOAD_RETRY"),
    ("Export local copy", "EXPORT_LOCAL"),
    ("Run cleanup again", "RETENTION_CLEANUP"),
    ("Play Local Window", "PLAY_WINDOW"),
    ("Play range", "PLAY_RANGE"),
    ("Save Permanently", "SAVE_RANGE_PERMANENT"),
    ("Pause playback", "PLAYBACK_PAUSE"),
    ("Stop playback", "PLAYBACK_STOP"),
    ("Send Alert", "CAPTURE_SEND_ALERT"),
    ("Confirm it's working", "CAPTURE_CONFIRM"),
    ("Add a voice from the last 5 seconds", "VOICE_SAMPLE_ADD"),
    ("Edit this voice", "VOICE_SAMPLE_RENAME"),
    ("Remove this voice", "VOICE_SAMPLE_REMOVE"),
    ("Select voice color", "VOICE_SAMPLE_RECOLOR"),
    ("Dismiss", "MESSAGE_DISMISS"),
    ("Not now", "CONSENT_BANNER_DISMISS"),
    ("Start recording", "CONSENT_BANNER_ACCEPT"),
    ("Restart", "CAPTURE_RESTART"),
    ("Start", "CAPTURE_START"),
    ("Stop", "CAPTURE_STOP"),
    ("High quality", "CAPTURE_TOGGLE_HQ"),
]

# Widget kinds whose meaning is structural rather than semantic.
WIDGET_RULES: list[tuple[str, str]] = [
    ("NavigationBar", "NAV_DESTINATION"),
    ("NavigationRail", "NAV_DESTINATION"),
    ("RangeSlider", "PLAYBACK_RANGE_DRAG"),
    ("ActionChip", "PLAYBACK_RANGE_PRESET"),
]

# Repo widgets that are a *reusable button*: they own the gesture internally,
# so their own `InkWell` is not an affordance in its own right -- each call site
# that supplies its `onPressed` is. Without this the Home Start button would
# collapse into one nameless leaf shared with every other use.
LEAF_WIDGETS = frozenset({"SonusGradientButton"})

_LEAF_NAMES = {w.lstrip("_") for w in LEAF_WIDGETS}


def is_leaf_internal(site: dict) -> bool:
    """True for the gesture *inside* a reusable button widget."""
    owner = (site.get("enclosing_class") or "").lstrip("_")
    return site.get("role") in ("terminal", "helper") and owner in _LEAF_NAMES


def is_promoted_leaf_call(site: dict) -> bool:
    """True for a call site that supplies a reusable button's callback."""
    widget = (site.get("widget") or "").split(".")[0].lstrip("_")
    return site.get("role") == "forwarding" and widget in _LEAF_NAMES


def is_affordance(site: dict) -> bool:
    """The single definition of 'this site is an action', shared by the builder
    and the verifier so the two cannot disagree about what must be catalogued."""
    if is_leaf_internal(site):
        return False
    return site.get("role") in ("terminal", "helper") or is_promoted_leaf_call(site)

# ---------------------------------------------------------------------------
# Explicit overrides, each anchored to a substring that must still be present on
# that line. `verify_catalog.py` fails if an anchor stops matching, so a line
# shift or a rename surfaces as a failing check rather than a silently wrong id.
# ---------------------------------------------------------------------------

OVERRIDES: dict[str, dict] = {
    "lib/main.dart:1646": {
        "anchor": "onDestinationSelected",
        "abstract": "NAV_DESTINATION",
        "note": "bottom NavigationBar; only below the 840px rail threshold",
    },
    "lib/main.dart:1875": {
        "anchor": "onDestinationSelected",
        "abstract": "NAV_DESTINATION",
        "note": "NavigationRail; only at or above 840px, e.g. a tablet or landscape",
    },
    "lib/main.dart:2980": {
        "anchor": "onTap",
        "abstract": "SETTINGS_TAB_SELECT",
        "note": "second-level settings tab strip; IndexedStack keeps every tab mounted",
    },
    "lib/main.dart:2459": {
        "anchor": "onPressed",
        "abstract": "PLAYBACK_PICK_DATETIME",
        "note": "range start: opens the native date picker then the time picker",
    },
    "lib/main.dart:2470": {
        "anchor": "onPressed",
        "abstract": "PLAYBACK_PICK_DATETIME",
        "note": "range end: same two native pickers",
    },
    "lib/main.dart:2491": {
        "anchor": "ActionChip",
        "abstract": "PLAYBACK_RANGE_PRESET",
        "note": "Last 1m / Last 10m / Last 1h; one ActionChip built per preset",
    },
    "lib/main.dart:3768": {
        "anchor": "setDialogState",
        "abstract": "VOICE_SAMPLE_RECOLOR",
        "note": "colour swatch inside the add/edit voice dialog",
    },
    "lib/main.dart:6750": {
        "anchor": "onTapUp",
        "abstract": "SCHEDULE_WINDOW_ADD",
        "note": "tap an empty area of a day timeline to add a 60-minute window",
    },
    "lib/main.dart:6751": {
        "anchor": "onDoubleTapDown",
        "abstract": "SCHEDULE_WINDOW_SPLIT",
        "note": "double-tap a bar to split it",
    },
    "lib/main.dart:6752": {
        "anchor": "onHorizontalDragStart",
        "abstract": "SCHEDULE_WINDOW_RESIZE",
        "note": "drag start; all five gestures early-return when the day is All day",
    },
    "lib/main.dart:6753": {
        "anchor": "onHorizontalDragUpdate",
        "abstract": "SCHEDULE_WINDOW_RESIZE",
        "note": "drag update",
    },
    "lib/main.dart:6754": {
        "anchor": "onHorizontalDragEnd",
        "abstract": "SCHEDULE_WINDOW_MERGE",
        "note": "release onto a neighbour merges the two windows",
    },
    "lib/main.dart:7005": {
        "anchor": "_setEnabled",
        "abstract": "TRIGGERS_TOGGLE",
        "note": "also fires OS permission prompts via requestContextTriggerPermissions",
    },
    "lib/main.dart:6558": {
        "anchor": "allDay",
        "abstract": "SCHEDULE_ALL_DAY_TOGGLE",
        "note": "checking All day disables that day's five timeline gestures",
    },
    "lib/main.dart:3194": {
        "anchor": "_confirmSignOut",
        "abstract": "SIGN_OUT",
        "note": "opens the sign-out dialog; the dialog decides keepRecording",
    },
    "lib/main.dart:3312": {
        "anchor": "onChangeEnd",
        "abstract": "CONFIG_EDIT_IMMEDIATE",
        "note": "low-battery threshold slider; persists on release, not on drag",
    },
    "lib/main.dart:3628": {
        "anchor": "onChangeEnd",
        "abstract": "CONFIG_EDIT_IMMEDIATE",
        "note": "shared release handler for every audio-tuning slider",
    },
    "lib/main.dart:4380": {
        "anchor": "onEditingComplete",
        "abstract": "CONFIG_EDIT_IMMEDIATE",
        "note": "keywords field; parsed on editing-complete, not on every keystroke",
    },
    "lib/main.dart:4390": {
        "anchor": "onEditingComplete",
        "abstract": "CONFIG_EDIT_IMMEDIATE",
        "note": "safety words field",
    },
    "lib/main.dart:4416": {
        "anchor": "_setCloudTranscriptionEnabled",
        "abstract": "STT_CONSENT_TOGGLE",
        "note": "enabling opens a consent dialog before it arms sttEnabled",
    },
    "lib/main.dart:4542": {
        "anchor": "onChangeEnd",
        "abstract": "CONFIG_EDIT_IMMEDIATE",
        "note": "shared release handler for every acoustic slider",
    },
    "lib/main.dart:5732": {
        "anchor": "onUploadEnabledChanged",
        "abstract": "CONFIG_EDIT_DEFERRED",
        "note": "Cloud upload switch; local setState only until Save Configuration",
    },
    "lib/main.dart:5829": {
        "anchor": "onProviderChanged",
        "abstract": "CONFIG_EDIT_DEFERRED",
        "note": "storage destination; local setState only until Save Configuration",
    },
    "lib/src/widgets/supabase_auth_form.dart:99": {
        "anchor": "onFieldSubmitted",
        "abstract": "AUTH_REQUEST_OTP",
        "note": "keyboard submit on the email field is a second path to the same command",
    },
    "lib/src/widgets/supabase_auth_form.dart:119": {
        "anchor": "onPressed",
        "abstract": "AUTH_REQUEST_OTP",
        "note": "Email me a 6-digit code",
    },
    "lib/src/widgets/supabase_auth_form.dart:161": {
        "anchor": "onFieldSubmitted",
        "abstract": "AUTH_SUBMIT_OTP",
        "note": "keyboard submit on the code field",
    },
    "lib/main.dart:2318": {
        "anchor": "canSubmitRange",
        "abstract": "SAVE_RANGE_PERMANENT",
        "note": "Save Permanently; label lives on the child icon+text, not the button",
    },
    "lib/main.dart:4427": {
        "anchor": "onEditingComplete",
        "abstract": "CONFIG_EDIT_IMMEDIATE",
        "note": "STT endpoint URL field",
    },
    "lib/main.dart:5442": {
        "anchor": "onPressed: null",
        "abstract": "CAPTURE_START",
        "note": "the Starting… variant; onPressed is null, so it is never tappable",
    },
    "lib/src/widgets/supabase_auth_form.dart:175": {
        "anchor": "_submitCode",
        "abstract": "AUTH_SUBMIT_OTP",
        "note": "Sign in",
    },
    "lib/src/widgets/supabase_auth_form.dart:192": {
        "anchor": "_resendCode",
        "abstract": "AUTH_RESEND_OTP",
        "note": "Resend; sends a second real OTP email",
    },
    "lib/src/widgets/supabase_mfa_gate.dart:497": {
        "anchor": "_dismissToast",
        "abstract": "MFA_TOAST_DISMISS",
        "note": "one per overlay toast, at most three",
    },
    "lib/src/widgets/supabase_auth_panel.dart:160": {
        "anchor": "onFieldSubmitted",
        "abstract": "DEAD_CODE_AFFORDANCE",
        "note": "main.dart imports supabase_auth_form.dart, not this panel",
    },
    "lib/src/widgets/supabase_auth_panel.dart:182": {
        "anchor": "_requestCode",
        "abstract": "DEAD_CODE_AFFORDANCE",
        "note": "unreachable in the shipped app; its keys look like the live ones",
    },
    "lib/src/widgets/supabase_auth_panel.dart:212": {
        "anchor": "_submitCode",
        "abstract": "DEAD_CODE_AFFORDANCE",
        "note": "unreachable in the shipped app",
    },
    "lib/src/widgets/supabase_auth_panel.dart:228": {
        "anchor": "_submitCode",
        "abstract": "DEAD_CODE_AFFORDANCE",
        "note": "unreachable in the shipped app",
    },
    "lib/src/widgets/supabase_auth_panel.dart:242": {
        "anchor": "_resendCode",
        "abstract": "DEAD_CODE_AFFORDANCE",
        "note": "unreachable in the shipped app",
    },
    "lib/src/widgets/supabase_mfa_gate.dart:446": {
        "anchor": "SnackBarAction",
        "abstract": "NOOP_DISMISS",
        "note": "fallback path only, when no root Overlay exists",
    },
    "lib/src/widgets/supabase_mfa_gate.dart:140": {
        "anchor": "Clipboard.setData",
        "abstract": "COPY_TOTP_SECRET",
        "note": "puts the TOTP shared secret on the system clipboard",
    },
}

# Abstract actions that exist only as platform or injected events. Kept here so
# the alphabet has one home; the model's guards live in
# `formal/android_action_model.py`.
PLATFORM_ACTIONS: dict[str, dict] = {
    "PERM_GRANT_MIC": {"source": "adb shell pm grant android.permission.RECORD_AUDIO"},
    "PERM_DENY_MIC": {"source": "adb shell pm revoke android.permission.RECORD_AUDIO"},
    "PERM_REVOKE_MIC_WHILE_RUNNING": {"source": "adb shell pm revoke during capture"},
    "PERM_GRANT_NOTIF": {"source": "adb shell pm grant android.permission.POST_NOTIFICATIONS"},
    "PERM_DENY_EXACT_ALARM": {"source": "Settings ▸ Alarms & reminders"},
    "LIFECYCLE_PAUSE": {"source": "adb shell input keyevent KEYCODE_HOME"},
    "LIFECYCLE_RESUME": {"source": "adb shell am start -n <activity>"},
    "LIFECYCLE_DETACH": {"source": "adb shell am force-stop"},
    "PROCESS_DEATH": {"source": "adb shell am kill"},
    "FGS_TIMEOUT": {"source": "Android 14+ microphone foreground-service time limit"},
    "DEVICE_REBOOT": {"source": "adb reboot"},
    "AUDIO_INTERRUPT_BEGIN": {"source": "incoming call or alarm takes audio focus"},
    "AUDIO_INTERRUPT_END": {"source": "audio focus returns; iOS may never deliver it"},
    "CAPTURE_STREAM_ERROR": {"source": "PCM stream onError"},
    "CAPTURE_CHUNK": {"source": "a PCM buffer arrives; the liveness heartbeat"},
    "WATCHDOG_TICK": {"source": "the recorder's 1s periodic watchdog"},
    "NET_OFFLINE": {"source": "adb shell svc data disable / svc wifi disable"},
    "NET_WIFI": {"source": "adb shell svc wifi enable"},
    "NET_CELLULAR": {"source": "adb shell svc data enable"},
    "POWER_CHARGING": {"source": "adb shell dumpsys battery set ac 1"},
    "POWER_LOW_BATTERY": {"source": "adb shell dumpsys battery set level 5"},
    "STORAGE_LOW": {"source": "free space below the 2 GiB floor"},
    "ALARM_FIRED": {"source": "a schedule alarm fires in the background isolate"},
    "NOTIFICATION_TAP": {"source": "tapping the persistent capture notification"},
    "DEEP_LINK_AUTH": {"source": "sonusauris://auth/callback"},
    "DEEP_LINK_INVITE": {"source": "sonusauris://invite/join"},
    # Asynchronous completions. Not affordances -- nothing on screen invokes
    # them -- but they are the second half of an action the user DID invoke,
    # and the window between the two halves is where the ordering hazards live.
    # An alphabet without them cannot express "tap another row while the first
    # playlist is still loading".
    "PLAYBACK_LOAD_LANDS": {
        "source": "the playlist finishes building; playback_service.dart:235 loadSucceeded"
    },
    "PLAYBACK_LOAD_FAILS": {
        "source": "the playlist fails to build, or builds EMPTY; playback_service.dart:225 loadFailed"
    },
    "MFA_ENROLLMENT_REQUIRED": {
        "source": "the MFA gate finds no verified factor; app_controller.dart:2210"
    },
    "MFA_CHECK_FAILS": {
        "source": "reading the MFA factor list throws; app_controller.dart:2219 _markMfaCheckFailed"
    },
    "TOKEN_REFRESH_OK": {"source": "the refresh timer fires and succeeds"},
    "TOKEN_REFRESH_FAIL": {"source": "the refresh timer fires and fails"},
    "TOKEN_EXPIRE": {"source": "the access token passes its expiry"},
    "SESSION_MAX_LIFETIME": {"source": "session age passes 105 days"},
    "DEVICE_REVOKED_REMOTE": {"source": "the 10-minute heartbeat reads a revoked row"},
    "PRESENCE_JOIN_OK": {"source": "phx_reply status ok on the presence socket"},
    "PRESENCE_FRAME": {"source": "presence_state or presence_diff arrives"},
    "PRESENCE_ERROR": {"source": "phx_error, phx_close, or a socket error"},
    "SOCKET_STALE_READY_ERROR": {"source": "a superseded channel.ready fails (F4)"},
    "MFA_APPEARS_MID_SESSION": {"source": "listFactors reports an unmet factor"},
    # Internal steps of a long-running operation. They are not affordances and
    # not public commands, but they are the points at which two operations can
    # interleave -- which is precisely what an ordering model is for. Without
    # them the read-modify-write race between an upload commit and a retention
    # commit (F1) cannot be expressed at all.
    "UPLOAD_COMMIT": {
        "source": "app_controller.dart:4605 _replaceSegment persists the upload result"
    },
    "UPLOAD_FINISH": {
        "source": "app_controller.dart:4601 the drain's finally clears _isUploading"
    },
    "RETENTION_START": {"source": "app_controller.dart:5464 _enforceRetention entered"},
    "RETENTION_DELETE_LOCAL": {
        "source": "segment_index.dart:330 tombstone written, then artifacts deleted"
    },
    "RETENTION_COMMIT": {
        "source": "app_controller.dart:5517 _segments.add(segments) publishes the result"
    },
    "AUTO_RESUME": {
        "source": "app_controller.dart:3468 _handleAutoResume consumes a resume request"
    },
    "APP_RELAUNCH": {"source": "the launcher icon is tapped after a process death"},
    "CONFIG_SAVE": {
        "source": "main.dart:3012 Save Configuration commits the deferred edits"
    },
    "CONSENT_TOGGLE": {"source": "main.dart:1211 an onboarding consent switch"},
    "DIALOG_OPEN": {
        "source": "showDialog; every destructive path opens one before acting"
    },
}

HOSTILE_ACTIONS: dict[str, dict] = {
    "INDEX_CORRUPT": {
        "target": "lib/src/services/segment_index.dart",
        "today": "quarantined and recovered; segments list silently becomes empty",
    },
    "JOURNAL_CORRUPT": {
        "target": "lib/src/services/segment_index.dart",
        "today": "StateError from loadSegments, permanently, for the install's life",
    },
    "ARTIFACT_INVENTORY_CORRUPT": {
        "target": "lib/src/services/segment_index.dart",
        "today": "StateError, same asymmetry as the journal",
    },
    "ORPHAN_FILE_PLANTED": {
        "target": "lib/src/services/segment_index.dart",
        "today": "adopted as a pending segment and uploaded",
    },
    "MALFORMED_PAGELET": {
        "target": "lib/src/pagelets/pagelet_protocol.dart",
        "today": "FormatException; strictest parser in the codebase",
    },
    "REPLAYED_PAGELET": {
        "target": "lib/src/pagelets/pagelet_protocol.dart",
        "today": "StateError, but only within a 128-entry replay window",
    },
    "MALFORMED_BACKEND_JSON": {
        "target": "lib/src/services/sound_recorder_backend_client.dart",
        "today": "unguarded jsonDecode at 18 call sites; FormatException escapes the upload path",
    },
    "MALFORMED_ALARM_ACTIONS": {
        "target": "lib/src/services/recording_schedule_platform.dart",
        "today": "unguarded jsonDecode inside the background alarm isolate",
    },
    "MALFORMED_PRESENCE_FRAME": {
        "target": "lib/src/services/supabase_device_presence_client.dart",
        "today": "dropped; presence must never interfere with recording",
    },
    "UNPINNED_MODEL_DOWNLOAD": {
        "target": "lib/src/services/recognition/model_manager.dart",
        "today": "perchBirds ships with an empty sha256, so no integrity check runs",
    },
}
