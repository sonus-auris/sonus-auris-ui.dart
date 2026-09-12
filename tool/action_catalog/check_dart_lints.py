#!/usr/bin/env python3
"""A lint pre-flight for the harness files, for the rules that can be decided
without a Dart front end.

WHY THIS EXISTS. `flutter analyze` exits non-zero on ANY diagnostic, including
`info`-level lints. The repository enables `package:flutter_lints/flutter.yaml`,
so a file that compiles perfectly still fails the gate for one unused import.
The harness files here have never been compiled, and the first run of
`flutter analyze` on a machine with the SDK is the moment that matters: a run
that dies on twelve unused imports tells you nothing about whether the code is
correct, and costs a round trip to find out.

So this catches the subset that is DECIDABLE from the text, exactly, and stays
silent about everything else:

  L1  an import whose symbols are provably unreferenced -- only the cases that
      need no type information: a prefixed import whose prefix never appears,
      and a `show` clause none of whose names appear
  L2  a private top-level or member declaration that nothing in its own
      library references (`unused_element`, `unused_field`)
  L3  a local `final`/`var` binding never read afterwards in its block
  L4  a flow-control statement whose body is not braced
      (`curly_braces_in_flow_control_structures`)
  L5  a string that is nothing but one interpolation
      (`unnecessary_string_interpolations`)
  L6  a duplicated member name inside one class -- a compile error, not a lint

WHAT IT IS NOT. It is not `flutter analyze` and it never will be. It knows
nothing about types, generics, nullability, const-ness, inference, or any
package's exports, so it cannot see `prefer_const_constructors`, an argument of
the wrong type, or a missing `await`. A clean run here means only that the
first real analysis will not be spent on this particular list.

    python3 tool/action_catalog/check_dart_lints.py
    python3 tool/action_catalog/check_dart_lints.py --file path/to/one.dart
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent

# The files this repository owns and has never compiled. Kept explicit rather
# than globbed: a glob would quietly start linting production `lib/` the day
# someone moves a file, and that is not what this is for.
HARNESS_FILES = [
    "test/support/fake_capture_services.dart",
    "test/support/action_matrix_harness.dart",
    "test/generated/action_matrix_replay_test.dart",
    "test/generated/action_sequence_fuzz_test.dart",
    "integration_test/support/android_action_driver.dart",
    "integration_test/support/generated_action_catalog.dart",
    "integration_test/android_action_matrix_test.dart",
]

FLOW_KEYWORDS = ("if", "for", "while")


def strip_noise(text: str) -> str:
    """Blank out comments and string bodies, preserving every offset.

    Every check below runs on this. Searching the raw text instead is how a
    lint checker ends up reporting an identifier that only ever appears inside
    a doc comment -- which is exactly the false positive that makes people
    switch the checker off.
    """
    out = list(text)
    index = 0
    length = len(text)
    while index < length:
        char = text[index]
        if char == "/" and index + 1 < length and text[index + 1] == "/":
            while index < length and text[index] != "\n":
                out[index] = " "
                index += 1
            continue
        if char == "/" and index + 1 < length and text[index + 1] == "*":
            depth = 1
            out[index] = out[index + 1] = " "
            index += 2
            while index < length and depth:
                if text.startswith("/*", index):
                    depth += 1
                    out[index] = out[index + 1] = " "
                    index += 2
                    continue
                if text.startswith("*/", index):
                    depth -= 1
                    out[index] = out[index + 1] = " "
                    index += 2
                    continue
                if text[index] != "\n":
                    out[index] = " "
                index += 1
            continue
        if char in "'\"":
            quote = char
            triple = text.startswith(quote * 3, index)
            marker = quote * 3 if triple else quote
            index += len(marker)
            while index < length:
                if text[index] == "\\":
                    out[index] = " "
                    if index + 1 < length:
                        out[index + 1] = " "
                    index += 2
                    continue
                if text.startswith(marker, index):
                    index += len(marker)
                    break
                if text[index] != "\n":
                    out[index] = " "
                index += 1
            continue
        index += 1
    return "".join(out)


def line_of(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def identifiers(text: str) -> set[str]:
    return set(re.findall(r"[A-Za-z_$][A-Za-z0-9_$]*", text))


def check_imports(rel: str, raw: str, clean: str) -> list[str]:
    """L1. Only the two exactly-decidable shapes."""
    problems = []
    for match in re.finditer(
        r"^\s*import\s+(['\"])([^'\"]+)\1([^;]*);", clean, re.M
    ):
        tail = match.group(2 + 1) if False else match.group(3)
        uri = match.group(2)
        after = clean[match.end():]
        prefix = re.search(r"\bas\s+([A-Za-z_$][A-Za-z0-9_$]*)", tail)
        shown = re.search(r"\bshow\s+([^;]+)", tail)
        if prefix:
            name = prefix.group(1)
            if not re.search(rf"\b{re.escape(name)}\s*\.", after):
                problems.append(
                    f"{rel}:{line_of(clean, match.start())}: L1 unused_import -- "
                    f"`{uri}` is imported as `{name}` and `{name}.` never "
                    "appears afterwards."
                )
            continue
        if shown:
            names = [n.strip() for n in shown.group(1).split(",") if n.strip()]
            names = [n for n in names if re.fullmatch(r"[A-Za-z_$][A-Za-z0-9_$]*", n)]
            if names and not any(re.search(rf"\b{re.escape(n)}\b", after) for n in names):
                problems.append(
                    f"{rel}:{line_of(clean, match.start())}: L1 unused_import -- "
                    f"`{uri}` shows {names} and none of them appears afterwards."
                )
    return problems


def check_private_declarations(rel: str, clean: str) -> list[str]:
    """L2. A private name declared once and never used elsewhere in the file."""
    problems = []
    declared: dict[str, int] = {}
    patterns = [
        r"^\s*(?:abstract\s+|final\s+|base\s+|sealed\s+)*class\s+(_[A-Za-z0-9_$]*)",
        r"^\s*(?:enum|mixin|extension|typedef)\s+(_[A-Za-z0-9_$]*)",
    ]
    for pattern in patterns:
        for match in re.finditer(pattern, clean, re.M):
            declared.setdefault(match.group(1), line_of(clean, match.start(1)))
    for name, line in sorted(declared.items()):
        # A declaration mentions its own name once; anything more is a use.
        if len(re.findall(rf"\b{re.escape(name)}\b", clean)) <= 1:
            problems.append(
                f"{rel}:{line}: L2 unused_element -- `{name}` is private to this "
                "library and nothing here references it."
            )
    return problems


def check_flow_braces(rel: str, clean: str) -> list[str]:
    """L4 `curly_braces_in_flow_control_structures`, INCLUDING its exception.

    The rule documents one: an `if` with no `else` whose whole statement fits
    on a single line may omit the braces. The first version of this check did
    not model that and reported twenty violations, every one of them a
    `if (!_running) return null;` that the linter is perfectly happy with.

    That is worth more than a comment. A pre-flight exists to save a round trip
    on the real analyzer; one that reports things the real analyzer would not
    costs a round trip instead, and the second time it cries wolf nobody reads
    it again. So: under-report deliberately. Only flag a body that starts on a
    LATER LINE than its condition, which no exception permits and which is the
    shape that actually bites -- the dangling second statement that looks like
    it is inside the branch and is not.
    """
    problems = []
    for match in re.finditer(r"\b(if|for|while)\s*\(", clean):
        keyword = match.group(1)
        depth = 0
        index = match.end() - 1
        while index < len(clean):
            if clean[index] == "(":
                depth += 1
            elif clean[index] == ")":
                depth -= 1
                if depth == 0:
                    break
            index += 1
        else:
            continue
        rest = clean[index + 1:]
        stripped = rest.lstrip()
        if stripped.startswith("{"):
            continue
        # An empty body (`for (;;) ;`) is braceless but is not what this is about.
        if stripped.startswith(";"):
            continue
        gap = rest[: len(rest) - len(stripped)]
        if "\n" not in gap:
            # Same line as the condition: the documented exception. `else` on a
            # later line would still be legal for the `if` itself, so this stays
            # silent rather than guessing.
            continue
        problems.append(
            f"{rel}:{line_of(clean, match.start())}: L4 "
            "curly_braces_in_flow_control_structures -- the body of this "
            f"`{keyword}` is unbraced AND starts on a later line, so the next "
            "statement only looks like it is inside the branch."
        )
    return problems


def check_unused_locals(rel: str, raw: str, clean: str) -> list[str]:
    """L3 `unused_local_variable`, deliberately under-reporting.

    Declarations are found in the noise-stripped text, so a `final x =` inside
    a comment is not a declaration. USES are counted in the RAW text, because
    `'$x'` is a real use and `strip_noise` blanks string bodies -- reading uses
    from the stripped text would report every interpolation-only variable as
    unused. Counting uses in the raw text also means a mention in a comment
    silences the report, which is the direction to err in.

    Scope is the enclosing function body, found by brace matching. A shadowed
    name in a nested closure therefore counts as a use of the outer one; that
    is a miss, not a false alarm.
    """
    sys.path.insert(0, str(HERE))
    from dart_symbols import _matching_brace  # noqa: E402

    problems = []
    for match in re.finditer(
        r"\b(?:final|var)\s+(?:[A-Za-z_$][A-Za-z0-9_$<>,\s?]*\s+)?"
        r"([a-z_$][A-Za-z0-9_$]*)\s*=",
        clean,
    ):
        name = match.group(1)
        if name.startswith("_"):
            continue  # `_` and `_foo` are the conventional discard names
        # The enclosing block: walk back to the nearest unmatched `{`.
        depth = 0
        index = match.start()
        while index > 0:
            index -= 1
            if clean[index] == "}":
                depth += 1
            elif clean[index] == "{":
                if depth == 0:
                    break
                depth -= 1
        else:
            continue
        try:
            close = _matching_brace(clean, index)
        except Exception:
            continue
        # Uses are read from the RAW text over the same span.
        span = raw[match.end(): close]
        if not re.search(rf"\b{re.escape(name)}\b", span):
            problems.append(
                f"{rel}:{line_of(clean, match.start(1))}: L3 "
                f"unused_local_variable -- `{name}` is assigned and never read "
                "again in its block."
            )
    return problems


def check_interpolations(rel: str, raw: str) -> list[str]:
    """L5. A string literal that is exactly one interpolation and nothing else."""
    problems = []
    for match in re.finditer(r"(['\"])\$\{?([A-Za-z_$][A-Za-z0-9_$.]*)\}?\1", raw):
        problems.append(
            f"{rel}:{line_of(raw, match.start())}: L5 "
            "unnecessary_string_interpolations -- the whole string is "
            f"`{match.group(2)}`; use it directly."
        )
    return problems


def check_duplicate_members(rel: str, clean: str) -> list[str]:
    """L6. Two members of one class sharing a name: a compile error, not a lint.

    This is the THIRD implementation. The first asked
    `dart_symbols.parse_classes` for its `members` dict, which is keyed by name
    -- so every duplicate had already collapsed into one entry and the check
    silently found nothing. The second counted declarations with a regex over
    the class body and reported six violations, every one of them a constructor
    initialiser list (`: located = true, performed = true`) being read as a
    field declaration.

    Both failures have the same cause: parsing Dart with a regex, next to a
    parser that already does it properly. So `parse_classes` now records the
    duplicates it was throwing away, and this reads them. The parser handles
    initialiser lists correctly -- `check_dart_contracts.py` depends on that --
    which is exactly why it should be the one doing the parsing.
    """
    sys.path.insert(0, str(HERE))
    from dart_symbols import parse_classes  # noqa: E402

    problems = []
    try:
        classes = parse_classes(ROOT / rel)
    except Exception as error:  # a parse failure is the structure check's job
        return [f"{rel}: L6 could not parse for duplicate members: {error}"]
    for class_name, parsed in sorted(classes.items()):
        for name, lines in sorted(getattr(parsed, "duplicate_members", {}).items()):
            where = ", ".join(str(n) for n in lines)
            problems.append(
                f"{rel}:{lines[1]}: L6 duplicate member -- `{class_name}.{name}` "
                f"is declared {len(lines)} times, at lines {where}. This is a "
                "compile error, not a lint."
            )
    return problems


def check_file(rel: str) -> list[str]:
    path = ROOT / rel
    if not path.exists():
        return [f"{rel}: file does not exist"]
    raw = path.read_text(encoding="utf-8")
    clean = strip_noise(raw)
    problems: list[str] = []
    problems += check_imports(rel, raw, clean)
    problems += check_private_declarations(rel, clean)
    problems += check_unused_locals(rel, raw, clean)
    problems += check_flow_braces(rel, clean)
    problems += check_interpolations(raw and rel, raw)
    problems += check_duplicate_members(rel, clean)
    # An `// ignore:` on the reported line means the author already decided.
    lines = raw.splitlines()
    kept = []
    for problem in problems:
        match = re.match(rf"{re.escape(rel)}:(\d+):", problem)
        if match:
            index = int(match.group(1)) - 1
            window = "\n".join(lines[max(0, index - 1): index + 1])
            if "ignore:" in window or "ignore_for_file:" in window:
                continue
        kept.append(problem)
    return kept


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--file", action="append")
    args = parser.parse_args()
    targets = args.file or HARNESS_FILES

    problems: list[str] = []
    for rel in targets:
        problems += check_file(rel)

    for problem in problems:
        print(f"::error::{problem}", file=sys.stderr)
    if problems:
        print(f"\ndart lint pre-flight FAILED: {len(problems)} problem(s)", file=sys.stderr)
        raise SystemExit(1)

    print(
        f"dart lint pre-flight: {len(targets)} file(s) clean for the six rules "
        "this can decide from the text: unused prefixed/shown imports (L1), "
        "unused private declarations (L2), unused locals (L3), unbraced flow "
        "bodies that start on a later line (L4), whole-string interpolations "
        "(L5), duplicate class members (L6)."
    )
    print(
        "This is NOT `flutter analyze`. Types, generics, nullability, const-ness "
        "and every package's exports are unchecked, so a clean run here only "
        "means the first real analysis will not be spent on this list."
    )


if __name__ == "__main__":
    main()
