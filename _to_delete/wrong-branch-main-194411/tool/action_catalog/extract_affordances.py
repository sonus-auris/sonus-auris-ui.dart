#!/usr/bin/env python3
"""Extract every user-invocable UI affordance from the Flutter sources.

This is the DENOMINATOR for `verify_catalog.py`. It finds every callback site
in `lib/main.dart` and `lib/src/widgets/*.dart` mechanically, so a curated
catalog entry cannot go missing without the completeness check failing.

It deliberately does not model Dart semantics. It records, per site:

  * the callback parameter name and its `file:line`
  * the enclosing constructor call, found by counting brackets backwards over a
    comment- and string-blanked copy of the file
  * whether the site is `: null` (a permanently disabled affordance)
  * whether the site is a *declaration* (a field or constructor parameter of a
    private widget class) rather than a live call site
  * nearby label / title / tooltip / hint strings and `Key('...')` values, which
    are what an on-device finder actually targets

Output: JSON on stdout, or to `--out`.
"""

from __future__ import annotations

import argparse
import bisect
import json
import pathlib
import re
import sys

# Only an *argument name* counts. Requiring an opening bracket, a comma or a
# line start in front rules out `colorScheme.onSurface` and
# `AutovalidateMode.onUserInteraction` landing on a ternary's `:`.
CALLBACK = re.compile(r"(?:(?<=\()|(?<=,)|(?<=\{)|(?<=\[)|(?<=^)|(?<=\n))\s*(?P<name>on[A-Z][A-Za-z0-9]*)\s*:(?!:)")

# `final VoidCallback onStart;`, `required this.onStart,`, `this.onStop,`
DECLARATION = re.compile(
    r"^\s*(?:required\s+)?(?:final\s+)?(?:this\.)?"
    r"(?:[A-Za-z_][\w<>,?\s]*\s+)?(?P<name>on[A-Z][A-Za-z0-9]*)\s*[;,)]"
)

STRING_ARG = re.compile(
    r"\b(?P<key>label|labelText|title|tooltip|hintText|helperText|semanticsLabel|text)"
    r"\s*:\s*(?:const\s+)?(?:Text\(\s*)?'(?P<val>(?:[^'\\]|\\.)*)'"
)
BARE_TEXT = re.compile(r"\bText\(\s*'(?P<val>(?:[^'\\]|\\.)*)'")
KEY_ARG = re.compile(r"\b(?:Value|PageStorage|Global)?Key\(\s*'(?P<val>[^']*)'\s*\)")
# The identifier immediately before a `(`, tolerating generic type arguments
# (`DropdownButtonFormField<UploadNetworkPolicy>(`) and one level of nesting.
IDENT_BEFORE = re.compile(
    r"([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?)"
    r"\s*(?:<[^<>]*(?:<[^<>]*>[^<>]*)*>)?\s*$"
)
CLASS_DECL = re.compile(r"^(?:final\s+|abstract\s+|sealed\s+|base\s+)*class\s+([A-Za-z_][A-Za-z0-9_]*)", re.MULTILINE)

# Flutter framework constructors that own a real gesture. A callback attached
# to one of these IS an affordance; a callback passed into a class this repo
# declares is plumbing that forwards to one of these somewhere else.
TERMINAL_WIDGETS = frozenset(
    {
        "ElevatedButton", "FilledButton", "OutlinedButton", "TextButton",
        "IconButton", "BackButton", "CloseButton", "FloatingActionButton",
        "SegmentedButton", "DropdownButton", "DropdownButtonFormField",
        "DropdownMenu", "PopupMenuButton", "PopupMenuItem", "MenuItemButton",
        "Switch", "SwitchListTile", "Checkbox", "CheckboxListTile",
        "Radio", "RadioListTile", "Slider", "RangeSlider", "ListTile",
        "GestureDetector", "InkWell", "InkResponse", "Dismissible",
        "TextField", "TextFormField", "SearchBar", "Autocomplete",
        "ActionChip", "ChoiceChip", "FilterChip", "InputChip", "RawChip",
        "NavigationBar", "NavigationRail", "BottomNavigationBar", "TabBar",
        "SnackBarAction", "Tooltip", "Draggable", "ReorderableListView",
        "RefreshIndicator", "Radio.adaptive", "Switch.adaptive",
    }
)


