#!/usr/bin/env bash
# Builds dist/Freefall.app. macOS only grants mic, speech, accessibility and screen
# recording to a bundled, signed app, so `swift run` alone can't use voice.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
swift build -c "$CONFIG"
APP="dist/Octopod AI.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/Freefall" "$APP/Contents/MacOS/Freefall"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Sign with a stable identity when one exists, so macOS keeps Keychain, microphone and
# screen permissions across rebuilds. Order: $FREEFALL_SIGN_IDENTITY, a Developer ID
# Application certificate, an Apple Development certificate, then ad-hoc.
IDENTITY="${FREEFALL_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 -E '"(Developer ID Application|Apple Development):' | awk '{print $2}' || true)
fi
if [ -n "$IDENTITY" ]; then
  codesign --force --options runtime --timestamp=none --entitlements Resources/Freefall.entitlements --sign "$IDENTITY" "$APP"
  echo "Signed with $(security find-identity -v -p codesigning | grep "$IDENTITY" | sed 's/.*"\(.*\)"/\1/')"
else
  echo "note: ad-hoc signing; macOS will ask for Keychain and permissions again after each rebuild."
  codesign --force --sign - -r='designated => identifier "ai.freefall.app"' "$APP"
fi
echo "Built $APP"
