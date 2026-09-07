#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source_file="$repo_root/ios/Runner/AppDelegate.swift"
test_file="$repo_root/tests/swift/on_device_speech_audio_test_main.swift"
begin_marker='// BEGIN SONUS_ON_DEVICE_SPEECH_AUDIO'
end_marker='// END SONUS_ON_DEVICE_SPEECH_AUDIO'

command -v swiftc >/dev/null 2>&1 || {
  echo 'swiftc is required to test the iOS on-device speech audio policy.' >&2
  exit 1
}

test -f "$source_file"
test -f "$test_file"

begin_count="$(grep -Fxc "$begin_marker" "$source_file" || true)"
end_count="$(grep -Fxc "$end_marker" "$source_file" || true)"
if [[ "$begin_count" != 1 || "$end_count" != 1 ]]; then
  echo "Expected exactly one Foundation-only policy region; got begin=$begin_count end=$end_count." >&2
  exit 1
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
helper="$tmpdir/on_device_speech_audio.swift"
binary="$tmpdir/on_device_speech_audio_test"

{
  printf 'import Foundation\n\n'
  awk -v begin="$begin_marker" -v end="$end_marker" '
    $0 == begin { inside = 1; next }
    $0 == end { inside = 0 }
    inside { print }
  ' "$source_file"
} > "$helper"

grep -Fq 'enum OnDeviceSpeechAudio' "$helper"
grep -Fq 'maximumClipSeconds = 60' "$helper"

swiftc \
  -warnings-as-errors \
  "$helper" \
  "$test_file" \
  -o "$binary"
"$binary"
