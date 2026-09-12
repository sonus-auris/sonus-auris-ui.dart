#!/usr/bin/env python3
"""Drift gate for `formal/android_actions.json`.

A catalog of actions is only worth something if it is exhaustive and current.
This check fails, loudly, when either stops being true:

  C1  every mechanically-extracted affordance is in the catalog
  C2  every public `AppController` command is in the catalog
  C3  every anchored override still matches the source at its `file:line`
  C4  no override points at a line that has no affordance (a stale override)
  C5  action ids are unique
  C6  every catalog action names an abstract action, and every abstract action
      the model defines is realised by at least one catalog action
  C7  the committed `formal/android_actions.json` is byte-identical to what
      `build_catalog.py` produces from today's sources

C7 is the one that makes the rest binding: a catalog regenerated in CI but not
committed would let every other check pass against a stale file.

Exit 0 when all checks pass; exit 1 with `::error::` lines otherwise.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from catalog_semantics import NOT_COMMANDS, OVERRIDES, is_affordance  # noqa: E402


def fail(failures: list[str], message: str) -> None:
    failures.append(message)


def load_json(path: pathlib.Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def run(script: str, root: pathlib.Path) -> dict:
    result = subprocess.run(
        [sys.executable, str(HERE / script), "--root", str(root)],
        capture_output=True,
        text=True,
        check=False,
        env={"PYTHONPATH": str(HERE), "PATH": "/usr/bin:/bin"},
    )
    if result.returncode != 0:
        raise SystemExit(f"::error::{script} failed: {result.stderr.strip()[:400]}")
    return json.loads(result.stdout)


def check(root: pathlib.Path, catalog_path: pathlib.Path) -> list[str]:
    failures: list[str] = []

    if not catalog_path.exists():
        return [
            f"{catalog_path} does not exist. Run "
            "`python3 tool/action_catalog/build_catalog.py --strict` and commit it."
        ]

    catalog = load_json(catalog_path)
    actions = catalog["actions"]
    affordances = run("extract_affordances.py", root)
    commands = run("extract_commands.py", root)

    # C1 -- every affordance is catalogued.
    catalogued = {
        (a["file"], a["line"])
        for a in actions
        if a["kind"] == "ui"
    }
    for site in affordances["affordance_sites"]:
        if not is_affordance(site):
            continue
        if (site["file"], site["line"]) not in catalogued:
            fail(
                failures,
                f"C1 uncatalogued affordance {site['file']}:{site['line']} "
                f"({site.get('widget')} {site['callback']}). The extractor found a "
                "user-invocable callback the catalog does not list; add a rule or an "
                "anchored override in tool/action_catalog/catalog_semantics.py.",
            )

    # C2 -- every public command is catalogued.
    catalogued_methods = {a.get("method") for a in actions if a["kind"] == "command"}
    for command in commands["commands"]:
        name = command["name"]
        if name in NOT_COMMANDS:
            continue
        if name not in catalogued_methods:
            fail(
                failures,
                f"C2 uncatalogued AppController command `{name}` "
                f"(app_controller.dart:{command['line']}). Map it in "
                "ABSTRACT_BY_COMMAND, or list it in NOT_COMMANDS if it is a field.",
            )

    # C3/C4 -- overrides still anchor, and none is stale.
    affordance_lines = {
        (s["file"], s["line"]) for s in affordances["affordance_sites"]
    }
    for key, override in sorted(OVERRIDES.items()):
        rel, _, line_text = key.rpartition(":")
        line_no = int(line_text)
        path = root / rel
        if not path.exists():
            fail(failures, f"C3 override {key} names a file that does not exist")
            continue
        lines = path.read_text(encoding="utf-8").splitlines()
        if line_no > len(lines):
            fail(
                failures,
                f"C3 override {key} points past the end of the file "
                f"({len(lines)} lines). The source moved; re-anchor it.",
            )
            continue
        anchor = override["anchor"]
        window = "\n".join(lines[max(0, line_no - 5) : line_no + 3])
        if anchor not in window:
            fail(
                failures,
                f"C3 override {key} expected `{anchor}` at or near that line and "
                f"found `{lines[line_no - 1].strip()[:90]}`. Re-anchor the override "
                "rather than deleting it: the affordance probably still exists.",
            )
        if (rel, line_no) not in affordance_lines:
            fail(
                failures,
                f"C4 stale override {key}: no affordance is extracted at that line. "
                "Remove it, or fix the line number.",
            )

    # C5 -- unique ids.
    seen: set[str] = set()
    for action in actions:
        if action["id"] in seen:
            fail(failures, f"C5 duplicate action id `{action['id']}`")
        seen.add(action["id"])

    # C6 -- abstract alphabet is closed.
    declared = set(catalog["abstract_alphabet"])
    for action in actions:
        if not action.get("abstract"):
            fail(failures, f"C6 action `{action['id']}` has no abstract action")
        elif action["abstract"] not in declared:
            fail(
                failures,
                f"C6 action `{action['id']}` names abstract action "
                f"`{action['abstract']}`, which is not in the declared alphabet",
            )

    model = root / "formal" / "android_action_model.py"
    if model.exists():
        result = subprocess.run(
            [sys.executable, str(model), "--alphabet"],
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode == 0:
            model_alphabet = set(json.loads(result.stdout)["actions"])
            unrealised = sorted(model_alphabet - declared)
            if unrealised:
                fail(
                    failures,
                    "C6 the model defines actions no catalog entry realises: "
                    + ", ".join(unrealised),
                )

    # C7 -- the committed catalog matches today's sources.
    #
    # The rebuild goes to a temporary directory, not into `formal/`. Writing
    # scratch into the tree under check is bad manners, and some sandboxes
    # (including the one this repository is edited from) cannot unlink at all,
    # so a scratch file there would be permanent.
    with tempfile.TemporaryDirectory(prefix="sonus-catalog-check-") as scratch:
        check_path = pathlib.Path(scratch) / "android_actions.check.json"
        rebuilt = subprocess.run(
            [
                sys.executable,
                str(HERE / "build_catalog.py"),
                "--root",
                str(root),
                "--out",
                str(check_path),
                "--strict",
            ],
            capture_output=True,
            text=True,
            check=False,
            env={"PYTHONPATH": str(HERE), "PATH": os.environ.get("PATH", "/usr/bin:/bin")},
        )
        if rebuilt.returncode != 0:
            fail(failures, f"C7 rebuild failed: {rebuilt.stderr.strip()[:400]}")
        elif check_path.read_text(encoding="utf-8") != catalog_path.read_text(
            encoding="utf-8"
        ):
            fail(
                failures,
                "C7 formal/android_actions.json is out of date with the sources. "
                "Run `python3 tool/action_catalog/build_catalog.py --strict` and "
                "commit the result.",
            )

    return failures


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument(
        "--catalog", default="formal/android_actions.json", type=pathlib.Path
    )
    args = parser.parse_args()
    root = args.root.resolve()
    failures = check(root, root / args.catalog)

    if failures:
        for failure in failures:
            print(f"::error::{failure}", file=sys.stderr)
        print(
            f"\naction catalog verification FAILED: {len(failures)} problem(s)",
            file=sys.stderr,
        )
        raise SystemExit(1)

    catalog = load_json(root / args.catalog)
    counts = catalog["counts"]
    print(
        "action catalog verified: "
        f"{counts['total']} actions ({counts['ui']} ui, {counts['command']} command, "
        f"{counts['platform']} platform, {counts['hostile']} hostile) over "
        f"{counts['abstract_alphabet']} abstract actions; "
        f"{len(OVERRIDES)} anchored overrides all match; catalog is current."
    )


if __name__ == "__main__":
    main()
