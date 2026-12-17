#!/usr/bin/env bash
# Builds dist/Freefall.app. macOS only grants mic, speech, accessibility and screen
# recording to a bundled, signed app, so `swift run` alone can't use voice.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
swift build -c "$CONFIG"
APP=dist/Freefall.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/Freefall" "$APP/Contents/MacOS/Freefall"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Ad-hoc signature pinned to the bundle id. Permissions may need re-granting after rebuilds
# until a stable signing identity is set up.
codesign --force --sign - -r='designated => identifier "ai.freefall.app"' "$APP"
echo "Built $APP"
