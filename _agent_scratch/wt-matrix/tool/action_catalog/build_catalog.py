#!/usr/bin/env python3
"""Build `formal/android_actions.json` — the action alphabet of the Android app.

Merges the two mechanical extractions with the curated semantics into one
machine-readable catalog that everything downstream reads:

    formal/android_action_model.py     guards, effects, invariants, corpora
    formal/android_action_matrix.qnt   the same alphabet, checked symbolically
    integration_test/support/          the on-device driver's finder table
    test/generated/                    the headless replay corpus

Resolution order for a UI affordance's abstract action:

    1. an explicit entry in `OVERRIDES` (anchored, so it cannot rot)
    2. the AppController command the callback resolves to, mechanically
    3. a label rule
    4. a widget-kind rule
    5. local-state-only classification (`setState`, `Navigator.pop`)

Anything that reaches step 5 without a classification is a hard error: the
catalog is only worth something if it is exhaustive.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from catalog_semantics import (  # noqa: E402
    ABSTRACT_BY_COMMAND,
    APPLE_ONLY,
    DESTINATION_BY_SURFACE,
    DESTRUCTIVE,
    EXTERNAL,
    HOSTILE_ACTIONS,
    is_affordance,
    LABEL_RULES,
    NOT_COMMANDS,
    NO_ANDROID_UI,
    OVERRIDES,
    PLATFORM_ACTIONS,
    SURFACE_BY_CLASS,
    WIDGET_RULES,
)


class CatalogError(SystemExit):
    def __init__(self, message: str) -> None:
        super().__init__(f"::error::{message}")


def run_extractor(script: str, root: pathlib.Path) -> dict:
    result = subprocess.run(
        [sys.executable, str(HERE / script), "--root", str(root)],
        capture_output=True,
        text=True,
        check=False,
        env={"PYTHONPATH": str(HERE), "PATH": "/usr/bin:/bin"},
    )
    if result.returncode != 0:
        raise CatalogError(f"{script} failed: {result.stderr.strip()[:400]}")
    return json.loads(result.stdout)


def slug(text: str) -> str:
    keep = [c.lower() if c.isalnum() else "-" for c in text]
    out = "".join(keep)
    while "--" in out:
        out = out.replace("--", "-")
    return out.strip("-")[:48] or "unnamed"


def classify_affordance(site: dict) -> tuple[str, str]:
    """Return (abstract action, how it was decided)."""
    anchor_key = f"{site['file']}:{site['line']}"
    override = OVERRIDES.get(anchor_key)
    if override is not None:
        return override["abstract"], "override"

    for command in site.get("resolved_controller_calls") or []:
        if command in ABSTRACT_BY_COMMAND:
            return ABSTRACT_BY_COMMAND[command], f"controller:{command}"

    labels = site.get("labels") or []
    # Exact first. Substring matching is allowed only for long, distinctive
    # needles: `Start` as a substring turns `Start  ${_clockLabel(start)}` --
    # the playback range picker -- into the recorder's Start button.
    for needle, abstract in LABEL_RULES:
        if any(label.strip() == needle for label in labels):
            return abstract, f"label={needle}"
    for needle, abstract in LABEL_RULES:
        if len(needle) >= 12 and any(needle in label for label in labels):
            return abstract, f"label~{needle}"

    widget = (site.get("widget") or "").split(".")[0]
    for needle, abstract in WIDGET_RULES:
        if widget == needle:
            return abstract, f"widget:{needle}"

    if site.get("pops_route"):
        return "DIALOG_ANSWER", "navigator-pop"
    if site.get("opens_dialog"):
        return "DIALOG_OPEN", "show-dialog"
    if site.get("sets_state"):
        return "LOCAL_STATE_EDIT", "set-state"
    return "", ""


def build_ui_actions(sites: list[dict]) -> tuple[list[dict], list[dict]]:
    actions: list[dict] = []
    unclassified: list[dict] = []
    used_ids: set[str] = set()

    for site in sites:
        if not is_affordance(site):
            continue
        abstract, how = classify_affordance(site)
        if not abstract:
            unclassified.append(site)
            continue

        surface = SURFACE_BY_CLASS.get(site.get("enclosing_class") or "", "unmapped")
        label = next(iter(site.get("labels") or []), "")
        base = f"ui.{surface}.{slug(label) if label else slug(abstract)}"
        identifier = base
        suffix = 2
        while identifier in used_ids:
            identifier = f"{base}-{suffix}"
            suffix += 1
        used_ids.add(identifier)

        actions.append(
            {
                "id": identifier,
                "kind": "ui",
                "abstract": abstract,
                "classified_by": how,
                "surface": surface,
                "destination": DESTINATION_BY_SURFACE.get(surface),
                "file": site["file"],
                "line": site["line"],
                "anchor": OVERRIDES.get(f"{site['file']}:{site['line']}", {}).get(
                    "anchor", site["callback"]
                ),
                "widget": site.get("widget"),
                "callback": site["callback"],
                "labels": site.get("labels") or [],
                "key": next(iter(site.get("keys") or []), None),
                "enabled_when": site.get("enabled_when"),
                "permanently_disabled": bool(site.get("disabled")),
                "controller": (site.get("resolved_controller_calls") or [None])[0],
                "forward_chain": site.get("forward_chain") or [],
                "destructive": abstract in DESTRUCTIVE,
                "external": abstract in EXTERNAL,
                "apple_only": abstract in APPLE_ONLY,
                "dead_code": surface == "dead_code",
                "note": OVERRIDES.get(f"{site['file']}:{site['line']}", {}).get("note"),
            }
        )
    return actions, unclassified


def build_command_actions(commands: list[dict]) -> tuple[list[dict], list[str]]:
    actions: list[dict] = []
    missing: list[str] = []
    for command in commands:
        name = command["name"]
        if name in NOT_COMMANDS:
            continue
        abstract = ABSTRACT_BY_COMMAND.get(name)
        if abstract is None:
            missing.append(name)
            continue
        actions.append(
            {
                "id": f"command.{slug(name)}",
                "kind": "command",
                "abstract": abstract,
                "classified_by": "app-controller-surface",
                "surface": "controller",
                "destination": None,
                "file": "lib/src/app/app_controller.dart",
                "line": command["line"],
                "anchor": name,
                "method": name,
                "returns": command["returns"],
                "guards": command["guards"],
                "guard_count": len(command["guards"]),
                "destructive": abstract in DESTRUCTIVE,
                "external": abstract in EXTERNAL,
                "apple_only": abstract in APPLE_ONLY,
                "reachable_from_android_ui": abstract not in NO_ANDROID_UI,
            }
        )
    return actions, missing


def build_platform_actions() -> list[dict]:
    return [
        {
            "id": f"platform.{slug(name)}",
            "kind": "platform",
            "abstract": name,
            "classified_by": "curated",
            "surface": "platform",
            "destination": None,
            "source": meta["source"],
            "destructive": False,
            "external": False,
        }
        for name, meta in sorted(PLATFORM_ACTIONS.items())
    ]


def build_hostile_actions() -> list[dict]:
    return [
        {
            "id": f"hostile.{slug(name)}",
            "kind": "hostile",
            "abstract": name,
            "classified_by": "curated",
            "surface": "injected",
            "destination": None,
            "target": meta["target"],
            "behaviour_today": meta["today"],
            "destructive": False,
            "external": False,
        }
        for name, meta in sorted(HOSTILE_ACTIONS.items())
    ]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument("--out", default="formal/android_actions.json", type=pathlib.Path)
    parser.add_argument(
        "--strict",
        action="store_true",
        help="fail when any affordance is unclassified (the CI setting)",
    )
    args = parser.parse_args()
    root = args.root.resolve()

    affordances = run_extractor("extract_affordances.py", root)
    commands = run_extractor("extract_commands.py", root)

    ui_actions, unclassified = build_ui_actions(affordances["affordance_sites"])
    command_actions, missing = build_command_actions(commands["commands"])
    platform_actions = build_platform_actions()
    hostile_actions = build_hostile_actions()

    if missing:
        raise CatalogError(
            "AppController grew public commands the catalog does not know: "
            + ", ".join(sorted(missing))
            + ". Add each to ABSTRACT_BY_COMMAND (or to NOT_COMMANDS if it is a "
            "field or constant) in tool/action_catalog/catalog_semantics.py."
        )

    if unclassified and args.strict:
        detail = "; ".join(
            f"{s['file']}:{s['line']} {s.get('widget')} {s['callback']}"
            for s in unclassified[:12]
        )
        raise CatalogError(
            f"{len(unclassified)} affordance(s) could not be classified: {detail}. "
            "Add a LABEL_RULES entry or an anchored OVERRIDES entry for each."
        )

    all_actions = ui_actions + command_actions + platform_actions + hostile_actions
    alphabet = sorted({a["abstract"] for a in all_actions})

    payload = {
        "schema_version": 1,
        "generator": "tool/action_catalog/build_catalog.py",
        "claim": (
            "Every user-invocable action of the Android app, enumerated from source. "
            "UI affordances and AppController commands are extracted mechanically; "
            "platform events and hostile inputs are curated and anchored. "
            "tool/action_catalog/verify_catalog.py is the drift gate."
        ),
        "counts": {
            "ui": len(ui_actions),
            "command": len(command_actions),
            "platform": len(platform_actions),
            "hostile": len(hostile_actions),
            "total": len(all_actions),
            "abstract_alphabet": len(alphabet),
            "unclassified": len(unclassified),
            "destructive": sum(1 for a in all_actions if a.get("destructive")),
            "external": sum(1 for a in all_actions if a.get("external")),
        },
        "abstract_alphabet": alphabet,
        "actions": all_actions,
        "unclassified": unclassified,
        "extraction": {
            "affordances": affordances["counts"],
            "commands": commands["counts"],
        },
    }

    out = args.out if args.out.is_absolute() else root / args.out
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    counts = payload["counts"]
    print(
        f"wrote {args.out}: {counts['total']} actions "
        f"({counts['ui']} ui, {counts['command']} command, "
        f"{counts['platform']} platform, {counts['hostile']} hostile) "
        f"over {counts['abstract_alphabet']} abstract actions; "
        f"{counts['unclassified']} unclassified"
    )


if __name__ == "__main__":
    main()
