#!/usr/bin/env bash
# Fetch and verify the pinned tla2tools.jar.
#
# `check-tlc.sh` refuses to run without a jar whose sha256 matches
# formal/scripts/tla2tools.lock. This script is the one place that fetches it,
# so every environment -- a developer Mac, this repository's CI, and a sandbox
# with a restricted egress allowlist -- ends up with the same bytes.
#
# The jar is deliberately NOT committed (see formal/tools/.gitignore): it is
# 4.3 MB of build output, and a pin plus a fetch is a better contract than a
# binary in git.
#
# Usage:
#   formal/scripts/fetch-tla2tools.sh            # fetch if missing, verify always
#   formal/scripts/fetch-tla2tools.sh --force    # re-fetch even if present
#   formal/scripts/fetch-tla2tools.sh --verify   # verify only, never fetch
#
# Exit status:
#   0   the jar is present and matches the pin
#   2   a required command is missing
#   3   the download failed (no network, or the release asset moved)
#   4   the jar is present but does not match the pin
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
lock_file="$repo_root/formal/scripts/tla2tools.lock"

note() { printf '%s\n' "$*" >&2; }
fail() { local status="$1"; shift; printf 'error: %s\n' "$*" >&2; exit "$status"; }
need() { command -v "$1" >/dev/null 2>&1 || fail 2 "required command is missing: $1"; }

mode="fetch"
force=0
while (( $# > 0 )); do
  case "$1" in
    --force)  force=1; shift ;;
    --verify) mode="verify"; shift ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail 2 "unrecognized argument: $1" ;;
  esac
done

need python3
[[ -f "$lock_file" ]] || fail 2 "missing pin file: formal/scripts/tla2tools.lock"

# `tomllib` is Python 3.11+. This script has to run on whatever python3 the
# machine has -- macOS ships 3.9, and one of this project's sandboxes has 3.10 --
# so it reads the three scalars it needs directly rather than requiring a TOML
# parser. `check-tlc.sh` still uses tomllib, because it reads whole manifests.
read -r url expected install_path < <(python3 - "$lock_file" <<'PY'
import re, sys

text = open(sys.argv[1], encoding="utf-8").read()
section = text.split("[tla2tools]", 1)[-1]


def scalar(key):
    match = re.search(rf'^\s*{key}\s*=\s*"([^"]*)"', section, re.MULTILINE)
    return match.group(1) if match else ""


print(scalar("url"), scalar("sha256"), scalar("install_path"))
PY
)

[[ -n "$url" ]]          || fail 2 "tla2tools.lock has no url"
[[ -n "$install_path" ]] || fail 2 "tla2tools.lock has no install_path"
jar="${TLA2TOOLS_JAR:-$repo_root/$install_path}"

if [[ "$expected" == UNPINNED-* || -z "$expected" ]]; then
  fail 2 "tla2tools.lock still carries a placeholder sha256. A run made with an
unpinned jar is unreproducible; record the real hash before using it."
fi

# `shasum -a 256` on macOS, `sha256sum` on Linux.
hash_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    fail 2 "neither sha256sum nor shasum is available"
  fi
}

if [[ -f "$jar" && "$force" != 1 ]]; then
  actual="$(hash_of "$jar")"
  if [[ "$actual" == "$expected" ]]; then
    note "tla2tools.jar present and pinned: ${jar#"$repo_root/"}"
    exit 0
  fi
  if [[ "$mode" == "verify" ]]; then
    fail 4 "sha256 mismatch for $jar
  expected $expected
  actual   $actual"
  fi
  note "sha256 mismatch; re-fetching"
fi

if [[ "$mode" == "verify" ]]; then
  fail 4 "no jar at $jar and --verify was given"
fi

need curl
mkdir -p "$(dirname "$jar")"
tmp="$jar.partial.$$"

note "fetching $url"
if ! curl --fail --location --silent --show-error --retry 3 --retry-delay 2 \
     --max-time 300 --output "$tmp" "$url"; then
  fail 3 "download failed. The TLA+ tools are published as a GitHub release
asset; if this environment can reach github.com only over git, clone
https://github.com/tlaplus/tlaplus and build the jar, or copy one in and
re-run with --verify."
fi

actual="$(hash_of "$tmp")"
if [[ "$actual" != "$expected" ]]; then
  fail 4 "downloaded jar does not match the pin
  expected $expected
  actual   $actual
Either the release asset was replaced upstream (a real finding -- do not
silently update the pin) or the download was corrupted. The rejected bytes
remain at $tmp for inspection."
fi

if [[ -f "$jar" ]]; then
  backup="$jar.backup.$(date -u +%Y%m%dT%H%M%SZ).$$"
  mv -- "$jar" "$backup"
  note "preserved the previous jar at ${backup#"$repo_root/"}"
fi
mv -- "$tmp" "$jar"
note "tla2tools.jar fetched and verified: ${jar#"$repo_root/"}"