# Constructors that never own an affordance: if bracket-walking lands on one of
# these the real owner is a bare closure or a collection literal, and the site is
# reported with widget=None rather than a misleading parent.
LAYOUT_ONLY = frozenset(
    {
        "Column",
        "Row",
        "ListView",
        "Form",
        "Padding",
        "Center",
        "Expanded",
        "Flexible",
        "SizedBox",
        "Wrap",
        "Stack",
        "Container",
        "SingleChildScrollView",
        "Align",
        "Card",
    }
)

# `on*` argument names that are Material colour roles or enum values, not
# callbacks. They are syntactically indistinguishable from `onPressed:`.
NOT_A_CALLBACK = frozenset(
    {
        "onPrimary", "onSecondary", "onTertiary", "onSurface", "onBackground",
        "onError", "onPrimaryContainer", "onSecondaryContainer",
        "onTertiaryContainer", "onErrorContainer", "onSurfaceVariant",
        "onInverseSurface", "onPrimaryFixed", "onSecondaryFixed",
        "onTertiaryFixed", "onPrimaryFixedVariant", "onSecondaryFixedVariant",
        "onTertiaryFixedVariant", "onSurfaceTint", "onUserInteraction",
    }
)

# Constructors whose `on*` arguments are stream/future plumbing, not UI.
NOT_AN_AFFORDANCE_CALL = frozenset({"listen", "then", "catchError", "ColorScheme"})

# Keywords that can precede a `(` and are not constructor calls.
CONTROL_FLOW = frozenset(
    {"if", "for", "while", "switch", "return", "assert", "catch", "await", "print"}
)

SINGLE_QUOTE = "'"
DOUBLE_QUOTE = '"'
TRIPLE_SINGLE = SINGLE_QUOTE * 3
TRIPLE_DOUBLE = DOUBLE_QUOTE * 3


def strip_noise(text: str) -> str:
    """Blank comments and string literals, preserving every character offset."""
    out = list(text)
    index = 0
    length = len(text)
    while index < length:
        char = text[index]
        if char == "/" and text.startswith("//", index):
            stop = text.find("\n", index)
            stop = length if stop == -1 else stop
            for k in range(index, stop):
                out[k] = " "
            index = stop
        elif char == "/" and text.startswith("/*", index):
            stop = text.find("*/", index + 2)
            stop = length if stop == -1 else stop + 2
            for k in range(index, stop):
                if out[k] != "\n":
                    out[k] = " "
            index = stop
        elif char in (SINGLE_QUOTE, DOUBLE_QUOTE):
            if text.startswith(TRIPLE_SINGLE, index):
                quote = TRIPLE_SINGLE
            elif text.startswith(TRIPLE_DOUBLE, index):
                quote = TRIPLE_DOUBLE
            else:
                quote = char
            cursor = index + len(quote)
            while cursor < length:
                if text[cursor] == "\\":
                    cursor += 2
                    continue
                if text.startswith(quote, cursor):
                    cursor += len(quote)
                    break
                cursor += 1
            for k in range(index + len(quote), min(cursor - len(quote), length)):
                if out[k] != "\n":
                    out[k] = " "
            index = cursor
        else:
            index += 1
    return "".join(out)


def enclosing_call(clean: str, offset: int) -> tuple[str | None, int | None]:
    """Return (constructor name, offset of its `(`) for the call owning `offset`."""
    depth = 0
    index = offset - 1
    while index >= 0:
        char = clean[index]
        if char in ")]}":
            depth += 1
        elif char in "([{":
            if depth == 0:
                if char == "(":
                    match = IDENT_BEFORE.search(clean[max(0, index - 90) : index])
                    if match:
                        name = match.group(1)
                        head = name.split(".")[0]
                        if head in LAYOUT_ONLY:
                            return None, index
                        if head in CONTROL_FLOW:
                            return None, index
                        return name, index
                    return None, index
                # `[` or `{`: a collection literal or block; keep walking out.
            else:
                depth -= 1
        index -= 1
    return None, None


