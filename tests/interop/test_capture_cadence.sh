#!/bin/bash
# Exercise the production admission logic without starting ScreenCaptureKit or opening a window.
set -euo pipefail
test_dir="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
swift=(xcrun swiftc -target "$(uname -m)-apple-macos13.0")
"${swift[@]}" -parse-as-library -module-name RDCaptureHelper -enable-testing \
  -emit-module -emit-module-path "$scratch/RDCaptureHelper.swiftmodule" -emit-library \
  "$test_dir/../../crates/media/macos/Capture.swift" -o "$scratch/libRDCaptureHelper.dylib"
"${swift[@]}" -I "$scratch" -L "$scratch" -lRDCaptureHelper \
  -Xlinker -rpath -Xlinker "$scratch" "$test_dir/capture_cadence_test.swift" -o "$scratch/check"
"$scratch/check"
