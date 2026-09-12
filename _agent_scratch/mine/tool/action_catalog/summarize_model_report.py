#!/usr/bin/env python3
"""Render one line per fact from an android_action_model.py JSON report.

Kept as a file rather than inlined into `prove-android.sh` because a `python3 -c`
heredoc inside a bash function inside a redirected pipeline is three quoting
layers deep, and the first version of it was silently broken for exactly that
reason -- printing a SyntaxError while the phase still reported green.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys


def summarize_verify(report: dict) -> list[str]:
    pairs = report["ordered_pair_coverage"]
    return [
        "  {states} states, {transitions} transitions, {obligations} non-vacuous "
        "obligations".format(
            states=report["reachable_states"],
            transitions=report["transitions"],
            obligations=report["invariant_obligations_tested"],
        ),
        "  safety invariants held: {0}".format(
            len(report["safety_invariants_held"])
        ),
        "  defect invariants refuted: {0}".format(
            len(report["defect_invariants_refuted"])
        ),
        "  witnesses reached: {0}".format(len(report["witnesses_reached"])),
        "  ordered pairs realisable: {realisable}/{possible}".format(**pairs),
        "  {0}".format(report["bound_note"]),
    ]


def summarize_negation(report: dict) -> list[str]:
    lines = []
    for row in report["results"]:
        depth = len(row["counterexample"] or [])
        verdict = "refuted at depth {0}".format(depth) if row["refuted"] else "NOT REFUTED"
        lines.append("  {0}: {1}".format(row["invariant"], verdict))
    if report["failures"]:
        lines.extend("  " + failure for failure in report["failures"])
    return lines


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("report", type=pathlib.Path)
    parser.add_argument("--negation", action="store_true")
    args = parser.parse_args()
    report = json.loads(args.report.read_text(encoding="utf-8"))
    lines = summarize_negation(report) if args.negation else summarize_verify(report)
    print("\n".join(lines))
    if args.negation and report.get("failures"):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
