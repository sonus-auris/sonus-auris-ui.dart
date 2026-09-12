#!/usr/bin/env python3
"""Gate the relationship between the two engines over the Android action matrix.

`formal/android_action_model.py` (Python, explicit BFS to a depth bound) and
`formal/tlc/android_action_matrix.tla` (TLA+, exhaustive under TLC) are sold as
two engines over one abstraction. They are not identical, and that is fine --
the TLA+ module deliberately covers the capture / upload / retention core and
leaves the rest to the Python engine and to the dedicated modules. What is NOT
fine is the difference being undocumented, because then "10.2M states, no error
found" reads as covering things it never touched.

So the difference is written down, in `ENGINE_SCOPE` below, and this checks that
what is written down is still true:

  P1  every field of the TLA+ state record is a field of the Python `State`
      (the TLA+ engine may cover LESS, never something the Python engine has
      no name for)
  P2  every Python field absent from TLA+ is listed in `ENGINE_SCOPE`, with a
      reason -- an unlisted omission fails
  P3  every field listed in `ENGINE_SCOPE` is actually absent from TLA+ -- a
      stale entry, describing a gap that has since been closed, fails too
  P4  every action name in the TLA+ `Next` disjunction maps to a Python action
      via `ACTION_NAMES`, and that mapping is injective
  P5  every Python action absent from TLA+ is covered by an `ENGINE_SCOPE`
      field or listed in `ACTIONS_NOT_IN_TLA`

P3 and P5 are what make this more than a comment. A note saying "playback is
not modelled in TLA+" is worth nothing once playback IS modelled there; this
turns that note into something that fails when it goes stale.

    python3 tool/action_catalog/check_engine_parity.py
"""

from __future__ import annotations

import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent

# Python state fields the TLA+ module does not carry, and why. Adding a field
# to the Python model without either adding it to TLA+ or listing it here is a
# failure, not a warning.
ENGINE_SCOPE: dict[str, str] = {
    "playback": (
        "the playback session has its own dedicated and exhaustively checked "
        "TLA+ module, formal/tlc/playback_session.tla, with a five-phase "
        "state machine the matrix's coarse encoding could not express. "
        "Modelling it twice at two fidelities would make a disagreement "
        "between the engines uninformative."
    ),
    "seeked_while_loading": (
        "a playback ghost: it records that a seek was issued while the "
        "playlist was still loading, the held-seek path. Same reason as "
        "`playback` -- formal/tlc/playback_session.tla models where that seek "
        "actually lands, which this coarse encoding could not."
    ),
    "played_without_local_audio": (
        "a playback ghost: it records that retention deleted the last local "
        "segment while a session was loaded or loading. Same reason as "
        "`playback`."
    ),
    "perm_notif": (
        "notification permission gates only whether a foreground-service "
        "notification is VISIBLE, never whether capture runs. No safety "
        "property in either engine reads it."
    ),
    "storage_low": (
        "storage pressure is an input to retention scheduling, which the "
        "matrix abstracts to a boolean `retention_running`. Modelling the "
        "trigger without modelling the deadline would be decoration."
    ),
    "index_corrupt": (
        "index corruption and its recovery are covered by "
        "formal/retention_journal_model.py, which models the on-disk journal "
        "the matrix abstracts away."
    ),
    "dialog_open": (
        "modality is a UI property. It gates which affordances are reachable, "
        "which the ordered-pair corpus already encodes, and it gates no "
        "state transition the matrix cares about."
    ),
}

