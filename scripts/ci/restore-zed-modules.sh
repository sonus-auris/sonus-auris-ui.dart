#!/usr/bin/env bash
# Restore the exact zed-pkg dependency graph before Dart/Flutter resolution.
#
# Downloads one pinned zed-cli release, verifies its repository-reviewed
# SHA-256 digest, validates the committed manifest/lock pair offline, and then
# performs a frozen install. It never rewrites .zpkg.toml or .zpkg.lock.
set -euo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly REPOSITORY_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd -P)"
cd "$REPOSITORY_ROOT"

readonly ZED_VERSION="v0.2.3"
readonly OS_NAME="$(uname -s)"
readonly ARCH_NAME="$(uname -m)"

archive_kind="tar.gz"
zed_executable="zed"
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
  MINGW*:x86_64|MSYS*:x86_64|CYGWIN*:x86_64)
    target="x86_64-pc-windows-msvc"
    archive_kind="zip"
    zed_executable="zed.exe"
    expected_sha256="889da2b47d8109dc6c7bc7ba7233d696356679b9fa928926636c4cb7cf243981"
    ;;
  *)
    printf 'error: unsupported zed-pkg CI platform: %s %s\n' "$OS_NAME" "$ARCH_NAME" >&2
    exit 2
    ;;
esac

if [[ "$archive_kind" == "zip" ]]; then
  asset="zed-${target}.zip"
else
  asset="zed-${target}.tar.gz"
fi

temp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
if [[ "$OS_NAME" == MINGW* || "$OS_NAME" == MSYS* || "$OS_NAME" == CYGWIN* ]]; then
  command -v cygpath >/dev/null 2>&1 || {
    printf 'error: cygpath is required for the Windows Git Bash restore\n' >&2
    exit 2
  }
  temp_root="$(cygpath -u "$temp_root")"
fi

readonly download_url="https://github.com/zed-pkg/zed-cli/releases/download/${ZED_VERSION}/${asset}"
readonly work_root="${temp_root}/sonus-auris-zed-${ZED_VERSION#v}-${target}"
readonly archive_path="${work_root}/${asset}"
readonly zed_bin="${work_root}/${zed_executable}"

mkdir -p "$work_root"
curl --fail --location --silent --show-error \
  --proto '=https' --tlsv1.2 \
  --retry 4 --retry-all-errors --retry-delay 2 \
  --output "$archive_path" \
  "$download_url"

if command -v sha256sum >/dev/null 2>&1; then
  actual_sha256="$(sha256sum "$archive_path" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  actual_sha256="$(shasum -a 256 "$archive_path" | awk '{print $1}')"
else
  printf 'error: no SHA-256 utility is available\n' >&2
  exit 2
fi
[[ "$actual_sha256" == "$expected_sha256" ]] || {
  printf 'error: zed-cli archive checksum mismatch for %s\n' "$asset" >&2
  exit 3
}

if [[ "$archive_kind" == "zip" ]]; then
  command -v unzip >/dev/null 2>&1 || {
    printf 'error: unzip is required to extract %s\n' "$asset" >&2
    exit 2
  }
  unzip -q -o "$archive_path" -d "$work_root"
else
  tar -xzf "$archive_path" -C "$work_root"
fi
[[ -x "$zed_bin" ]] || chmod 0755 "$zed_bin"
"$zed_bin" --version
"$zed_bin" validate --require-lock

# Registry gateways may briefly return 5xx responses when many matrix jobs
# begin together. Keep the install frozen and bounded, but retry transient
# failures with increasing delay and small per-process jitter.
install_succeeded=false
for attempt in 1 2 3 4 5; do
  if "$zed_bin" install --frozen; then
    install_succeeded=true
    break
  fi
  if [[ "$attempt" -lt 5 ]]; then
    delay_seconds=$((attempt * 5 + RANDOM % 5))
    printf 'zed frozen install attempt %d failed; retrying in %d seconds\n' \
      "$attempt" "$delay_seconds" >&2
    sleep "$delay_seconds"
  fi
done
[[ "$install_succeeded" == "true" ]] || {
  printf 'error: zed frozen install failed after 5 bounded attempts\n' >&2
  exit 5
}

readonly dependency_root="zed_modules/oresoftware/next-loggers-dart"
[[ -f "${dependency_root}/pubspec.yaml" ]] || {
  printf 'error: frozen zed-pkg install did not materialize %s\n' "$dependency_root" >&2
  exit 4
}
