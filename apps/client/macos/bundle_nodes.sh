#!/bin/bash
set -euo pipefail
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
root="$(cd "$PROJECT_DIR/../../.." && pwd)"
profile=debug
if [[ "$CONFIGURATION" != Debug ]]; then profile=release; fi
args=(build --locked -p rd-host -p rd-viewer -p rd-seamless)
swift_flags=(-parse-as-library)
if [[ "$profile" == release ]]; then args+=(--release); swift_flags+=(-O); fi
cd "$root"
dest="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
slices="$DERIVED_FILE_DIR/kiteclef-helpers"
resources="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Resources"
mkdir -p "$dest" "$slices" "$resources"
install -m 644 "$PROJECT_DIR/ThirdParty/usbipd-mac/LICENSE" \
  "$resources/usbipd-mac-LICENSE"
native="$(uname -m)"
archs=(${ARCHS:-$native})
for arch in "${archs[@]}"; do
  case "$arch" in
    arm64) triple=aarch64-apple-darwin ;;
    x86_64) triple=x86_64-apple-darwin ;;
    *) echo "Unsupported helper architecture: $arch" >&2; exit 1 ;;
  esac
  slice="$slices/$arch"
  mkdir -p "$slice"
  target_dir="${CARGO_TARGET_DIR:-$root/target}"
  if [[ "$arch" == "$native" ]]; then
    cargo "${args[@]}"
  else
    CMAKE_POLICY_VERSION_MINIMUM="${CMAKE_POLICY_VERSION_MINIMUM:-3.5}" OPUS_NO_PKG=1 OPUS_STATIC=1 cargo "${args[@]}" --target "$triple"
    target_dir="$target_dir/$triple"
  fi
  for node in rd-viewer rd-host rd-seamless-window; do
    install -m 755 "$target_dir/$profile/$node" "$slice/$node"
  done
  xcrun clang -fobjc-arc -Wall -Wextra -Werror -target "$arch-apple-macos13.0" -framework Foundation -framework CoreGraphics -framework ColorSync crates/media/macos/MirrorDisplay.m -o "$slice/rd-mirror-helper"
  xcrun swiftc "${swift_flags[@]}" -target "$arch-apple-macos13.0" crates/media/macos/Capture.swift -o "$slice/rd-screen-helper"
  swift build --package-path "$PROJECT_DIR/ThirdParty/usbipd-mac" --target USBIPDCLI --configuration release --triple "$arch-apple-macos12.0" --scratch-path "$DERIVED_FILE_DIR/usbipd-$arch"
  install -m 755 "$DERIVED_FILE_DIR/usbipd-$arch/out/Products/Release/usbipd" "$slice/usbipd"
done
for helper in rd-viewer rd-host rd-screen-helper rd-mirror-helper rd-seamless-window usbipd; do
  inputs=()
  for arch in "${archs[@]}"; do inputs+=("$slices/$arch/$helper"); done
  if [[ ${#inputs[@]} == 1 ]]; then
    install -m 755 "${inputs[0]}" "$dest/$helper"
  else
    xcrun lipo -create "${inputs[@]}" -output "$dest/$helper"
  fi
  for arch in "${archs[@]}"; do xcrun lipo "$dest/$helper" -verify_arch "$arch"; done
  entitlements=()
  case "$helper" in
    rd-viewer|rd-host) entitlements=(--entitlements "$PROJECT_DIR/Runner/AudioNode.entitlements");;
  esac
  /usr/bin/codesign ${entitlements[@]+"${entitlements[@]}"} --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$dest/$helper"
done