# Python actions that CAN change a field both engines carry, yet have no TLA+
# counterpart. Every entry is a state the second engine cannot reach, so each
# needs a reason. Which actions belong here is DERIVED, not asserted: the check
# below runs the Python engine and records, per action, which shared fields it
# actually changes. An action that changes nothing is a stutter and needs no
# entry, because a second engine over it would add nothing to the state graph.
ACTIONS_NOT_IN_TLA: dict[str, str] = {
    "CAPTURE_RESTART": (
        "restartRecording is exactly CAPTURE_STOP followed by CAPTURE_START, "
        "both of which the TLA+ module has. Every state it reaches is reached "
        "there by the two-step sequence, so the module loses reachability "
        "only for the ATOMIC restart -- and restartRecording is not atomic in "
        "the Dart either (app_controller.dart:3453 awaits the stop)."
    ),
    "DEVICE_REVOKE": (
        "revoking THIS device from the account screen sets the same field, to "
        "the same value, as DEVICE_REVOKED_REMOTE, which the TLA+ module has. "
        "The two differ in who initiated it, which no modelled property reads."
    ),
    "MFA_REFRESH": (
        "clears MFA_CHECK_FAILED back to MFA_REQUIRED. The TLA+ module encodes "
        "mfa as {none, required} only, so it has no MFA_CHECK_FAILED for this "
        "to clear. Both states sit at AAL1, which mayRecord already rejects, "
        "so the narrower encoding loses no authorisation reasoning."
    ),
    "MFA_ENROLL_TOTP": (
        "moves MFA_ENROLL to MFA_REQUIRED. Same reason: the TLA+ mfa encoding "
        "has neither MFA_ENROLL nor MFA_CHECK_FAILED."
    ),
    "MFA_ENROLLMENT_REQUIRED": (
        "enters MFA_ENROLL, which the TLA+ mfa encoding does not have."
    ),
    "MFA_CHECK_FAILS": (
        "enters MFA_CHECK_FAILED, which the TLA+ mfa encoding does not have."
    ),
    "INDEX_CORRUPT": (
        "quarantines a corrupt segment index, which empties `local_segments` "
        "as a side effect -- so it changes a shared field. The TLA+ module has "
        "JOURNAL_CORRUPT, the tombstone-journal twin, and covers the "
        "enumeration properties through it. Index corruption itself, and its "
        "self-healing recovery, are modelled at full fidelity in "
        "formal/retention_journal_model.py, which carries the on-disk "
        "structure the matrix abstracts away."
    ),
    "NOTIFICATION_TAP": (
        "REAL GAP, deliberately recorded rather than closed. Tapping the "
        "persistent capture notification sets foreground=TRUE without the "
        "app having been resumed through the lifecycle -- it is the ONLY "
        "action that raises foreground other than LIFECYCLE_RESUME, and the "
        "TLA+ module has no counterpart. Every state it reaches is also "
        "reached by LIFECYCLE_RESUME from the same predecessor, so no state "
        "is lost; what is lost is the ORDERING of a notification tap against "
        "the capture actions, which only the Python engine's ordered-pair "
        "corpus covers."
    ),
}

# TLA+ action name -> Python action name. TLA+ uses CamelCase, the Python model
# SCREAMING_SNAKE, and a few differ by more than case.
ACTION_NAMES: dict[str, str] = {
    "AuthSubmitOtp": "AUTH_SUBMIT_OTP",
    "MfaVerify": "MFA_VERIFY",
    "MfaAppearsMidSession": "MFA_APPEARS_MID_SESSION",
    "OnboardingFinish": "ONBOARDING_FINISH",
    "SignOut": "SIGN_OUT",
    "TokenExpire": "TOKEN_EXPIRE",
    "TokenRefreshOk": "TOKEN_REFRESH_OK",
    "TokenRefreshFail": "TOKEN_REFRESH_FAIL",
    "DeviceRevokedRemote": "DEVICE_REVOKED_REMOTE",
    "PermGrantMic": "PERM_GRANT_MIC",
    "PermDenyMic": "PERM_DENY_MIC",
    "PermRevokeMicWhileRunning": "PERM_REVOKE_MIC_WHILE_RUNNING",
    "CaptureStart": "CAPTURE_START",
    "CaptureStop": "CAPTURE_STOP",
    "CaptureChunk": "CAPTURE_CHUNK",
    "AudioInterruptBegin": "AUDIO_INTERRUPT_BEGIN",
    "AudioInterruptEnd": "AUDIO_INTERRUPT_END",
    "CaptureStreamError": "CAPTURE_STREAM_ERROR",
    "WatchdogTick": "WATCHDOG_TICK",
    "AutoResume": "AUTO_RESUME",
    "FgsTimeout": "FGS_TIMEOUT",
    "LifecyclePause": "LIFECYCLE_PAUSE",
    "LifecycleResume": "LIFECYCLE_RESUME",
    "ProcessDeath": "PROCESS_DEATH",
    "AppRelaunch": "APP_RELAUNCH",
    "NetOfflineAct": "NET_OFFLINE",
    "NetWifiAct": "NET_WIFI",
    "NetCellularAct": "NET_CELLULAR",
    "PowerCharging": "POWER_CHARGING",
    "PowerLowBattery": "POWER_LOW_BATTERY",
    "UploadDrain": "UPLOAD_DRAIN",
    "UploadCommit": "UPLOAD_COMMIT",
    "UploadFinish": "UPLOAD_FINISH",
    "RetentionStart": "RETENTION_START",
    "RetentionDeleteLocal": "RETENTION_DELETE_LOCAL",
    "RetentionCommit": "RETENTION_COMMIT",
    "JournalCorrupt": "JOURNAL_CORRUPT",
    "OrphanFilePlanted": "ORPHAN_FILE_PLANTED",
    "AccountDelete": "ACCOUNT_DELETE",
}