CONTROLLER_CALL = re.compile(
    r"\b(?:widget\.)?(?:_)?(?:controller|ac)\.(?P<method>[A-Za-z_][A-Za-z0-9_]*)"
)
# Handlers appear both as calls (`_apply()`) and as tear-offs (`: _apply`).
LOCAL_HANDLER = re.compile(r"\b(?P<name>_[a-z][A-Za-z0-9_]*)\b")
FORWARDED = re.compile(r"\b(?:widget\.)?(?P<name>on[A-Z][A-Za-z0-9]*)\b")
# `enabled ? _submitCode : null`, `_busy ? null : _signOut`,
# `recorder.isRecording ? onStop : null` -- the condition is the enablement rule.
DISABLING_TERNARY = re.compile(
    r"^\s*(?P<cond>.+?)\s*\?\s*(?P<then>null\b|.+?)\s*:\s*(?P<other>null\b|.+)$",
    re.DOTALL,
)
SET_STATE = re.compile(r"\bsetState\s*\(")
NAV_POP = re.compile(r"\bNavigator\.(?:of\([^)]*\)\.)?pop\b")
SHOW_DIALOG = re.compile(r"\bshow(?:Dialog|DatePicker|TimePicker|ModalBottomSheet)\b")


def callback_expression(clean: str, raw: str, colon_offset: int, limit: int = 1400) -> str:
    """The argument value after `onX:`, up to the comma that closes it."""
    depth = 0
    index = colon_offset + 1
    end = min(len(clean), colon_offset + limit)
    while index < end:
        char = clean[index]
        if char in "([{":
            depth += 1
        elif char in ")]}":
            if depth == 0:
                break
            depth -= 1
        elif char == "," and depth == 0:
            break
        index += 1
    return raw[colon_offset + 1 : index]


def enablement_guard(expression: str) -> str | None:
    """The condition of a `cond ? X : null` / `cond ? null : X` disabling ternary."""
    flat = " ".join(expression.split())
    match = DISABLING_TERNARY.match(flat)
    if not match:
        return None
    then_null = match.group("then").strip().startswith("null")
    other_null = match.group("other").strip().startswith("null")
    if not (then_null or other_null):
        return None
    condition = match.group("cond").strip()
    return f"not({condition})" if then_null else condition


def expression_facts(expression: str) -> dict:
    """What the callback body actually reaches for."""
    forwarded = [m.group("name") for m in FORWARDED.finditer(expression)]
    return {
        "controller_calls": sorted(
            {m.group("method") for m in CONTROLLER_CALL.finditer(expression)}
        ),
        "local_handlers": sorted(
            {m.group("name") for m in LOCAL_HANDLER.finditer(expression)}
        ),
        "forwards_param": forwarded[0] if forwarded else None,
        "enabled_when": enablement_guard(expression),
        "sets_state": bool(SET_STATE.search(expression)),
        "pops_route": bool(NAV_POP.search(expression)),
        "opens_dialog": bool(SHOW_DIALOG.search(expression)),
    }


def call_extent(clean: str, open_paren: int, limit: int = 6000) -> int:
    """Offset just past the `)` that closes the call opening at `open_paren`."""
    depth = 0
    index = open_paren
    end = min(len(clean), open_paren + limit)
    while index < end:
        char = clean[index]
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
            if depth == 0:
                return index + 1
        index += 1
    return end


