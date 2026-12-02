#!/bin/bash
set -eu
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
root="$(cd "$PROJECT_DIR/../../.." && pwd)"
profile=debug
if [[ "$CONFIGURATION" != Debug ]]; then profile=release; fi
args=(build --locked -p rd-host -p rd-viewer -p rd-seamless)
if [[ "$profile" == release ]]; then args+=(--release); fi
cd "$root"
cargo "${args[@]}"
dest="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
mkdir -p "$dest"
for node in rd-viewer rd-host rd-seamless-window; do
  install -m 755 "${CARGO_TARGET_DIR:-$root/target}/$profile/$node" "$dest/$node"
done
swift_flags=(-parse-as-library)
if [[ "$profile" == release ]]; then swift_flags+=(-O); fi
xcrun swiftc "${swift_flags[@]}" -target "$(uname -m)-apple-macos13.0" crates/media/macos/Capture.swift -o "$dest/rd-screen-helper"
for helper in "$dest"/rd-{viewer,host}; do
  /usr/bin/codesign --entitlements "$PROJECT_DIR/Runner/AudioNode.entitlements" --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$helper"
done
for helper in "$dest"/rd-{screen-helper,seamless-window}; do
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$helper"
done
