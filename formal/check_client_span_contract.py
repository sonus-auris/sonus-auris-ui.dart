#!/usr/bin/env python3
"""Replay the shared client-span conformance vectors through real PostgreSQL.

`formal/contracts/client_span.v1.json` is read by two sides:

  * this script, which inserts each vector into a database with
    `supabase/migrations/20260823120000_client_telemetry_tracing.sql` applied
    and records whether it was accepted, rejected or rewritten; and
  * `test/client_telemetry_span_test.dart`, which pushes the same vectors
    through `ClientTelemetrySpan.validate()`.

The point of sharing them is the failure mode neither side can see alone: a
span the Dart considers valid but the database rejects is not a validation bug,
it is an *outage*, because the REST outbox posts spans in batches and one bad
row takes the whole batch down with it. Pinning both sides to one vector file
turns that into a test failure at desk time.

`sanitize` vectors matter most. They are the ones where the database accepts the
row but does not store what was sent -- redaction and duration recomputation --
and a client that assumes its value survived will draw wrong dashboards.

Usage:
    check_client_span_contract.py --dsn postgres://...      # against a database
    check_client_span_contract.py --check-vectors           # structure only, no DB

Exits non-zero on any disagreement.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any, NoReturn

CONTRACT = Path(__file__).resolve().parent / "contracts" / "client_span.v1.json"
TEST_USER = "11111111-1111-1111-1111-111111111111"

VALID_KINDS = {"internal", "client", "server", "producer", "consumer"}
VALID_STATUSES = {"unset", "ok", "error"}
VALID_OUTCOMES = {"accept", "reject", "sanitize"}


class ContractViolation(RuntimeError):
    pass


def fail(message: str) -> NoReturn:
    raise ContractViolation(message)


def require(condition: bool, message: str) -> None:
    if not condition:
        fail(message)


def load_contract() -> dict[str, Any]:
    require(CONTRACT.exists(), f"contract not found at {CONTRACT}")
    data = json.loads(CONTRACT.read_text(encoding="utf-8"))
    require(
        data.get("contract") == "sonus-auris/client-span/v1",
        "unexpected contract identifier",
    )
    vectors = data.get("vectors") or []
    require(vectors, "the contract declares no vectors")

    names = [vector["name"] for vector in vectors]
    require(len(names) == len(set(names)), "duplicate vector names")

    for vector in vectors:
        require(
            vector["expect"] in VALID_OUTCOMES,
            f"{vector['name']}: unknown expected outcome {vector['expect']!r}",
        )
        if vector["expect"] != "accept":
            require(
                vector.get("reason"),
                f"{vector['name']}: a non-accept vector must say why",
            )
        if vector["expect"] == "sanitize":
            require(
                "sanitized_attributes" in vector or "sanitized_duration_ms" in vector,
                f"{vector['name']}: a sanitize vector must state what it becomes",
            )

    # A vector file with no rejections proves nothing about the constraints, and
    # one with no acceptances proves nothing about the happy path.
    outcomes = {vector["expect"] for vector in vectors}
    require(
        VALID_OUTCOMES <= outcomes,
        f"the vector set does not exercise every outcome: missing {sorted(VALID_OUTCOMES - outcomes)}",
    )
    return data


def _sql_literal(value: Any) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return str(value)
    text = json.dumps(value) if isinstance(value, (dict, list)) else str(value)
    return "'" + text.replace("'", "''") + "'"


def _insert_statement(span: dict[str, Any]) -> str:
    columns = {
        "user_id": TEST_USER,
        "device_id": "conformance-device",
        "trace_id": span.get("trace_id"),
        "span_id": span.get("span_id"),
        "parent_span_id": span.get("parent_span_id"),
        "name": span.get("name"),
        "kind": span.get("kind", "internal"),
        "started_at": span.get("started_at"),
        "ended_at": span.get("ended_at"),
        "duration_ms": span.get("duration_ms"),
        "status": span.get("status", "unset"),
        "status_message": span.get("status_message"),
        "attributes": span.get("attributes", {}),
    }
    names = ", ".join(columns)
    values = ", ".join(_sql_literal(value) for value in columns.values())
    return f"insert into public.client_telemetry_spans ({names}) values ({values});"


def run_psql(dsn: str, sql: str) -> tuple[int, str]:
    process = subprocess.run(
        ["psql", dsn, "-v", "ON_ERROR_STOP=1", "-tA", "-c", sql],
        capture_output=True,
        text=True,
    )
    return process.returncode, (process.stdout + process.stderr).strip()


def _reset(dsn: str, data: dict[str, Any]) -> None:
    """Remove exactly the rows these vectors own, and nothing else.

    Two reasons this is scoped to the vectors' own (trace_id, span_id) pairs
    rather than to a device id. A previous run of this script is not the only
    thing that can collide -- `supabase/tests/client_telemetry_tracing_test.sql`
    uses some of the same well-known OpenTelemetry example ids, and running the
    two suites against one database must not make either fail. And deleting by
    a broader predicate would let this script quietly destroy real telemetry if
    someone pointed `--dsn` at a live branch database.
    """
    pairs = ", ".join(
        "('{}','{}')".format(vector["span"].get("trace_id", ""), vector["span"].get("span_id", ""))
        for vector in data["vectors"]
    )
    code, output = run_psql(
        dsn,
        "insert into auth.users (id) values ('" + TEST_USER + "') on conflict (id) do nothing; "
        "delete from public.client_telemetry_spans "
        f"where (trace_id, span_id) in ({pairs});",
    )
    require(code == 0, f"could not reset conformance rows: {output}")


def replay(dsn: str, data: dict[str, Any]) -> dict[str, Any]:
    _reset(dsn, data)
    results: list[dict[str, Any]] = []
    failures: list[str] = []

    for vector in data["vectors"]:
        name = vector["name"]
        span = vector["span"]
        expected = vector["expect"]

        # Each vector runs as the authenticated owner, so RLS is in force
        # exactly as it is for a real client. A superuser insert would bypass
        # every policy and prove nothing.
        statement = (
            "set local role authenticated; "
            f"select set_config('request.jwt.claim.sub', '{TEST_USER}', true); "
            + _insert_statement(span)
        )
        code, output = run_psql(dsn, f"begin; {statement} commit;")
        accepted = code == 0

        if expected == "reject":
            passed = not accepted
            detail = output.splitlines()[-1] if output else ""
        elif expected == "accept":
            passed = accepted
            detail = "" if accepted else output
        else:  # sanitize
            if not accepted:
                passed, detail = False, f"expected storage after rewrite, got: {output}"
            else:
                passed, detail = _check_sanitized(dsn, vector)

        results.append({"vector": name, "expected": expected, "passed": passed, "detail": detail})
        if not passed:
            failures.append(f"{name}: {detail}")

    return {"results": results, "failures": failures}


def _check_sanitized(dsn: str, vector: dict[str, Any]) -> tuple[bool, str]:
    span_id = vector["span"]["span_id"]
    code, output = run_psql(
        dsn,
        "set local role authenticated; "
        f"select set_config('request.jwt.claim.sub', '{TEST_USER}', true); "
        "select coalesce(attributes::text, '{}') || '|' || coalesce(duration_ms::text, 'null') "
        f"from public.client_telemetry_spans where span_id = '{span_id}';",
    )
    if code != 0:
        return False, output
    row = [line for line in output.splitlines() if "|" in line]
    if not row:
        return False, "row not found after insert"
    attributes_text, _, duration_text = row[-1].rpartition("|")
    stored_attributes = json.loads(attributes_text)

    if "sanitized_attributes" in vector:
        expected = vector["sanitized_attributes"]
        if stored_attributes != expected:
            return False, f"attributes are {stored_attributes}, expected {expected}"
    if "sanitized_duration_ms" in vector:
        expected_ms = vector["sanitized_duration_ms"]
        stored_ms = None if duration_text == "null" else int(duration_text)
        # The trigger derives this from the timestamps, so allow the millisecond
        # of slack that timestamp rounding can introduce.
        if stored_ms is None or abs(stored_ms - expected_ms) > 50:
            return False, f"duration_ms is {stored_ms}, expected about {expected_ms}"
    return True, ""


# ---------------------------------------------------------------------------
# Dart parity
# ---------------------------------------------------------------------------
#
# Transliteration of `ClientTelemetrySpan.validate()`. Same caveat as
# `upload_generation_model.py`: this is a port, not the Dart itself, and it goes
# stale if the Dart moves and this does not. `DART_SHAPES` is the tripwire.
#
# The asymmetry it exists to catch is one-directional and worth naming. Dart
# being *stricter* than the database is merely wasteful -- a span gets dropped
# on the client that would have been stored. Dart being *laxer* is an outage:
# the span is posted, the database rejects it, and because the REST outbox
# posts in batches, one bad span takes every good span in its batch with it.

DART_SOURCE = (
    Path(__file__).resolve().parents[1] / "lib/src/models/client_telemetry_span.dart"
)

DART_SHAPES = {
    "trace-id-pattern": r"\^\[0-9a-f\]\{32\}\$",
    "span-id-pattern": r"\^\[0-9a-f\]\{16\}\$",
    "rejects-all-zero-trace": r"value != '0' \* 32",
    "rejects-all-zero-span": r"value != '0' \* 16",
    "rejects-self-parent": r"a span cannot be its own parent",
    "name-bounds": r"trimmed\.length > 160",
    "ordering-bound": r"ended\.isBefore\(startedAtUtc\)",
    "attribute-count-bound": r"attributes\.length > 64",
    "attribute-size-bound": r"jsonEncode\(attributes\)\.length > 16384",
}


def dart_validate(span: dict[str, Any]) -> list[str]:
    """Mirror of `ClientTelemetrySpan.validate()`."""
    problems: list[str] = []
    trace_id = span.get("trace_id")
    span_id = span.get("span_id")
    parent_span_id = span.get("parent_span_id")

    def valid_trace(value: Any) -> bool:
        return (
            isinstance(value, str)
            and re.fullmatch(r"[0-9a-f]{32}", value) is not None
            and value != "0" * 32
        )

    def valid_span(value: Any) -> bool:
        return (
            isinstance(value, str)
            and re.fullmatch(r"[0-9a-f]{16}", value) is not None
            and value != "0" * 16
        )

    if not valid_trace(trace_id):
        problems.append("traceId")
    if not valid_span(span_id):
        problems.append("spanId")
    if parent_span_id is not None and not valid_span(parent_span_id):
        problems.append("parentSpanId")
    if parent_span_id is not None and parent_span_id == span_id:
        problems.append("selfParent")
    name = (span.get("name") or "").strip()
    if not name or len(name) > 160:
        problems.append("name")
    started, ended = span.get("started_at"), span.get("ended_at")
    if ended is not None and started is not None and ended < started:
        problems.append("ordering")
    message = span.get("status_message")
    if message is not None and len(message) > 1024:
        problems.append("statusMessage")
    attributes = span.get("attributes") or {}
    if len(attributes) > 64:
        problems.append("attributeCount")
    if len(json.dumps(attributes)) > 16384:
        problems.append("attributeSize")
    # `kind` and `status` are enums in Dart, so an unknown value cannot be
    # constructed at all. That is why `unknown-kind` is a database-only
    # rejection and is exempted from parity below.
    return problems


DART_UNREPRESENTABLE = {"unknown-kind"}


def check_dart_parity(data: dict[str, Any]) -> dict[str, Any]:
    if not DART_SOURCE.exists():
        fail(f"Dart model not found at {DART_SOURCE}")
    source = DART_SOURCE.read_text(encoding="utf-8")
    stale = [name for name, pattern in DART_SHAPES.items() if re.search(pattern, source) is None]
    require(
        not stale,
        "the Dart span model changed shape and this parity check was not updated: "
        + ", ".join(sorted(stale)),
    )

    disagreements: list[str] = []
    for vector in data["vectors"]:
        name = vector["name"]
        if name in DART_UNREPRESENTABLE:
            continue
        rejected_by_dart = bool(dart_validate(vector["span"]))
        rejected_by_db = vector["expect"] == "reject"
        if rejected_by_dart and not rejected_by_db:
            disagreements.append(f"{name}: Dart rejects a span the database stores (wasteful)")
        elif rejected_by_db and not rejected_by_dart:
            disagreements.append(
                f"{name}: Dart accepts a span the database rejects -- this drops the whole batch"
            )
    require(not disagreements, "; ".join(disagreements))
    return {
        "dart_source": DART_SOURCE.name,
        "shapes_matched": len(DART_SHAPES),
        "vectors_compared": len(data["vectors"]) - len(DART_UNREPRESENTABLE),
        "exempt": sorted(DART_UNREPRESENTABLE),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dsn", help="PostgreSQL connection string with the migration applied")
    parser.add_argument("--check-vectors", action="store_true",
                        help="validate the vector file's structure without a database")
    parser.add_argument("--check-dart-parity", action="store_true",
                        help="compare the Dart model's rules against the vectors, no database")
    args = parser.parse_args()

    try:
        data = load_contract()
        if args.check_dart_parity:
            print(json.dumps(check_dart_parity(data), sort_keys=True))
            return 0
        if args.check_vectors or not args.dsn:
            print(json.dumps({
                "contract": data["contract"],
                "vectors": len(data["vectors"]),
                "status": "structure-ok",
                "note": "no --dsn given; the database side was not replayed",
            }, sort_keys=True))
            return 0

        parity = check_dart_parity(data)
        report = replay(args.dsn, data)
        passed = sum(1 for row in report["results"] if row["passed"])
        print(json.dumps({
            "contract": data["contract"],
            "dart_parity": parity,
            "vectors": len(report["results"]),
            "passed": passed,
            "status": "ok" if not report["failures"] else "failed",
            "failures": report["failures"],
        }, sort_keys=True, indent=2))
        return 0 if not report["failures"] else 1
    except ContractViolation as violation:
        print(f"CONTRACT VIOLATION: {violation}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