def context_strings(raw: str, clean: str, widget_offset: int | None, fallback: int) -> dict:
    """Labels and keys belonging to THIS widget call, not to its neighbours.

    Scanning a fixed line window bleeds labels across adjacent affordances --
    which is how `Save Permanently` acquires the neighbouring `Start timestamp`
    field's label and gets mistaken for the recorder's Start button. Reading the
    enclosing call's own extent is exact.
    """
    if widget_offset is None:
        start, stop = max(0, fallback - 200), min(len(raw), fallback + 400)
    else:
        start, stop = widget_offset, call_extent(clean, widget_offset)
    blob = raw[start:stop]
    labels = [m.group("val") for m in STRING_ARG.finditer(blob)]
    labels += [m.group("val") for m in BARE_TEXT.finditer(blob)]
    keys = [m.group("val") for m in KEY_ARG.finditer(blob)]
    seen: set[str] = set()
    ordered = [x for x in labels if not (x in seen or seen.add(x))]
    return {"labels": ordered[:6], "keys": keys[:3]}


def line_starts(raw: str) -> list[int]:
    starts = [0]
    for line in raw.split("\n")[:-1]:
        starts.append(starts[-1] + len(line) + 1)
    return starts


CLASS_AT = re.compile(
    r"^(?:final\s+|abstract\s+|sealed\s+|base\s+)*class\s+([A-Za-z_][A-Za-z0-9_]*)"
)


def class_index(clean_lines: list[str]) -> list[tuple[int, str]]:
    """(1-based line, class name) for every top-level class in the file."""
    out: list[tuple[int, str]] = []
    for i, line in enumerate(clean_lines):
        match = CLASS_AT.match(line)
        if match:
            out.append((i + 1, match.group(1)))
    return out


def enclosing_class(index: list[tuple[int, str]], line_no: int) -> str | None:
    found = None
    for start, name in index:
        if start <= line_no:
            found = name
        else:
            break
    return found


def widget_of_state(name: str | None) -> str | None:
    """`_HomeViewState` -> `_HomeView`; `_HomeView` -> `_HomeView`."""
    if name is None:
        return None
    return name[: -len("State")] if name.endswith("State") and len(name) > 5 else name


METHOD_DECL = re.compile(
    r"^\s{2,}(?:@override\s+)?(?:static\s+)?"
    r"(?:[A-Za-z_][\w<>,\s\?\.]*?\s+)?(?P<name>_[a-z][A-Za-z0-9_]*)\s*\("
)


def local_handler_index(raw: str, clean: str) -> dict[str, dict]:
    """Map `_handlerName` -> the controller methods and helpers its body calls.

    Terminal affordances mostly point at a private State method (`_apply`,
    `_signOut`, `_save`) rather than at the controller directly. Without this hop
    the catalog would stop one level short of the command it actually invokes.
    """
    clean_lines = clean.splitlines()
    raw_lines = raw.splitlines()
    classes = class_index(clean_lines)
    index: dict[str, dict] = {}
    for i, line in enumerate(clean_lines):
        match = METHOD_DECL.match(line)
        if not match:
            continue
        body: list[str] = []
        depth = 0
        saw = False
        cursor = i
        while cursor < len(clean_lines) and cursor - i < 260:
            current = clean_lines[cursor]
            body.append(raw_lines[cursor])
            depth += current.count("{") - current.count("}")
            if "{" in current:
                saw = True
            if saw and depth <= 0:
                break
            if not saw and current.rstrip().endswith(";"):
                break
            cursor += 1
        blob = "\n".join(body)
        owner = widget_of_state(enclosing_class(classes, i + 1))
        key = f"{owner}.{match.group('name')}"
        index[key] = {
            "line": i + 1,
            "controller_calls": sorted(
                {m.group("method") for m in CONTROLLER_CALL.finditer(blob)}
            ),
            "local_handlers": sorted(
                {m.group("name") for m in LOCAL_HANDLER.finditer(blob)}
                - {match.group("name")}
            ),
            "forwards_param": next(
                (m.group("name") for m in FORWARDED.finditer(blob)), None
            ),
        }
    return index


