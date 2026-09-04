#!/usr/bin/env python3
"""A small, deliberately shallow Dart symbol reader.

Not a parser. It answers four questions about a class, which is all the contract
checker needs and all that can be answered reliably without a real front end:

  * what members does it declare, and with what shape (getter / method / field)
  * what named parameters does each of its constructors accept
  * what positional parameters does each of its constructors accept
  * which of those are `required`

Everything is read from a copy of the source with comments and string literals
blanked (`strip_noise`), so braces and parentheses can be counted safely.

Known limits, stated so results are not over-read:
  * inherited members are NOT resolved -- `members_of` reports declarations on
    the class itself. The contract checker compensates by looking up the
    supertype separately where it matters.
  * generic bounds, extension methods and mixins are ignored.
  * a member's return type is captured as raw text, not normalised, so type
    comparison is textual and is only ever used to *warn*, never to fail.
"""

from __future__ import annotations

import pathlib
import re
import sys
from dataclasses import dataclass, field

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from extract_affordances import strip_noise  # noqa: E402

CLASS_HEAD = re.compile(
    r"^(?:final\s+|abstract\s+|sealed\s+|base\s+|interface\s+|mixin\s+)*"
    r"(?:class|enum)\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)"
    r"(?P<generics><[^{]*?>)?"
    r"(?P<clauses>(?:\s+(?:extends|implements|with)\s+[^{]*?)?)"
    r"\s*\{",
    re.MULTILINE,
)

# `  Future<void> start(AppConfig config) async {`
# `  bool get isRecording => _running;`
# `  set enabled(bool value) { ... }`
# `  final String id;`
MEMBER = re.compile(
    r"^  (?=\S)(?P<mods>(?:@override\s+)?(?:static\s+)?(?:external\s+)?(?:covariant\s+)?"
    r"(?:late\s+)?(?:final\s+)?(?:const\s+)?)"
    r"(?:(?P<accessor>get|set)\s+)?"
    r"(?P<rest>.+?)$",
    re.MULTILINE,
)

TRAILING_OK = re.compile(r"^(?:async\*?|sync\*?)?\s*$")


def parse_declaration(rest: str) -> tuple[str, str] | None:
    """Return (name, kind) for a member declaration, or None.

    A single regex cannot do this. Dart types can themselves contain
    parentheses -- a record type `({Uint8List bytes, int rate})?`, a function
    type `void Function()?` -- so "the identifier before the first `(`" picks
    `Function` out of `void Function()? onConsentTap;`, and "the identifier
    before the last `(`" picks the wrong thing elsewhere.

    The rule that works: take the declaration up to the body, and look for a
    top-level parameter list -- the final `(...)` group with nothing after it
    but an optional `async`/`sync` marker. If there is one, the identifier
    immediately before it is a method name. If there is not, the last
    identifier in the declaration is a field name.
    """
    depth = 0
    prefix_end = len(rest)
    index = 0
    while index < len(rest):
        char = rest[index]
        if char in "([<":
            depth += 1
        elif char in ")]>":
            depth = max(0, depth - 1)
        elif depth == 0:
            if char == "{" or char == ";":
                prefix_end = index
                break
            if rest.startswith("=>", index):
                prefix_end = index
                break
            if char == "=" and not rest.startswith("==", index):
                prefix_end = index
                break
        index += 1
    prefix = rest[:prefix_end].rstrip()
    if not prefix:
        return None

    # Find every top-level `(` group.
    groups: list[tuple[int, int]] = []
    depth = 0
    open_at = -1
    for position, char in enumerate(prefix):
        if char == "(":
            if depth == 0:
                open_at = position
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0 and open_at >= 0:
                groups.append((open_at, position))
                open_at = -1

    if groups:
        last_open, last_close = groups[-1]
        trailing = prefix[last_close + 1 :].strip()
        if TRAILING_OK.match(trailing):
            head = prefix[:last_open].rstrip()
            match = re.search(r"([A-Za-z_][A-Za-z0-9_]*)$", head)
            if match:
                return match.group(1), "method"

    match = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*$", prefix)
    if match:
        return match.group(1), "field"
    return None


GETTER = re.compile(
    r"^(?P<type>[A-Za-z_$][\w<>,\s\?\.]*?)\s+get\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)"
)
SETTER = re.compile(r"^(?:void\s+)?set\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*\(")


