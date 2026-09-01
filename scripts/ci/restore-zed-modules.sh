#!/usr/bin/env bash
# Restore the exact zed-pkg dependency graph before Dart/Flutter resolution.
#
# This script deliberately downloads one pinned zed-cli release, verifies the
# published archive against a repository-reviewed SHA-256 digest, validates the
# committed manifest/lock pair offline, and then performs a frozen install.
# It never changes .zpkg.toml or .zpkg.lock and never uses a mutable installer.
set -euo pipefail

readonly ZED_VERSION="v0.2.3"
readonly OS_NAME="$(uname -s)"
readonly ARCH_NAME="$(uname -m)"

case "${OS_NAME}:${ARCH_NAME}" in
  Linux:x86_64|Linux:amd64)
    target="x86_64-unknown-linux-musl"
    expected_sha256="53e4eb29bd0c7622621cb8f369e4a5bbe3fb79b4ed71bd442b7077ec7d24a2bf"
    ;;
  Linux:aarch64|Linux:arm64)
    target="aarch64-unknown-linux-musl"
    expected_sha256="67d3363b31c478d7ecde5927c085b9fe6bde0a56434e7fe0ed554d18566e633c"
    ;;
  Darwin:x86_64|Darwin:amd64)
    target="x86_64-apple-darwin"
    expected_sha256="618d2739b252aab84877b280759f70b2d0352eb7d2c4a9e91a37baa152f48ad7"
    ;;
  Darwin:aarch64|Darwin:arm64)
    target="aarch64-apple-darwin"
    expected_sha256="46052288d8a5ca178e7f942aeb03197022416ce13c3ac4ebd0fea66963977e62"
    ;;
  *)
    printf 'error: unsupported zed-pkg CI platform: %s %s\n' "$OS_NAME" "$ARCH_NAME" >&2
    exit 2
    ;;
esac

readonly asset="zed-${target}.tar.gz"
readonly download_url="https://github.com/zed-pkg/zed-cli/releases/download/${ZED_VERSION}/${asset}"
readonly work_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sonus-auris-zed-${ZED_VERSION#v}-${target}"
readonly archive_path="${work_root}/${asset}"
readonly zed_bin="${work_root}/zed"

mkdir -p "$work_root"
curl --fail --location --silent --show-error \
  --proto '=https' --tlsv1.2 \
  --output "$archive_path" \
  "$download_url"

if command -v sha256sum >/dev/null 2>&1; then
  printf '%s  %s\n' "$expected_sha256" "$archive_path" | sha256sum --check --status
else
  actual_sha256="$(shasum -a 256 "$archive_path" | awk '{print $1}')"
  if [[ "$actual_sha256" != "$expected_sha256" ]]; then
    printf 'error: zed-cli archive checksum mismatch for %s\n' "$asset" >&2
    exit 3
  fi
fi

tar -xzf "$archive_path" -C "$work_root"
[[ -x "$zed_bin" ]] || chmod 0755 "$zed_bin"
"$zed_bin" --version
"$zed_bin" validate --require-lock
"$zed_bin" install --frozen

readonly dependency_root="zed_modules/oresoftware/next-loggers-dart"
[[ -f "${dependency_root}/pubspec.yaml" ]] || {
  printf 'error: frozen zed-pkg install did not materialize %s\n' "$dependency_root" >&2
  exit 4
}
