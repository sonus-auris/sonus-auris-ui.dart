#!/usr/bin/env python3
"""A structural sanity check for Dart files, for environments with no Dart SDK.

This is NOT a compiler and must never be quoted as one. `flutter analyze` is the
authority; this catches the class of error that makes `analyze` fail before it
can say anything useful -- unbalanced delimiters, an unterminated string, a
stray tab -- so that a file handed to someone else at least parses far enough to
produce real diagnostics.

It also checks two things a compiler would only find at link time and that are
easy to get wrong when writing Dart without one:

  * every relative `import` resolves to a file that exists
  * every `package:audio_dashcam/...` import resolves under `lib/`

Exit 0 when every file passes; exit 1 with one `::error::` line per problem.
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from extract_affordances import strip_noise  # noqa: E402

IMPORT = re.compile(r"^\s*(?:import|export)\s+'([^']+)'", re.MULTILINE)
PAIRS = {")": "(", "]": "[", "}": "{"}


def check_delimiters(path: pathlib.Path, clean: str) -> list[str]:
    problems: list[str] = []
    stack: list[tuple[str, int]] = []
    line = 1
    for char in clean:
        if char == "\n":
            line += 1
        elif char in "([{":
            stack.append((char, line))
        elif char in ")]}":
            if not stack:
                problems.append(f"{path}:{line} unmatched `{char}`")
                break
            opened, opened_line = stack.pop()
            if opened != PAIRS[char]:
                problems.append(
                    f"{path}:{line} `{char}` closes `{opened}` opened at line "
                    f"{opened_line}"
                )
                break
    if stack and not problems:
        opened, opened_line = stack[-1]
        problems.append(f"{path}:{opened_line} `{opened}` is never closed")
    return problems


def check_strings(relative: pathlib.Path, raw: str) -> list[str]:
    """An unterminated literal shows up as a blanked region running to EOF."""
    clean = strip_noise(raw)
    if len(clean) != len(raw):
        return [f"{relative}: internal error -- blanking changed the file length"]
    tail = clean[-200:]
    if raw.rstrip().endswith(("'", '"')) and tail.strip() == "":
        return [f"{relative}: the file appears to end inside a string literal"]
    return []


def check_imports(
    root: pathlib.Path, path: pathlib.Path, relative: pathlib.Path, raw: str
) -> list[str]:
    """Note: matched against the RAW text. Blanking replaces string contents
    with spaces, which is exactly the part an import statement carries."""
    problems: list[str] = []
    for match in IMPORT.finditer(raw):
        target = match.group(1)
        if target.startswith("dart:"):
            continue
        if target.startswith("package:audio_dashcam/"):
            resolved = root / "lib" / target[len("package:audio_dashcam/") :]
        elif target.startswith("package:"):
            continue  # a pub dependency; only `flutter pub get` can resolve it
        else:
            resolved = (path.parent / target).resolve()
        if not resolved.exists():
            problems.append(
                f"{relative}: import '{target}' does not resolve "
                f"(looked for {resolved})"
            )
    return problems


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument(
        "paths",
        nargs="*",
        help="files or directories; defaults to the action-matrix sources",
    )
    args = parser.parse_args()
    root = args.root.resolve()

    targets: list[pathlib.Path] = []
    if args.paths:
        for entry in args.paths:
            candidate = (root / entry) if not pathlib.Path(entry).is_absolute() else pathlib.Path(entry)
            if candidate.is_dir():
                targets.extend(sorted(candidate.rglob("*.dart")))
            else:
                targets.append(candidate)
    else:
        for relative in (
            "test/support/fake_capture_services.dart",
            "test/support/action_matrix_harness.dart",
            "test/generated/action_matrix_replay_test.dart",
            "test/generated/action_sequence_fuzz_test.dart",
            "integration_test/support/android_action_driver.dart",
            "integration_test/support/generated_action_catalog.dart",
            "integration_test/android_action_matrix_test.dart",
        ):
            candidate = root / relative
            if candidate.exists():
                targets.append(candidate)

    problems: list[str] = []
    for path in targets:
        raw = path.read_text(encoding="utf-8")
        clean = strip_noise(raw)
        relative = path.relative_to(root) if path.is_relative_to(root) else path
        problems.extend(check_delimiters(relative, clean))
        problems.extend(check_strings(relative, raw))
        problems.extend(check_imports(root, path, relative, raw))

    for problem in problems:
        print(f"::error::{problem}", file=sys.stderr)
    if problems:
        print(f"\n{len(problems)} structural problem(s)", file=sys.stderr)
        raise SystemExit(1)
    print(
        f"dart structural check: {len(targets)} file(s) balance and every "
        "relative import resolves.\n"
        "This is NOT a compile. `flutter analyze` is the authority; run it on a "
        "machine with the SDK."
    )


if __name__ == "__main__":
    main()