@dataclass
class Member:
    name: str
    kind: str  # method | getter | setter | field | constructor
    returns: str = ""
    line: int = 0


@dataclass
class Constructor:
    name: str  # '' for the unnamed constructor, else the `.foo` part
    named: dict[str, bool] = field(default_factory=dict)  # name -> required
    positional: list[str] = field(default_factory=list)
    line: int = 0
    is_factory: bool = False


@dataclass
class DartClass:
    name: str
    file: str
    line: int
    extends: str | None
    implements: list[str]
    members: dict[str, Member]
    constructors: dict[str, Constructor]
    # Names declared more than once in this class body, name -> every line.
    # `members` is a dict, so without this a duplicate collapses into one entry
    # and a real compile error becomes invisible to every caller.
    duplicate_members: dict[str, list[int]] = field(default_factory=dict)


def _matching_brace(text: str, open_index: int) -> int:
    depth = 0
    index = open_index
    while index < len(text):
        char = text[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return index
        index += 1
    return len(text)


def _split_top_level(text: str, separator: str = ",") -> list[str]:
    """Split on `separator` at nesting depth zero.

    A `<` is treated as nesting only when it directly follows an identifier or a
    `>`, which is what a generic looks like; a bare `<` is a comparison and a
    `>` that follows `=` is a lambda arrow. Counting those as brackets drives
    the depth negative and mis-splits the list.
    """
    parts: list[str] = []
    depth = 0
    current: list[str] = []
    previous = ""
    for char in text:
        if char in "([{":
            depth += 1
        elif char == "<" and (previous.isalnum() or previous in "_>"):
            depth += 1
        elif char in ")]}":
            depth = max(0, depth - 1)
        elif char == ">" and previous != "=" and depth > 0:
            depth -= 1
        if char == separator and depth == 0:
            parts.append("".join(current))
            current = []
        else:
            current.append(char)
        previous = char
    if "".join(current).strip():
        parts.append("".join(current))
    return [part.strip() for part in parts if part.strip()]


def parse_parameters(raw: str) -> tuple[dict[str, bool], list[str]]:
    """Return ({named -> required}, [positional])."""
    named: dict[str, bool] = {}
    positional: list[str] = []
    depth = 0
    brace_start = None
    for index, char in enumerate(raw):
        if char in "([<":
            depth += 1
        elif char in ")]>":
            depth -= 1
        elif char == "{" and depth == 0:
            brace_start = index
            break
    body = raw if brace_start is None else raw[:brace_start]
    for entry in _split_top_level(body):
        match = re.search(r"(?:this\.)?([A-Za-z_][A-Za-z0-9_]*)\s*(?:=|$)", entry)
        if match:
            positional.append(match.group(1))
    if brace_start is not None:
        end = raw.rfind("}")
        inner = raw[brace_start + 1 : end if end > brace_start else len(raw)]
        for entry in _split_top_level(inner):
            required = entry.startswith("required ")
            cleaned = entry[len("required ") :] if required else entry
            cleaned = cleaned.split("=")[0].strip()
            match = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*$", cleaned)
            if match:
                named[match.group(1)] = required
    return named, positional


def parse_classes(path: pathlib.Path) -> dict[str, DartClass]:
    raw = path.read_text(encoding="utf-8")
    clean = strip_noise(raw)
    starts = [0]
    for line in raw.split("\n")[:-1]:
        starts.append(starts[-1] + len(line) + 1)

    def line_of(offset: int) -> int:
        low, high = 0, len(starts) - 1
        while low < high:
            mid = (low + high + 1) // 2
            if starts[mid] <= offset:
                low = mid
            else:
                high = mid - 1
        return low + 1

    classes: dict[str, DartClass] = {}
    for head in CLASS_HEAD.finditer(clean):
        name = head.group("name")
        clauses = head.group("clauses") or ""
        extends_match = re.search(r"extends\s+([A-Za-z_][\w<>,\s\.]*?)(?:\s+(?:implements|with)\b|$)", clauses)
        implements_match = re.search(r"implements\s+([A-Za-z_][\w<>,\s\.]*?)(?:\s+with\b|$)", clauses)
        open_brace = clean.index("{", head.start())
        close_brace = _matching_brace(clean, open_brace)
        body = clean[open_brace + 1 : close_brace]
        body_offset = open_brace + 1

        members: dict[str, Member] = {}
        constructors: dict[str, Constructor] = {}
        member_lines: dict[str, list[int]] = {}

        # A member declaration can span lines -- `Future<void> playRange(` with
        # its parameters below, or a record return type wrapping onto the next
        # line. Matching one line at a time finds the `(` but never its `)`, so
        # each candidate is joined with everything up to the NEXT member start
        # before it is parsed.
        # A line beginning with a closer is the tail of the declaration above
        # it -- `  ) async {` closing a wrapped parameter list -- not the start
        # of a new member. Treating it as one truncates the declaration before
        # its `)` and loses the member entirely.
        candidates = [
            m
            for m in MEMBER.finditer(body)
            if m.group("rest").strip()[:1] not in (")", "}", "]", ",", "")
        ]
        member_starts = [m.start() for m in candidates]
        for position, line_match in enumerate(candidates):
            stop = (
                member_starts[position + 1]
                if position + 1 < len(member_starts)
                else len(body)
            )
            span = body[line_match.start() : stop]
            rest = " ".join(part.strip() for part in span.splitlines()).strip()
            rest = re.sub(r"^(?:@override\s+|static\s+|external\s+|covariant\s+|late\s+|final\s+|const\s+)+", "", rest)
            if not rest or rest.startswith(("//", "@", "}")):
                continue
            absolute = body_offset + line_match.start()  # noqa: F841
            line_no = line_of(absolute)
            mods = line_match.group("mods") or ""

            getter = GETTER.match(rest)
            if getter:
                member_lines.setdefault(getter.group("name"), []).append(line_no)
                members[getter.group("name")] = Member(
                    getter.group("name"), "getter", getter.group("type").strip(), line_no
                )
                continue
            setter = SETTER.match(rest)
            if setter:
                member_lines.setdefault("set " + setter.group("name"), []).append(line_no)
                members[setter.group("name")] = Member(
                    setter.group("name"), "setter", "", line_no
                )
                continue

            # Constructor: `Name(` or `Name.tag(` or `factory Name(`
            ctor = re.match(
                rf"(?P<factory>factory\s+)?{re.escape(name)}(?:\.(?P<tag>[A-Za-z_]\w*))?\s*\(",
                rest,
            )
            if ctor:
                line_start = body_offset + line_match.start()
                paren = clean.index("(", line_start)
                depth = 0
                cursor = paren
                while cursor < len(clean):
                    if clean[cursor] == "(":
                        depth += 1
                    elif clean[cursor] == ")":
                        depth -= 1
                        if depth == 0:
                            break
                    cursor += 1
                params = clean[paren + 1 : cursor]
                named, positional = parse_parameters(params)
                tag = ctor.group("tag") or ""
                constructors[tag] = Constructor(
                    tag, named, positional, line_no, bool(ctor.group("factory"))
                )
                continue

            declaration = parse_declaration(rest)
            if declaration:
                member_name, kind = declaration
                if "static" in mods and kind == "field":
                    kind = "static-field"
                member_lines.setdefault(member_name, []).append(line_no)
                members[member_name] = Member(member_name, kind, "", line_no)

        classes[name] = DartClass(
            name=name,
            file=str(path),
            line=line_of(head.start()),
            extends=extends_match.group(1).strip() if extends_match else None,
            implements=[
                part.strip().split("<")[0]
                for part in (implements_match.group(1).split(",") if implements_match else [])
                if part.strip()
            ],
            members=members,
            constructors=constructors,
            duplicate_members={
                key: lines for key, lines in member_lines.items() if len(lines) > 1
            },
        )
    return classes


def index_library(root: pathlib.Path, *subdirs: str) -> dict[str, DartClass]:
    """Every class declared under the given subdirectories, by name."""
    index: dict[str, DartClass] = {}
    for subdir in subdirs:
        for path in sorted((root / subdir).rglob("*.dart")):
            try:
                index.update(parse_classes(path))
            except (OSError, ValueError):
                continue
    return index


if __name__ == "__main__":
    target = pathlib.Path(sys.argv[1])
    for cls in parse_classes(target).values():
        print(f"class {cls.name}  (implements {cls.implements}, extends {cls.extends})")
        for ctor in cls.constructors.values():
            label = f"{cls.name}.{ctor.name}" if ctor.name else cls.name
            print(f"  ctor {label}: named={sorted(ctor.named)} positional={ctor.positional}")
        for member in sorted(cls.members.values(), key=lambda m: m.line):
            print(f"    {member.kind:12} {member.name}")
