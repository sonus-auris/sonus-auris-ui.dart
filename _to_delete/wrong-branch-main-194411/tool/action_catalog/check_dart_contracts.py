#!/usr/bin/env python3
"""Verify the action-matrix Dart against the real production signatures.

`check_dart_structure.py` asks whether the files parse. This asks whether they
would *link*: it reads the production classes out of `lib/` and checks the four
things that actually break when Dart is written without a compiler.

  D1  every `@override` on a fake names a member that exists on the interface it
      implements (walking `extends` and `implements`)
  D2  every member of that interface which `AppController` actually calls is
      implemented by the fake -- a missing one falls through to `noSuchMethod`
      and blows up at run time, in the middle of a matrix run
  D3  every named argument in a constructor call resolves to a parameter of that
      constructor, and every `required` parameter is supplied
  D4  every `controller.<member>` reference resolves to a public member of
      `AppController`, and every `viewModel.<member>` to one of `AppViewModel`
  D5  every member `AppController` calls on a service that `lib/` declares
      actually exists on it -- this one checks PRODUCTION, not the harness, and
      it is how a half-landed feature is caught before `flutter analyze` runs

This is still not a compiler. It cannot check types, generics, nullability or
inherited-member resolution through packages, and it says so in its own output.
`flutter analyze` remains the authority. But every problem it reports is real,
and each one it finds is one round-trip to the user's machine saved.

Exit 0 when clean; exit 1 with one `::error::` per problem.
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from dart_symbols import DartClass, index_library, parse_classes  # noqa: E402
from extract_affordances import strip_noise  # noqa: E402

# Members every Dart object has; a fake may legitimately override them.
UNIVERSAL = frozenset(
    {"noSuchMethod", "toString", "hashCode", "runtimeType", "==", "operator"}
)

# Classes the harness constructs whose constructors must be checked (D3).
# Anything not listed is skipped rather than guessed at.
CONSTRUCTED = (
    "AppController",
    "RecordingSegment",
    "ConsentRecord",
    "CloudSecrets",
    "RecorderSnapshot",
    "PlaybackSnapshot",
    "SettingsStore",
    "SegmentIndex",
    "RecordingScheduler",
    "ContextTriggerService",
    "RecordingHandoffResult",
)

FAKE_FILES = (
    "test/support/fake_capture_services.dart",
    "test/support/action_matrix_harness.dart",
)
CHECKED_FILES = FAKE_FILES + (
    "test/generated/action_matrix_replay_test.dart",
    "test/generated/action_sequence_fuzz_test.dart",
)

CONTROLLER_USE = re.compile(
    r"\b(?:h|harness|widget)?\.?controller\.(?P<member>[A-Za-z_][A-Za-z0-9_]*)"
)
VIEWMODEL_USE = re.compile(r"\b(?:model|viewModel|vm)\.(?P<member>[A-Za-z_][A-Za-z0-9_]*)")


def resolve_members(name: str, index: dict[str, DartClass], depth: int = 0) -> dict:
    """Members of `name` plus everything it extends or implements."""
    if depth > 6 or name not in index:
        return {}
    cls = index[name]
    members = dict(cls.members)
    for parent in ([cls.extends] if cls.extends else []) + cls.implements:
        base = parent.split("<")[0].strip()
        for key, value in resolve_members(base, index, depth + 1).items():
            members.setdefault(key, value)
    return members


def externally_rooted(name: str, index: dict[str, DartClass], depth: int = 0) -> bool:
    """True when `name` or any supertype is not declared under `lib/`.

    Such a class may inherit members from a pub package, which this reader
    cannot see -- so an unresolved member is a limitation, not a finding.
    """
    if depth > 6:
        return True
    cls = index.get(name)
    if cls is None:
        return True
    parents = ([cls.extends] if cls.extends else []) + cls.implements
    return any(
        externally_rooted(parent.split("<")[0].strip(), index, depth + 1)
        for parent in parents
    )


def controller_dependency_use(root: pathlib.Path) -> dict[str, set[str]]:
    """Which members AppController touches on each of the faked services."""
    source = strip_noise(
        (root / "lib" / "src" / "app" / "app_controller.dart").read_text(encoding="utf-8")
    )
    fields = {
        "_recorder": "SegmentRecorder",
        "_playback": "PlaybackService",
        "_feedback": "RecordingFeedback",
        "_localNotifications": "LocalNotificationsService",
        "_backgroundCaptureService": "BackgroundCaptureService",
        "_locationService": "LocationService",
    }
    used: dict[str, set[str]] = {}
    for field, klass in fields.items():
        pattern = re.compile(rf"\b{re.escape(field)}\.([A-Za-z_][A-Za-z0-9_]*)")
        used[klass] = set(pattern.findall(source))
    return used


def find_calls(clean: str, class_name: str) -> list[tuple[int, str]]:
    """(offset, argument text) for every `ClassName(...)` call in `clean`."""
    calls: list[tuple[int, str]] = []
    for match in re.finditer(rf"\b{re.escape(class_name)}\s*(?:<[^<>()]*>)?\s*\(", clean):
        # Skip a declaration (`class Foo(`) or a named constructor reference.
        preceding = clean[max(0, match.start() - 12) : match.start()]
        if re.search(r"\b(class|extends|implements)\s+$", preceding):
            continue
        open_paren = match.end() - 1
        depth = 0
        cursor = open_paren
        while cursor < len(clean):
            if clean[cursor] in "([{":
                depth += 1
            elif clean[cursor] in ")]}":
                depth -= 1
                if depth == 0:
                    break
            cursor += 1
        calls.append((match.start(), clean[open_paren + 1 : cursor]))
    return calls


def named_arguments(argument_text: str) -> set[str]:
    """Top-level `name:` labels in an argument list.

    Angle brackets are deliberately NOT counted as nesting. `=>` is far more
    common inside a Dart argument list than a generic is, and counting its `>`
    as a closer drives the depth negative -- which silently mis-splits the rest
    of the list. (This is not hypothetical: it is what made the first run of
    this checker report a phantom `observeAppLifecycle` on `AppController`.)
    Braces and brackets already bound the constructs that matter.
    """
    names: set[str] = set()
    depth = 0
    current: list[str] = []
    chunks: list[str] = []
    for char in argument_text:
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth = max(0, depth - 1)
        if char == "," and depth == 0:
            chunks.append("".join(current))
            current = []
        else:
            current.append(char)
    chunks.append("".join(current))
    for chunk in chunks:
        match = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*:(?!:)", chunk)
        if match:
            names.add(match.group(1))
    return names


def line_of(raw: str, offset: int) -> int:
    return raw.count("\n", 0, offset) + 1


def check(root: pathlib.Path) -> tuple[list[str], list[str]]:
    problems: list[str] = []
    notes: list[str] = []

    production = index_library(root, "lib")
    used_by_controller = controller_dependency_use(root)

    for relative in CHECKED_FILES:
        path = root / relative
        if not path.exists():
            problems.append(f"{relative} is missing")
            continue
        raw = path.read_text(encoding="utf-8")
        clean = strip_noise(raw)
        local = parse_classes(path)

        # ---- D1 / D2 -----------------------------------------------------
        for fake in local.values():
            for interface in fake.implements:
                if interface not in production:
                    continue
                available = resolve_members(interface, production)
                overrides = {
                    name
                    for name, member in fake.members.items()
                    if name not in UNIVERSAL
                }
                # D1: the fake declares something the interface does not have.
                declared_overrides = set(
                    re.findall(
                        r"@override\s+(?:[\w<>,\s\?\.]+\s+)?(?:get\s+|set\s+)?"
                        r"([A-Za-z_][A-Za-z0-9_]*)",
                        clean,
                    )
                )
                for name in sorted(declared_overrides & overrides):
                    if name in UNIVERSAL:
                        continue
                    if name not in available:
                        problems.append(
                            f"D1 {relative}: `{fake.name}` marks `{name}` "
                            f"@override but `{interface}` has no such member. "
                            f"Either the production API changed or the fake "
                            f"invented it."
                        )
                # D2: production calls something the fake does not implement.
                required = used_by_controller.get(interface, set())
                missing = sorted(
                    name
                    for name in required
                    if name not in fake.members and name in available
                )
                for name in missing:
                    problems.append(
                        f"D2 {relative}: `{fake.name}` does not implement "
                        f"`{interface}.{name}`, which AppController calls. It "
                        f"would fall through to noSuchMethod and throw mid-run."
                    )
                # D5. A member AppController calls that the class does not
                # declare is a PRODUCTION break, not a gap in this checker --
                # provided the class is declared in `lib/` and every one of its
                # supertypes is too. If any supertype comes from a pub package
                # the member may be inherited from there, and this degrades to a
                # note rather than guessing.
                unknown = sorted(name for name in required if name not in available)
                if unknown:
                    if externally_rooted(interface, production):
                        notes.append(
                            f"{interface}: AppController uses {unknown}, which "
                            f"could not be resolved -- the class inherits from a "
                            f"package type, so they may come from there. Not "
                            f"checked."
                        )
                    else:
                        declared_at = production[interface]
                        problems.append(
                            f"D5 PRODUCTION: `AppController` calls "
                            f"{', '.join(f'{interface}.{n}' for n in unknown)}, "
                            f"which {interface} does not declare "
                            f"({declared_at.file.split('/lib/')[-1]}:"
                            f"{declared_at.line}). This is a compile error in "
                            f"lib/, not in the test harness."
                        )

        # ---- D3 ----------------------------------------------------------
        for class_name in CONSTRUCTED:
            if class_name not in production:
                continue
            target = production[class_name]
            ctor = target.constructors.get("")
            if ctor is None:
                continue
            for offset, argument_text in find_calls(clean, class_name):
                supplied = named_arguments(argument_text)
                unknown = sorted(supplied - set(ctor.named))
                for name in unknown:
                    problems.append(
                        f"D3 {relative}:{line_of(raw, offset)} "
                        f"`{class_name}(...)` has no named parameter `{name}`. "
                        f"It accepts: {', '.join(sorted(ctor.named)) or '(none)'}"
                    )
                missing = sorted(
                    name
                    for name, required in ctor.named.items()
                    if required and name not in supplied
                )
                for name in missing:
                    problems.append(
                        f"D3 {relative}:{line_of(raw, offset)} "
                        f"`{class_name}(...)` is missing required parameter "
                        f"`{name}`"
                    )

        # ---- D4 ----------------------------------------------------------
        controller_members = resolve_members("AppController", production)
        viewmodel_members = resolve_members("AppViewModel", production)
        if controller_members:
            for match in CONTROLLER_USE.finditer(clean):
                member = match.group("member")
                if member in UNIVERSAL or member.startswith("_"):
                    continue
                if member not in controller_members:
                    problems.append(
                        f"D4 {relative}:{line_of(raw, match.start())} "
                        f"`AppController` has no public member `{member}`"
                    )
        if viewmodel_members:
            for match in VIEWMODEL_USE.finditer(clean):
                member = match.group("member")
                if member in UNIVERSAL or member.startswith("_"):
                    continue
                if member not in viewmodel_members:
                    problems.append(
                        f"D4 {relative}:{line_of(raw, match.start())} "
                        f"`AppViewModel` has no member `{member}`"
                    )

    return problems, notes


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument(
        "--strict-notes",
        action="store_true",
        help="treat unresolvable-symbol notes as failures",
    )
    args = parser.parse_args()
    root = args.root.resolve()
    problems, notes = check(root)

    for note in notes:
        print(f"note: {note}", file=sys.stderr)
    for problem in problems:
        print(f"::error::{problem}", file=sys.stderr)

    if problems or (args.strict_notes and notes):
        print(
            f"\ndart contract check FAILED: {len(problems)} problem(s)",
            file=sys.stderr,
        )
        raise SystemExit(1)
    print(
        "dart contract check: every @override resolves, every service member "
        "AppController calls is implemented, every constructor argument exists, "
        "and every controller/view-model member referenced is real.\n"
        "Still not a compile: types, generics and nullability are unchecked. "
        "`flutter analyze` is the authority."
    )


if __name__ == "__main__":
    main()
