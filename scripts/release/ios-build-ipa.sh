#!/usr/bin/env bash
# Build a signed App Store **IPA**. macOS + Xcode only.
#
# Output: build/ios/ipa/*.ipa
# Requires: a Distribution cert + App Store provisioning profile for
# com.ores.audioDashcam, and DEVELOPMENT_TEAM set in the environment.
#
# Signing inputs (see docs/mobile-ci.md):
#   DEVELOPMENT_TEAM               required; 10-char Apple Team ID
#   IOS_BUNDLE_ID                  optional; defaults to com.ores.audioDashcam
#   IOS_PROVISIONING_PROFILE_NAME  optional; the profile's *name*, forces a
#                                  deterministic manual-signed export
#   SIGNING_PROFILE_PATH           optional; path to the installed
#                                  .mobileprovision, used to read that name
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

[[ "$(uname)" == "Darwin" ]] || { echo "iOS builds require macOS + Xcode." >&2; exit 1; }
command -v xcodebuild >/dev/null || { echo "Xcode (xcodebuild) not found." >&2; exit 1; }

export_opts_template="ios/ExportOptions.plist"
[[ -f "$export_opts_template" ]] || { echo "Missing $export_opts_template" >&2; exit 1; }
: "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to the Apple Developer Team ID used for com.ores.audioDashcam}"
[[ "$DEVELOPMENT_TEAM" =~ ^[A-Z0-9]{10}$ ]] || {
  echo "DEVELOPMENT_TEAM must be a 10-character Apple Team ID (for example ABCDE12345)." >&2
  exit 1
}

bundle_id="${IOS_BUNDLE_ID:-com.ores.audioDashcam}"

# DEVELOPMENT_TEAM is not in project.pbxproj (a team id is per-account, not
# per-repo). Publish it to the Xcode build through the optional, gitignored
# xcconfig that ios/Flutter/{Debug,Release}.xcconfig include, so the archive step
# signs with the intended team whether it runs here or from Xcode.
(umask 077; printf 'DEVELOPMENT_TEAM=%s\n' "$DEVELOPMENT_TEAM" > ios/Flutter/Signing.xcconfig)

# Resolve the provisioning profile NAME so the export can use manual signing.
# Automatic signing at export time asks the developer portal for a profile;
# a headless runner has no way to answer that (there is no
# -allowProvisioningUpdates here and no interactive session), which is how an
# export silently becomes non-reproducible. Prefer an explicit override, else
# read the name out of the profile the workflow already installed.
profile_name="${IOS_PROVISIONING_PROFILE_NAME:-}"
if [[ -z "$profile_name" && -n "${SIGNING_PROFILE_PATH:-}" && -f "${SIGNING_PROFILE_PATH}" ]]; then
  profile_name="$(
    security cms -D -i "$SIGNING_PROFILE_PATH" 2>/dev/null |
      plutil -extract Name raw -o - - 2>/dev/null || true
  )"
fi
case "$profile_name" in
  *'"'*|*'\'*)
    echo "Provisioning profile name contains a quote or backslash: refusing to build a plist from it." >&2
    exit 1
    ;;
esac

# Deliberately not under build/ios/, which `flutter build ipa` owns and rewrites.
export_opts="build/ios-export/ExportOptions.generated.plist"
mkdir -p "$(dirname "$export_opts")"
cp "$export_opts_template" "$export_opts"
plutil -replace teamID -string "$DEVELOPMENT_TEAM" "$export_opts"
if [[ -n "$profile_name" ]]; then
  plutil -replace signingStyle -string manual "$export_opts"
  plutil -replace signingCertificate -string "Apple Distribution" "$export_opts"
  plutil -replace provisioningProfiles -json \
    "{\"${bundle_id}\": \"${profile_name}\"}" "$export_opts"
  echo "Export: manual signing, team $DEVELOPMENT_TEAM, profile '$profile_name' for $bundle_id."
else
  if [[ -n "${CI:-}" ]]; then
    echo "Refusing a headless export with automatic signing: no provisioning profile name." >&2
    echo "Set IOS_PROVISIONING_PROFILE_NAME, or SIGNING_PROFILE_PATH to the installed" >&2
    echo ".mobileprovision (.github/workflows/ios-build.yml already exports it)." >&2
    exit 1
  fi
  echo "Export: automatic signing, team $DEVELOPMENT_TEAM (no profile name resolved)."
  echo "  Set IOS_PROVISIONING_PROFILE_NAME for a deterministic, portal-free export."
fi

missing_config=()
for name in SONUS_BACKEND_BASE_URL SONUS_SUPABASE_URL SONUS_SUPABASE_ANON_KEY; do
  [[ -n "${!name:-}" ]] || missing_config+=("$name")
done
if (( ${#missing_config[@]} > 0 )); then
  echo "Missing production release config: ${missing_config[*]}" >&2
  echo "A store IPA must never expose developer project fields or a broken deletion path." >&2
  exit 1
fi

build_args=()
if [[ -n "${SONUS_BUILD_NAME:-}" ]]; then
  [[ "$SONUS_BUILD_NAME" =~ ^[0-9]+\.[0-9]+\.[0-9]+([+-][A-Za-z0-9.-]+)?$ ]] || {
    echo "SONUS_BUILD_NAME must be SemVer-like (for example 1.2.3)." >&2
    exit 1
  }
  build_args+=(--build-name="$SONUS_BUILD_NAME")
fi
if [[ -n "${SONUS_BUILD_NUMBER:-}" ]]; then
  [[ "$SONUS_BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || {
    echo "SONUS_BUILD_NUMBER must be a positive integer." >&2
    exit 1
  }
  build_args+=(--build-number="$SONUS_BUILD_NUMBER")
fi

echo "Flutter: $(flutter --version | head -1)"
flutter pub get
( cd ios && pod install )

dart_define_args=()
for name in SONUS_BACKEND_BASE_URL SONUS_SUPABASE_URL SONUS_SUPABASE_ANON_KEY; do
  value="${!name:-}"
  [[ -n "$value" ]] && dart_define_args+=(--dart-define="$name=$value")
done

flutter build ipa \
  --release \
  --obfuscate \
  --split-debug-info=build/symbols \
  --export-options-plist="$export_opts" \
  "${build_args[@]}" \
  "${dart_define_args[@]}"

echo
echo "Built IPA(s):"; ls -la build/ios/ipa/*.ipa 2>/dev/null || echo "  (none — check signing/profile errors above)"
echo
echo "Publish through .github/workflows/ios-build.yml or validate manually with xcrun altool."
