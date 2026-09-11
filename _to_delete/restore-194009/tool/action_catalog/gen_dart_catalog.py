#!/usr/bin/env python3
"""Generate the Dart-side view of the action catalog.

The on-device driver needs, per action: where it lives, how to find it, and
whether it is safe to fire against a real account. Hand-copying that from
`formal/android_actions.json` into Dart would guarantee drift, so it is
generated, and `scripts/device-lab/prove-android.sh` regenerates and diffs it.

Output: `integration_test/support/generated_action_catalog.dart`
"""

from __future__ import annotations

import argparse
import json
import pathlib

HEADER = '''// GENERATED FILE -- DO NOT EDIT.
//
// Source:    formal/android_actions.json
// Generator: tool/action_catalog/gen_dart_catalog.py
//
// Regenerate with:
//   python3 tool/action_catalog/gen_dart_catalog.py
//
// `scripts/device-lab/prove-android.sh` regenerates this file and fails when it
// differs from what is committed, so an affordance added to the app cannot slip
// past the on-device matrix.

/// One catalogued user action of the Android app.
class CatalogAction {
  const CatalogAction({
    required this.id,
    required this.kind,
    required this.abstract,
    required this.surface,
    required this.destination,
    required this.file,
    required this.line,
    required this.labels,
    required this.key,
    required this.destructive,
    required this.external,
    required this.appleOnly,
    required this.deadCode,
    required this.permanentlyDisabled,
    this.widget,
    this.controller,
    this.enabledWhen,
    this.note,
  });

  final String id;
  final String kind;
  final String abstract;
  final String surface;

  /// `home`, `playback`, `configure/Capture`, `any`, or null when the action is
  /// not reachable from the signed-in shell (an auth or onboarding gate).
  final String? destination;

  final String file;
  final int line;

  /// Visible strings inside this widget's own constructor call, most specific
  /// first. A text finder should prefer [key] and fall back to labels.first.
  final List<String> labels;

  /// The `ValueKey` string, when the widget has one.
  final String? key;

  final bool destructive;
  final bool external;
  final bool appleOnly;
  final bool deadCode;
  final bool permanentlyDisabled;
  final String? widget;
  final String? controller;
  final String? enabledWhen;
  final String? note;

  /// True when an automated matrix may fire this against a real account on a
  /// real handset without an explicit opt-in.
  bool get deviceSafe =>
      !destructive && !external && !deadCode && !permanentlyDisabled;

  @override
  String toString() => '$id ($abstract) $file:$line';
}
'''


def dart_string(value: str | None) -> str:
    if value is None:
        return "null"
    escaped = (
        value.replace("\\", "\\\\")
        .replace("'", "\\'")
        .replace("$", "\\$")
        .replace("\n", "\\n")
        .replace("\r", "")
    )
    return f"'{escaped}'"


def dart_list(values: list[str]) -> str:
    if not values:
        return "<String>[]"
    inner = ", ".join(dart_string(v) for v in values)
    return f"<String>[{inner}]"


def render(catalog: dict) -> str:
    lines = [HEADER, "", "const List<CatalogAction> kAndroidActionCatalog = ["]
    for action in catalog["actions"]:
        if action["kind"] not in ("ui", "command"):
            continue
        lines.append("  CatalogAction(")
        lines.append(f"    id: {dart_string(action['id'])},")
        lines.append(f"    kind: {dart_string(action['kind'])},")
        lines.append(f"    abstract: {dart_string(action['abstract'])},")
        lines.append(f"    surface: {dart_string(action['surface'])},")
        lines.append(f"    destination: {dart_string(action.get('destination'))},")
        lines.append(f"    file: {dart_string(action['file'])},")
        lines.append(f"    line: {action['line']},")
        lines.append(f"    labels: {dart_list(action.get('labels') or [])},")
        lines.append(f"    key: {dart_string(action.get('key'))},")
        lines.append(f"    destructive: {str(bool(action.get('destructive'))).lower()},")
        lines.append(f"    external: {str(bool(action.get('external'))).lower()},")
        lines.append(f"    appleOnly: {str(bool(action.get('apple_only'))).lower()},")
        lines.append(f"    deadCode: {str(bool(action.get('dead_code'))).lower()},")
        lines.append(
            "    permanentlyDisabled: "
            f"{str(bool(action.get('permanently_disabled'))).lower()},"
        )
        lines.append(f"    widget: {dart_string(action.get('widget'))},")
        lines.append(
            f"    controller: {dart_string(action.get('controller') or action.get('method'))},"
        )
        lines.append(f"    enabledWhen: {dart_string(action.get('enabled_when'))},")
        lines.append(f"    note: {dart_string(action.get('note'))},")
        lines.append("  ),")
    lines.append("];")
    lines.append("")
    alphabet = sorted({a["abstract"] for a in catalog["actions"]})
    lines.append("/// Every abstract action the catalog realises.")
    lines.append("const List<String> kAbstractAlphabet = [")
    for name in alphabet:
        lines.append(f"  {dart_string(name)},")
    lines.append("];")
    lines.append("")
    counts = catalog["counts"]
    lines.append("/// Counts as of generation, so a suite can assert it is current.")
    lines.append("const Map<String, int> kCatalogCounts = {")
    for key in sorted(counts):
        lines.append(f"  {dart_string(key)}: {counts[key]},")
    lines.append("};")
    lines.append("")
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".", type=pathlib.Path)
    parser.add_argument(
        "--out",
        default="integration_test/support/generated_action_catalog.dart",
        type=pathlib.Path,
    )
    args = parser.parse_args()
    root = args.root.resolve()
    catalog = json.loads(
        (root / "formal" / "android_actions.json").read_text(encoding="utf-8")
    )
    out = root / args.out
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(render(catalog), encoding="utf-8")
    ui = sum(1 for a in catalog["actions"] if a["kind"] == "ui")
    commands = sum(1 for a in catalog["actions"] if a["kind"] == "command")
    print(f"wrote {args.out}: {ui} ui + {commands} command actions")


if __name__ == "__main__":
    main()