def resolve_forwarding(rows: list[dict], handlers: dict[str, dict], max_depth: int = 8) -> None:
    """Chain `onStop: widget.onStop` back to the controller method that feeds it.

    A terminal affordance often only forwards a callback its enclosing widget was
    given. The supplier is the *forwarding* site that passes that same parameter
    name into that same widget constructor. Following the chain is what turns
    `onStop` into `stopRecording`, which is what the action catalog needs.
    """
    suppliers: dict[tuple[str, str], dict] = {}
    for row in rows:
        if row["role"] == "forwarding" and row["widget"]:
            suppliers[(row["widget"].split(".")[0], row["callback"])] = row

    def supplier_for(owner: str, param: str) -> dict | None:
        """`_FooState` belongs to `_Foo` when the widget is private and to `Foo`
        when it is public; try both spellings rather than guessing."""
        for candidate in (owner, owner.lstrip("_"), f"_{owner.lstrip('_')}"):
            found = suppliers.get((candidate, param))
            if found is not None:
                return found
        return None

    for row in rows:
        if row["role"] not in ("terminal", "helper"):
            continue
        chain: list[str] = []
        current = row
        depth = 0
        while depth < max_depth:
            if current["controller_calls"]:
                break
            owner = widget_of_state(current.get("enclosing_class"))
            owner_spellings = [owner, owner.lstrip("_"), f"_{owner.lstrip('_')}"] if owner else []
            key = next(
                (
                    f"{spelling}.{h}"
                    for h in current.get("local_handlers") or []
                    for spelling in owner_spellings
                    if f"{spelling}.{h}" in handlers
                ),
                None,
            )
            handler = key
            if handler is not None and key not in chain:
                chain.append(key)
                entry = handlers[key]
                current = {
                    "controller_calls": entry["controller_calls"],
                    "local_handlers": entry["local_handlers"],
                    "forwards_param": entry["forwards_param"],
                    "enclosing_class": current.get("enclosing_class"),
                    "file": row["file"],
                    "line": entry["line"],
                }
                depth += 1
                continue
            param = current.get("forwards_param")
            if not param or not owner:
                break
            supplier = supplier_for(owner, param)
            if supplier is None:
                break
            chain.append(f"{owner}.{param}")
            current = supplier
            depth += 1
        row["forward_chain"] = chain
        row["resolved_controller_calls"] = (
            current["controller_calls"] if current is not row else row["controller_calls"]
        )
        row["resolved_local_handlers"] = (
            current["local_handlers"] if current is not row else row["local_handlers"]
        )
        row["resolved_in"] = (
            f"{current['file']}:{current['line']}" if current is not row else None
        )


def repo_declared_classes(root: pathlib.Path) -> set[str]:
    """Every class this repository declares under `lib/`.

    Used to separate a real affordance (a callback on a framework widget) from
    plumbing (the same callback handed to a widget declared here, which forwards
    it to a framework widget somewhere else).
    """
    names: set[str] = set()
    for path in (root / "lib").rglob("*.dart"):
        names.update(CLASS_DECL.findall(strip_noise(path.read_text(encoding="utf-8"))))
    return names


def classify(widget: str | None, declared: set[str]) -> str:
    """terminal | helper | forwarding | unresolved.

    terminal    the callback is attached to a Flutter widget that owns a gesture
    helper      it is attached to a local builder function (`_slider(...)`), which
                constructs such a widget one level down -- still an affordance
    forwarding  it is handed to a widget this repo declares, which passes it on
    unresolved  the enclosing call could not be identified; must be zero
    """
    if widget is None:
        return "unresolved"
    head = widget.split(".")[0]
    if widget in TERMINAL_WIDGETS or head in TERMINAL_WIDGETS:
        return "terminal"
    if head in declared:
        return "forwarding"
    if head[:1] == "_" and head[1:2].islower():
        return "helper"
    if head[:1].islower():
        return "helper"
    return "unresolved"


