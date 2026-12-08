#!/usr/bin/env bash
set -euo pipefail

# macOS TCC permissions are tied to the app's designated code requirement.
# Ad-hoc signatures change on each build and cause screen/accessibility grants
# to be forgotten. Keep the signing identity stable across updates.
if [[ -z "${KITECLF_MACOS_SIGNING_IDENTITY:-}" ]]; then
  echo "Set KITECLF_MACOS_SIGNING_IDENTITY to a stable Apple Development or Developer ID Application identity." >&2
  exit 2
fi

export FLUTTER_XCODE_CODE_SIGN_IDENTITY="$KITECLF_MACOS_SIGNING_IDENTITY"
export FLUTTER_XCODE_CODE_SIGN_STYLE=Manual
export FLUTTER_XCODE_CODE_SIGNING_ALLOWED=YES
export FLUTTER_XCODE_CODE_SIGNING_REQUIRED=YES
if [[ -n "${KITECLF_MACOS_TEAM_ID:-}" ]]; then
  export FLUTTER_XCODE_DEVELOPMENT_TEAM="$KITECLF_MACOS_TEAM_ID"
fi

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root/apps/client"
flutter build macos --release

app="$repo_root/apps/client/build/macos/Build/Products/Release/remote_desktop.app"
if [[ ! -d "$app" ]]; then
  echo "Expected release bundle was not produced: $app" >&2
  exit 1
fi
/usr/bin/codesign --verify --deep --strict "$app"
echo "Signed and verified: $app"
