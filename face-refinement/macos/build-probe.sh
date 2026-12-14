#!/bin/bash
set -euo pipefail
if [ "$#" -ne 1 ]; then
    printf 'Usage: %s /absolute/path/Face Refinement Probe.app\n' "$0" >&2
    exit 2
fi
source_dir="$(cd "$(dirname "$0")" && pwd)"
app="$1"
identity="${FACE_REFINEMENT_SIGNING_IDENTITY:-}"
build_number="${FACE_REFINEMENT_BUILD_NUMBER:-1}"
if [ -z "$identity" ] || [ "$identity" = '-' ]; then
    printf 'Set FACE_REFINEMENT_SIGNING_IDENTITY to a persistent code-signing identity from your Keychain.\n' >&2
    exit 2
fi
if [[ ! "$build_number" =~ ^[1-9][0-9]*$ ]]; then
    printf 'Set FACE_REFINEMENT_BUILD_NUMBER to a positive integer.\n' >&2
    exit 2
fi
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
  <key>CFBundleIdentifier</key><string>io.github.timothystewart6.resolve-face-refinement-probe.signed</string>
  <key>CFBundleName</key><string>Batch Face Refinement</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSScreenCaptureUsageDescription</key><string>Find Face Refinement controls and verify face detection in the Resolve Color window.</string>
</dict>
</plist>
PLIST
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $build_number" "$app/Contents/Info.plist"
engine="$app/Contents/Resources/Engine"
mkdir -p "$engine/macos"
cp "$source_dir/../Face Refinement Worklist.lua" "$engine/"
for file in batch-bridge.lua locate-ui.py run-batch.py run_lab.py verify-track.py; do
    cp "$source_dir/$file" "$engine/macos/"
done
if [ -n "${FACE_REFINEMENT_LAB_GLYPH:-}" ]; then
    mkdir -p "$app/Contents/Resources"
    cp "$FACE_REFINEMENT_LAB_GLYPH" "$app/Contents/Resources/TrackGlyph.json"
fi
swiftc -parse-as-library -target "$(uname -m)-apple-macos14.0" \
    "$source_dir/Probe.swift" "$source_dir/BatchView.swift" -o "$app/Contents/MacOS/FaceRefinementProbe"
codesign --sign "$identity" "$app"
codesign --verify --strict "$app"
