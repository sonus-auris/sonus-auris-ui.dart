#!/usr/bin/env python3
"""Extract the public command surface of `AppController`.

Every public method on `AppController` is something a UI callback, a platform
event, a notification tap or a timer can invoke. Together with the affordance
extractor this is the second half of the action alphabet's denominator: a
catalog that does not account for a public method here fails `verify_catalog.py`.

For each method it records the signature, whether it returns a `Future`, and —
the part that matters for a formal model — the **guard**: the early `return` /
`throw` statements in the first few statements of the body, which is what
decides whether an action is enabled in a given state.

Output: JSON on stdout, or to `--out`.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

from extract_affordances import strip_noise

CLASS_START = re.compile(r"^class\s+AppController\b")

# `Future<void> startRecording({bool scheduleInitiated = false}) async {`
# `void acceptContextConsent() {`
# `bool get isRecordingPaused => ...;`
# `@override Future<List<MfaFactor>> refreshMfaFactors() async {`
MEMBER = re.compile(
    r"^  (?P<mods>(?:@override\s+)?(?:static\s+)?(?:late\s+)?(?:final\s+)?)"
    r"(?P<type>[A-Za-z_][\w<>,\s\?\.]*?)\s+"
    r"(?P<kind>get\s+)?(?P<name>[A-Za-z_][A-Za-z0-9_]*)"
    r"(?P<tail>\s*(?:\(|=>|;|\s*=\s))"
)

GUARD = re.compile(
    r"^\s*(?:if\s*\((?P<cond>.+?)\)\s*)?(?P<verb>return\b|throw\b)(?P<rest>.*)$"
)


def method_bodies(lines: list[str], clean: list[str]) -> list[dict]:
    """Walk the AppController class body, one member at a time."""
    start = next(
        (i for i, line in enumerate(clean) if CLASS_START.match(line)), None
    )
    if start is None:
        raise SystemExit("::error:: class AppController not found")

    members: list[dict] = []
    depth = 0
    entered = False
    index = start
    while index < len(clean):
        line = clean[index]
        if not entered:
            if "{" in line:
                entered = True
                depth = line.count("{") - line.count("}")
                index += 1
                continue
            index += 1
            continue

        # Class body ends when depth returns to zero.
        if depth <= 0:
            break

        match = MEMBER.match(line)
        if match and not line.lstrip().startswith("//"):
            name = match.group("name")
            body_start = index
            # Collect until the member's own braces balance, or a `;` for
            # expression-bodied members.
            body: list[str] = []
            local = 0
            saw_brace = False
            cursor = index
            while cursor < len(clean):
                current = clean[cursor]
                body.append(lines[cursor])
                local += current.count("{") - current.count("}")
                if "{" in current:
                    saw_brace = True
                if saw_brace and local <= 0:
                    break
                if not saw_brace and current.rstrip().endswith(";"):
                    break
                cursor += 1
                if cursor - index > 400:
                    break
            members.append(
                {
                    "name": name,
                    "line": body_start + 1,
                    "is_getter": bool(match.group("kind")),
                    "returns": match.group("type").strip(),
                    "override": "@override" in match.group("mods"),
                    "signature": lines[body_start].strip()[:220],
                    "guards": collect_guards(body[:40]),
                }
            )
            index = cursor + 1
            depth += sum(l.count("{") - l.count("}") for l in clean[body_start : cursor + 1])
            continue

        depth += line.count("{") - line.count("}")
        index += 1

    return members


def collect_guards(body: list[str]) -> list[str]:
    """Early `return` / `throw` statements — what makes an action enabled."""
    guards: list[str] = []
    for raw in body[1:]:
        stripped = raw.strip()
        if not stripped or stripped.startswith("//"):
            continue
        match = GUARD.match(stripped)
        if match:
            guards.append(stripped[:180])
        if len(guards) >= 6:
            break
    return guards


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument(
        "--source", default="lib/src/app/app_controller.dart", type=str
    )
    parser.add_argument("--out", type=pathlib.Path)
    args = parser.parse_args()
    root = args.root.resolve()
    raw = (root / args.source).read_text(encoding="utf-8")
    lines = raw.splitlines()
    clean = strip_noise(raw).splitlines()
    members = method_bodies(lines, clean)

    public = [m for m in members if not m["name"].startswith("_")]
    commands = [m for m in public if not m["is_getter"]]
    observables = [m for m in public if m["is_getter"]]

    payload = {
        "schema_version": 1,
        "generator": "tool/action_catalog/extract_commands.py",
        "source": args.source,
        "commands": commands,
        "observables": observables,
        "counts": {
            "members": len(members),
            "public": len(public),
            "commands": len(commands),
            "observables": len(observables),
            "guarded_commands": sum(1 for m in commands if m["guards"]),
        },
    }
    text = json.dumps(payload, indent=2, sort_keys=True) + "\n"
    if args.out:
        args.out.write_text(text, encoding="utf-8")
        print(
            f"wrote {args.out}: {payload['counts']['commands']} public commands "
            f"({payload['counts']['guarded_commands']} with early-return guards), "
            f"{payload['counts']['observables']} public getters",
            file=sys.stderr,
        )
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()
