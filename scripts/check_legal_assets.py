#!/usr/bin/env python3
"""Verify mobile legal assets and fail closed for signed releases."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST_PATH = ROOT / "assets" / "legal" / "manifest.json"
BANNER = "DRAFT TEMPLATE — NOT AN EXECUTED AGREEMENT — NOT LEGAL ADVICE"
SHA256 = re.compile(r"^[0-9a-f]{64}$")
COMMIT = re.compile(r"^[0-9a-f]{40}$")
ALLOWED_STATUS = {"draft", "approved", "expired", "superseded"}
RELEASE_SCRIPTS = (
    "scripts/release/android-build-aab.sh",
    "scripts/release/android-build-apk.sh",
    "scripts/release/ios-build-ipa.sh",
)


def add(errors: list[str], condition: bool, message: str) -> None:
    if not condition:
        errors.append(message)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release", action="store_true", help="require counsel-approved release metadata")
    args = parser.parse_args()
    errors: list[str] = []

    add(errors, MANIFEST_PATH.is_file(), f"missing {MANIFEST_PATH.relative_to(ROOT)}")
    if errors:
        return render(errors)

    try:
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return render([f"invalid manifest: {exc}"])

    add(errors, manifest.get("schema_version") == "sonus.mobile-legal.v1", "unsupported schema_version")
    add(errors, manifest.get("canonical_repository") == "sonus-auris/sonus-auris-docs", "unexpected canonical_repository")
    add(errors, bool(COMMIT.fullmatch(str(manifest.get("canonical_source_commit", "")))), "canonical_source_commit must be a 40-character SHA")
    add(errors, bool(COMMIT.fullmatch(str(manifest.get("canonical_manifest_commit", "")))), "canonical_manifest_commit must be a 40-character SHA")
    add(errors, manifest.get("render_profile") == "mobile-bundle-v1", "unexpected render_profile")
    add(errors, set(manifest.get("platforms", [])) == {"android", "ios"}, "platforms must contain android and ios")

    items = manifest.get("assets")
    add(errors, isinstance(items, list) and bool(items), "assets must be a non-empty list")
    if not isinstance(items, list):
        items = []

    seen_ids: set[str] = set()
    seen_paths: set[str] = set()
    for index, item in enumerate(items):
        if not isinstance(item, dict):
            errors.append(f"assets[{index}] must be an object")
            continue
        asset_id = str(item.get("id", ""))
        rel = str(item.get("path", ""))
        digest = str(item.get("sha256", ""))
        status = str(item.get("approval_status", ""))
        source = str(item.get("canonical_source_path", ""))

        add(errors, bool(asset_id), f"assets[{index}] missing id")
        add(errors, asset_id not in seen_ids, f"duplicate asset id: {asset_id}")
        seen_ids.add(asset_id)

        add(errors, rel.startswith("assets/legal/") and ".." not in Path(rel).parts, f"{asset_id}: unsafe bundle path {rel!r}")
        add(errors, rel not in seen_paths, f"duplicate bundle path: {rel}")
        seen_paths.add(rel)
        add(errors, source.startswith("docs/legal/external/") and source.endswith(".md"), f"{asset_id}: invalid canonical source path")
        add(errors, bool(SHA256.fullmatch(digest)), f"{asset_id}: sha256 must be 64 lowercase hexadecimal characters")
        add(errors, status in ALLOWED_STATUS, f"{asset_id}: unsupported approval_status {status!r}")

        path = ROOT / rel
        add(errors, path.is_file(), f"{asset_id}: missing {rel}")
        add(errors, not path.is_symlink(), f"{asset_id}: legal assets must be checked-in files, not symlinks")
        if path.is_file():
            body = path.read_bytes()
            actual = hashlib.sha256(body).hexdigest()
            add(errors, actual == digest, f"{asset_id}: digest mismatch; manifest={digest} actual={actual}")
            text = body.decode("utf-8")
            add(errors, BANNER in text, f"{asset_id}: missing draft/non-executed banner")
            add(errors, "Initials:" in text, f"{asset_id}: missing initials fields")
            add(errors, "By: ______________________________" in text, f"{asset_id}: missing blank signature line")
            add(errors, "NEVER GIT" in text.upper(), f"{asset_id}: missing non-Git records destination")

        if args.release:
            add(errors, status == "approved", f"{asset_id}: release blocked; approval_status={status!r}")
            add(errors, bool(item.get("effective_date")), f"{asset_id}: release blocked; effective_date is missing")
            add(errors, bool(item.get("approval_record")), f"{asset_id}: release blocked; approval_record is missing")

    actual_markdown = {
        str(path.relative_to(ROOT))
        for path in (ROOT / "assets" / "legal").glob("*.md")
        if path.is_file()
    }
    add(errors, actual_markdown == seen_paths, f"manifest/file mismatch: manifest={sorted(seen_paths)} files={sorted(actual_markdown)}")

    pubspec = (ROOT / "pubspec.yaml").read_text(encoding="utf-8")
    add(errors, "- assets/legal/" in pubspec, "pubspec.yaml must bundle assets/legal/ for Android and iOS")

    for rel in RELEASE_SCRIPTS:
        script = (ROOT / rel).read_text(encoding="utf-8")
        add(errors, "python3 scripts/check_legal_assets.py --release" in script, f"{rel} does not invoke the release legal gate")

    if args.release:
        add(errors, manifest.get("release_approved") is True, "release blocked; manifest release_approved is not true")

    if errors:
        return render(errors)

    mode = "release" if args.release else "integrity"
    print(f"mobile legal asset {mode} check: PASS ({len(items)} assets)")
    return 0


def render(errors: list[str]) -> int:
    print("mobile legal asset check: FAIL", file=sys.stderr)
    for error in errors:
        print(f"- {error}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
