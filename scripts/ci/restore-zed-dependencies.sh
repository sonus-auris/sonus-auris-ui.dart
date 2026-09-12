#!/usr/bin/env bash
# Materialize the repository's integrity-pinned Zed packages on a clean runner.
# The CLI binary is itself pinned by version and SHA-256; `--frozen` then makes
# .zpkg.lock authoritative and refuses dependency or artifact drift.

set -euo pipefail

zed_version='0.2.3'
platform="$(uname -s)"
machine="$(uname -m)"

case "$platform/$machine" in
  Darwin/arm64 | Darwin/aarch64)
    asset='zed-aarch64-apple-darwin.tar.gz'
    expected_sha256='46052288d8a5ca178e7f942aeb03197022416ce13c3ac4ebd0fea66963977e62'
    ;;
  Darwin/x86_64)
    asset='zed-x86_64-apple-darwin.tar.gz'
    expected_sha256='618d2739b252aab84877b280759f70b2d0352eb7d2c4a9e91a37baa152f48ad7'
    ;;
  Linux/arm64 | Linux/aarch64)
    asset='zed-aarch64-unknown-linux-gnu.tar.gz'
    expected_sha256='0c18a5f9b14347eef5bcd10d1842d91472d944d204ecb566c0fbbf96c9c45f71'
    ;;
  Linux/x86_64)
    asset='zed-x86_64-unknown-linux-gnu.tar.gz'
    expected_sha256='b8f81a8e4943cbaeb47153386819a911dcf02666a8709c5bd013e4f35b1ba1b9'
    ;;
  *)
    printf 'Unsupported Zed runner platform: %s/%s\n' "$platform" "$machine" >&2
    exit 1
    ;;
esac

for command_name in curl openssl tar; do
  command -v "$command_name" >/dev/null || {
    printf 'Required command is unavailable: %s\n' "$command_name" >&2
    exit 1
  }
done

zed_restore_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sonus-zed.XXXXXX")"
archive="$zed_restore_dir/$asset"
release_url="https://github.com/zed-pkg/zed-cli/releases/download/v${zed_version}/${asset}"

curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
  --retry 4 --retry-all-errors --retry-delay 2 \
  --output "$archive" "$release_url"

actual_sha256="$(openssl dgst -sha256 "$archive" | awk '{print $NF}')"
if [[ "$actual_sha256" != "$expected_sha256" ]]; then
  printf 'Zed CLI digest mismatch: expected %s, got %s\n' \
    "$expected_sha256" "$actual_sha256" >&2
  exit 1
fi

tar -xzf "$archive" -C "$zed_restore_dir"
zed_bin="$zed_restore_dir/zed"
[[ -x "$zed_bin" ]] || {
  printf 'Verified Zed archive did not contain an executable zed binary.\n' >&2
  exit 1
}

[[ "$("$zed_bin" --version)" == "zed $zed_version" ]] || {
  printf 'Verified Zed binary reported an unexpected version.\n' >&2
  exit 1
}

"$zed_bin" install --frozen
test -f zed_modules/oresoftware/next-loggers-dart/pubspec.yaml || {
  printf 'Frozen Zed restore did not materialize next-loggers-dart.\n' >&2
  exit 1
}
