#!/bin/bash
set -euo pipefail
if [ "$#" -ne 1 ]; then
    printf 'Usage: %s /absolute/path/Face Refinement Probe.app\n' "$0" >&2
    exit 2
fi
source_dir="$(cd "$(dirname "$0")" && pwd)"
app="$1"
if [[ "$app" != /*.app ]] || [ -e "$app" ] || [ -L "$app" ]; then
    printf 'Choose a new absolute .app path.\n' >&2
    exit 2
fi
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>FaceRefinementProbe</string>
  <key>CFBundleIdentifier</key><string>io.github.timothystewart6.resolve-face-refinement-probe</string>
  <key>CFBundleName</key><string>Face Refinement Probe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSScreenCaptureUsageDescription</key><string>Inspect the Resolve Color window during Face Refinement development.</string>
</dict>
</plist>
PLIST
/usr/libexec/PlistBuddy -c "Add :FaceRefinementSourceRoot string $(dirname "$source_dir")" "$app/Contents/Info.plist"
swiftc -parse-as-library -target "$(uname -m)-apple-macos14.0" \
    "$source_dir/Probe.swift" -o "$app/Contents/MacOS/FaceRefinementProbe"
codesign --sign - "$app"