def extract(root: pathlib.Path, rel_files: list[str]) -> list[dict]:
    declared = repo_declared_classes(root)
    handlers: dict[str, dict] = {}
    rows: list[dict] = []
    for rel in rel_files:
        raw = (root / rel).read_text(encoding="utf-8")
        clean = strip_noise(raw)
        lines = raw.splitlines()
        clean_lines = clean.splitlines()
        classes = class_index(clean_lines)
        handlers.update(local_handler_index(raw, clean))
        starts = line_starts(raw)

        for i, line in enumerate(lines):
            decl = DECLARATION.match(line)
            if decl and decl.group("name") in NOT_A_CALLBACK:
                continue
            if decl and not CALLBACK.search(line):
                rows.append(
                    {
                        "file": rel,
                        "line": i + 1,
                        "callback": decl.group("name"),
                        "site": "declaration",
                        "role": "declaration",
                        "enclosing_class": enclosing_class(classes, i + 1),
                        "widget": None,
                        "widget_line": None,
                        "disabled": False,
                        "labels": [],
                        "keys": [],
                        "expression": "",
                        "controller_calls": [],
                        "local_handlers": [],
                        "forwards_param": None,
                        "enabled_when": None,
                        "sets_state": False,
                        "pops_route": False,
                        "opens_dialog": False,
                        "source": line.strip()[:160],
                    }
                )

        for match in CALLBACK.finditer(clean):
            if match.group("name") in NOT_A_CALLBACK:
                continue
            offset = match.start("name")
            widget, widget_offset = enclosing_call(clean, offset)
            line_no = bisect.bisect_right(starts, offset)
            tail = clean[match.end() : match.end() + 40]
            if widget and widget.split(".")[-1] in NOT_AN_AFFORDANCE_CALL:
                continue
            if widget and widget.split(".")[0] in NOT_AN_AFFORDANCE_CALL:
                continue
            expression = callback_expression(clean, raw, match.end() - 1)
            facts = expression_facts(expression)
            context = context_strings(raw, clean, widget_offset, offset)
            rows.append(
                {
                    "file": rel,
                    "line": line_no,
                    "callback": match.group("name"),
                    "site": "call",
                    "role": classify(widget, declared),
                    "enclosing_class": enclosing_class(classes, line_no),
                    "widget": widget,
                    "widget_line": (
                        bisect.bisect_right(starts, widget_offset)
                        if widget_offset is not None
                        else None
                    ),
                    "disabled": bool(re.match(r"\s*null\b", tail)),
                    "labels": context["labels"],
                    "keys": context["keys"],
                    "expression": " ".join(expression.split())[:220],
                    **facts,
                    "source": lines[line_no - 1].strip()[:160],
                }
            )

    rows.sort(key=lambda r: (r["file"], r["line"], r["callback"], r["site"]))
    resolve_forwarding(rows, handlers)
    return rows


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument("--out", type=pathlib.Path)
    args = parser.parse_args()
    root = args.root.resolve()
    files = (
        ["lib/main.dart"]
        + sorted(str(p.relative_to(root)) for p in (root / "lib/src/widgets").glob("*.dart"))
        + sorted(str(p.relative_to(root)) for p in (root / "lib/src/theme").glob("*.dart"))
    )
    rows = extract(root, files)
    payload = {
        "schema_version": 1,
        "generator": "tool/action_catalog/extract_affordances.py",
        "files": files,
        "affordance_sites": rows,
        "counts": {
            "total": len(rows),
            "call_sites": sum(1 for r in rows if r["site"] == "call"),
            "declarations": sum(1 for r in rows if r["site"] == "declaration"),
            "permanently_disabled": sum(1 for r in rows if r["disabled"]),
            "terminal": sum(1 for r in rows if r["role"] == "terminal"),
            "helper": sum(1 for r in rows if r["role"] == "helper"),
            "forwarding": sum(1 for r in rows if r["role"] == "forwarding"),
            "unresolved": sum(1 for r in rows if r["role"] == "unresolved"),
        },
    }
    text = json.dumps(payload, indent=2, sort_keys=True) + "\n"
    if args.out:
        args.out.write_text(text, encoding="utf-8")
        print(
            f"wrote {args.out}: {payload['counts']['terminal']} terminal, "
            f"{payload['counts']['helper']} helper-built, "
            f"{payload['counts']['forwarding']} forwarding sites, "
            f"{payload['counts']['unresolved']} unresolved, "
            f"{payload['counts']['declarations']} declarations",
            file=sys.stderr,
        )
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()
