#!/usr/bin/env python3
"""Re-point the catalog's anchored overrides after the source moves.

An override in `catalog_semantics.py` is keyed by `file:line` and carries an
`anchor` string that must still be present there. That is what makes the catalog
drift-proof -- but it also means that inserting 200 lines into `main.dart`
invalidates every override below the insertion, and hand-editing 39 line numbers
is both tedious and a good way to introduce a subtly wrong one.

This finds the new home of each override: among the affordance sites the
extractor reports, it picks the one whose anchor matches and which is closest to
the old line, preferring an exact anchor match on the line itself. Overrides
whose anchor cannot be found at all are reported and left alone, because that is
a real question for a human -- the affordance may have been deleted.

    python3 tool/action_catalog/reanchor_overrides.py            # report only
    python3 tool/action_catalog/reanchor_overrides.py --write    # rewrite

`--write` edits `catalog_semantics.py` in place. Re-run `build_catalog.py
--strict` and `verify_catalog.py` afterwards; this tool deliberately does not,
so the re-anchoring and the rebuild stay separate reviewable steps.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from catalog_semantics import OVERRIDES  # noqa: E402


def affordance_sites(root: pathlib.Path) -> dict[str, list[int]]:
    result = subprocess.run(
        [sys.executable, str(HERE / "extract_affordances.py"), "--root", str(root)],
        capture_output=True,
        text=True,
        check=True,
        env={"PYTHONPATH": str(HERE), "PATH": "/usr/bin:/bin"},
    )
    payload = json.loads(result.stdout)
    sites: dict[str, list[int]] = {}
    for row in payload["affordance_sites"]:
        if row["site"] != "call":
            continue
        sites.setdefault(row["file"], []).append(row["line"])
    return sites


def candidates(lines: list[str], anchor: str) -> tuple[list[int], list[int]]:
    """(lines carrying the anchor itself, lines whose ±2 window carries it)."""
    exact: list[int] = []
    nearby: list[int] = []
    for index, line in enumerate(lines):
        if anchor in line:
            exact.append(index + 1)
        elif anchor in "\n".join(lines[max(0, index - 2) : index + 3]):
            nearby.append(index + 1)
    return exact, nearby


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    root = args.root.resolve()

    sites = affordance_sites(root)
    moves: dict[str, tuple[str, int]] = {}
    unchanged = 0
    unresolved: list[str] = []

    # Group by file, because the assignment has to be one-to-one WITHIN a file:
    # a generic anchor like `onPressed` matches many sites, and handing two
    # overrides the same new line would silently collapse them into one.
    by_file: dict[str, list[tuple[int, str]]] = {}
    for key in OVERRIDES:
        rel, _, line_text = key.rpartition(":")
        by_file.setdefault(rel, []).append((int(line_text), key))

    for rel, entries in sorted(by_file.items()):
        path = root / rel
        if not path.exists():
            unresolved.extend(f"{key}: file no longer exists" for _, key in entries)
            continue
        lines = path.read_text(encoding="utf-8").splitlines()
        known = set(sites.get(rel, []))
        entries.sort()

        # Text edits insert and delete lines but do not REORDER the affordances,
        # so the k-th override in a file still belongs to the k-th of its
        # candidates. Assigning in order, never reusing a target, is both
        # one-to-one and stable.
        taken: set[int] = set()
        # Settle the ones that did not move first, so they hold their line.
        pending: list[tuple[int, str]] = []
        for old_line, key in entries:
            anchor = OVERRIDES[key]["anchor"]
            if old_line <= len(lines) and old_line in known:
                window = "\n".join(lines[max(0, old_line - 3) : old_line + 2])
                if anchor in window:
                    unchanged += 1
                    taken.add(old_line)
                    continue
            pending.append((old_line, key))

        for old_line, key in pending:
            anchor = OVERRIDES[key]["anchor"]
            exact, nearby = candidates(lines, anchor)
            # Rank by DISTANCE first, exactness second. A text edit moves an
            # affordance by a bounded amount; a match three thousand lines away
            # is a different affordance that happens to share the anchor word.
            # (Ranking exactness first picked the `_CloudSection(...)` forwarding
            # site over the `DropdownButtonFormField` the override is about.)
            ranked = [(line, 0) for line in exact] + [(line, 1) for line in nearby]
            options = [
                line
                for line, _ in sorted(
                    ranked, key=lambda item: (abs(item[0] - old_line), item[1])
                )
                if line in known and line not in taken
            ]
            if not options:
                unresolved.append(
                    f"{rel}:{old_line}: anchor `{anchor}` matches no free "
                    "affordance site any more. The affordance may have been "
                    "removed -- decide by hand."
                )
                continue
            best = options[0]
            taken.add(best)
            moves[key] = (rel, best)

    for key, (rel, line) in sorted(moves.items()):
        old = key.rpartition(":")[2]
        print(f"move  {rel}:{old} -> {line}   ({OVERRIDES[key]['anchor']!r})")
    for problem in unresolved:
        print(f"::error::{problem}", file=sys.stderr)
    print(
        f"\n{unchanged} unchanged, {len(moves)} to move, "
        f"{len(unresolved)} unresolved"
    )

    if not args.write:
        if moves:
            print("re-run with --write to apply")
        raise SystemExit(1 if unresolved else 0)

    # A dict literal with a repeated key is legal Python: the last wins and the
    # earlier entry vanishes without a word. That is the one failure this tool
    # must never cause, so the new key set is checked for collisions BEFORE
    # anything is written.
    final_keys: dict[str, str] = {}
    for key in OVERRIDES:
        rel, _, line_text = key.rpartition(":")
        new_rel, new_line = moves.get(key, (rel, int(line_text)))
        new_key = f"{new_rel}:{new_line}"
        if new_key in final_keys:
            unresolved.append(
                f"re-anchoring would map both `{final_keys[new_key]}` and "
                f"`{key}` onto `{new_key}`. A duplicate key silently drops one "
                "override. Give one of them a more specific `anchor` -- one that "
                "appears on its own line -- and re-run."
            )
        final_keys[new_key] = key
    if unresolved:
        for problem in unresolved:
            print(f"::error::{problem}", file=sys.stderr)
        raise SystemExit(1)

    source_path = HERE / "catalog_semantics.py"
    source = source_path.read_text(encoding="utf-8")
    for key, (rel, line) in moves.items():
        old_key = f'"{key}"'
        new_key = f'"{rel}:{line}"'
        if source.count(old_key) != 1:
            unresolved.append(
                f"{key}: appears {source.count(old_key)} times in "
                "catalog_semantics.py; refusing to rewrite ambiguously"
            )
            continue
        source = source.replace(old_key, new_key)
    source_path.write_text(source, encoding="utf-8")
    print(f"rewrote {len(moves)} override key(s) in tool/action_catalog/catalog_semantics.py")
    if unresolved:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
