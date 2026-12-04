#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
app=${1:-"$root/apps/client/build/diagnostics/Kiteclef Window Interaction Check.app"}
if [[ -e "$app" ]]; then
    printf 'Existing diagnostics app retained: %s\n' "$app" >&2
    exit 1
fi
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>WindowCheck</string>
<key>CFBundleIdentifier</key><string>tech.zmns.kiteclef.diagnostics.windowactions</string>
<key>CFBundleName</key><string>Kiteclef Window Interaction Check</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
native="$root/crates/seamless/native/macos"
xcrun clang -fobjc-arc -fblocks -O2 -I"$native" "$root/tests/interop/macos_window_actions.m" "$native/backend.m" \
    -framework Cocoa -framework ApplicationServices -framework ScreenCaptureKit -framework CoreGraphics \
    -framework CoreMedia -framework CoreVideo -o "$app/Contents/MacOS/WindowCheck"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