# Python state field -> the TLA+ record field it is spelled as. Only the ones
# that are not a straight snake_case -> camelCase transliteration.
FIELD_SPELLING = {
    "net": "net",
    "consent_mic": "consentMic",
}


def camel(snake: str) -> str:
    head, *rest = snake.split("_")
    return head + "".join(part.title() for part in rest)


def tla_record_fields(text: str) -> set[str]:
    """The field names of the `s = [ ... ]` record in Init."""
    match = re.search(r"^Init ==\s*\n\s*s = \[(.*?)\]\s*$", text, re.S | re.M)
    if match is None:
        raise SystemExit("::error::could not find the Init state record in the TLA+ module")
    return set(re.findall(r"([A-Za-z][A-Za-z0-9]*)\s*\|->", match.group(1)))


def tla_next_actions(text: str) -> set[str]:
    match = re.search(r"^Next ==\s*\n((?:\s+\\/.*\n)+)", text, re.M)
    if match is None:
        raise SystemExit("::error::could not find the Next disjunction in the TLA+ module")
    return set(re.findall(r"\\/\s*([A-Za-z][A-Za-z0-9]*)", match.group(1)))


def main() -> None:
    sys.path.insert(0, str(ROOT / "formal"))
    from android_action_model import ACTIONS, State  # noqa: E402

    tla_text = (ROOT / "formal/tlc/android_action_matrix.tla").read_text(encoding="utf-8")
    tla_fields = tla_record_fields(tla_text)
    tla_actions = tla_next_actions(tla_text)

    python_fields = {f.name for f in State.__dataclass_fields__.values()}
    spelled = {name: FIELD_SPELLING.get(name, camel(name)) for name in python_fields}
    reverse = {v: k for k, v in spelled.items()}

    problems: list[str] = []

    # P1 -- nothing in TLA+ that the Python model has no name for.
    for field in sorted(tla_fields - set(reverse)):
        problems.append(
            f"P1 the TLA+ state record has `{field}`, which is not a field of "
            "the Python `State`. One engine has grown a concept the other "
            "cannot express, so they are no longer two engines over one "
            "abstraction."
        )

    covered = {reverse[f] for f in tla_fields if f in reverse}
    missing = python_fields - covered

    # P2 -- every omission is declared.
    for field in sorted(missing - set(ENGINE_SCOPE)):
        problems.append(
            f"P2 Python `State.{field}` has no counterpart in the TLA+ module "
            "and is not listed in ENGINE_SCOPE. Either transliterate it into "
            "formal/tlc/android_action_matrix.tla, or add it to ENGINE_SCOPE "
            "with the reason it is out of scope there."
        )

    # P3 -- no declaration outlives the gap it describes.
    for field in sorted(set(ENGINE_SCOPE) - missing):
        if field not in python_fields:
            problems.append(
                f"P3 ENGINE_SCOPE lists `{field}`, which is not a field of the "
                "Python `State` at all. Remove the entry."
            )
        else:
            problems.append(
                f"P3 ENGINE_SCOPE says `{field}` is not modelled in TLA+, but "
                "it is. The note is stale and now UNDERSTATES what the second "
                "engine covers. Remove the entry."
            )

    # P4 -- the action mapping is total over TLA+ and injective.
    python_actions = set(ACTIONS)
    for name in sorted(tla_actions - set(ACTION_NAMES)):
        problems.append(
            f"P4 the TLA+ `Next` disjunction has `{name}`, which ACTION_NAMES "
            "does not map to a Python action."
        )
    for name in sorted(set(ACTION_NAMES) - tla_actions):
        problems.append(
            f"P4 ACTION_NAMES maps `{name}`, which is no longer in the TLA+ "
            "`Next` disjunction. Remove the entry."
        )
    seen: dict[str, str] = {}
    for tla_name, py_name in sorted(ACTION_NAMES.items()):
        if py_name in seen:
            problems.append(
                f"P4 ACTION_NAMES maps both `{seen[py_name]}` and `{tla_name}` "
                f"onto `{py_name}`. The mapping must be injective, or one TLA+ "
                "action is silently unchecked against its Python twin."
            )
        seen[py_name] = tla_name
        if py_name not in python_actions:
            problems.append(
                f"P4 ACTION_NAMES maps `{tla_name}` -> `{py_name}`, which is "
                "not a registered Python action."
            )

    # P5 -- DERIVED, not asserted. Explore the Python state space and record,
    # per action, which fields it actually changes. Then:
    #
    #   an action that changes NOTHING is a stutter -- a second engine over it
    #     would add no state and no edge, so its absence costs nothing;
    #   an action that changes ONLY scoped-out fields is explained by the
    #     ENGINE_SCOPE entry for one of those fields;
    #   an action that changes a SHARED field and has no TLA+ counterpart is a
    #     state the second engine cannot reach, and needs its own reason.
    #
    # Deriving this is the point. Asserted lists rot: an action that gains a
    # side effect quietly moves between these classes, and prose never notices.
    from android_action_model import INIT, explore  # noqa: E402

    result = explore(max_states=200_000, max_depth=5, project_ghosts=True)
    states = result["states"] if isinstance(result, dict) and "states" in result else None
    if states is None:
        # `explore` returns a report; re-walk to collect states ourselves.
        seen = {INIT}
        frontier = [INIT]
        for _ in range(5):
            nxt = []
            for state in frontier:
                for _name, (guard, effect) in ACTIONS.items():
                    if not guard(state):
                        continue
                    out = effect(state)
                    if out not in seen:
                        seen.add(out)
                        nxt.append(out)
            frontier = nxt
            if not frontier:
                break
        states = seen

    changes: dict[str, set[str]] = {name: set() for name in ACTIONS}
    for state in states:
        for name, (guard, effect) in ACTIONS.items():
            if not guard(state):
                continue
            out = effect(state)
            if out is state or out == state:
                continue
            for field in python_fields:
                if getattr(state, field) != getattr(out, field):
                    changes[name].add(field)

    scoped = set(ENGINE_SCOPE)
    in_tla = set(ACTION_NAMES.values())
    stutters: list[str] = []
    scoped_only: list[str] = []
    real_gaps: list[str] = []
    for name in sorted(set(ACTIONS) - in_tla):
        touched = changes[name]
        if not touched:
            stutters.append(name)
        elif touched <= scoped:
            scoped_only.append(name)
        else:
            real_gaps.append(name)

    for name in real_gaps:
        if name not in ACTIONS_NOT_IN_TLA:
            shared = sorted(changes[name] - scoped)
            problems.append(
                f"P5 Python action `{name}` changes {shared}, which the TLA+ "
                "module carries, yet has no TLA+ counterpart. That is a state "
                "the second engine cannot reach. Transliterate it into "
                "formal/tlc/android_action_matrix.tla, or list it in "
                "ACTIONS_NOT_IN_TLA with the reason the gap is acceptable."
            )
    for name in sorted(ACTIONS_NOT_IN_TLA):
        if name not in ACTIONS:
            problems.append(
                f"P5 ACTIONS_NOT_IN_TLA lists `{name}`, which is not a "
                "registered Python action. Remove the entry."
            )
        elif name in in_tla:
            problems.append(
                f"P5 ACTIONS_NOT_IN_TLA says `{name}` is Python-only, but "
                "ACTION_NAMES maps a TLA+ action onto it. The note is stale."
            )
        elif name not in real_gaps:
            kind = "a stutter" if name in stutters else (
                "confined to scoped-out fields " + str(sorted(changes[name]))
            )
            problems.append(
                f"P5 ACTIONS_NOT_IN_TLA gives a reason for `{name}`, but it is "
                f"{kind}, so its absence from TLA+ needs no reason. The entry "
                "overstates the gap -- remove it."
            )

    for problem in problems:
        print(f"::error::{problem}", file=sys.stderr)

    if problems:
        print(
            f"\nengine parity FAILED: {len(problems)} problem(s)",
            file=sys.stderr,
        )
        raise SystemExit(1)

    print(
        f"engine parity: {len(tla_fields)} of {len(python_fields)} state fields "
        f"and {len(tla_actions)} of {len(python_actions)} actions are carried by "
        "BOTH engines."
    )
    print(
        f"  {len(stutters)} Python-only action(s) are stutters (change nothing; "
        "a second engine would add no state)"
    )
    print(
        f"  {len(scoped_only)} change only fields listed in ENGINE_SCOPE "
        f"({', '.join(sorted(ENGINE_SCOPE))})"
    )
    print(
        f"  {len(real_gaps)} change a SHARED field and are genuinely absent "
        f"from TLA+, each with a recorded reason: {', '.join(real_gaps)}"
    )
    print(
        "The TLC run covers the capture/upload/retention core. It does NOT "
        "cover playback -- formal/tlc/playback_session.tla does, separately "
        "and at higher fidelity."
    )


if __name__ == "__main__":
    main()
