#!/usr/bin/env bash
# One-time Freefall → Octopod AI pass over the files in Resources/ and the iOS Info.plist:
# names, permission prompts and the app icon. Bundle IDs and the executable name stay the
# same so permissions, Keychain keys and memory carry over. Then rebuilds and opens the app.
set -euo pipefail
cd "$(dirname "$0")/.."

rename_plist() {   # file, display name
  local f="$1" name="$2"
  [ -f "$f" ] || { echo "skip: $f not found"; return; }
  plutil -replace CFBundleName -string "$name" "$f"
  plutil -replace CFBundleDisplayName -string "$name" "$f"
  for key in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription NSLocalNetworkUsageDescription \
             NSCameraUsageDescription NSAppleEventsUsageDescription NSScreenCaptureUsageDescription; do
    if v=$(plutil -extract "$key" raw -o - "$f" 2>/dev/null); then
      plutil -replace "$key" -string "${v//Freefall/Octopod}" "$f"
    fi
  done
  echo "Renamed $f → $name"
}

rename_plist Resources/Info.plist "Octopod AI"
rename_plist ios/FreefallRemote/Info.plist "Octopod Remote"

swiftc -parse-as-library scripts/make-icon.swift Sources/Freefall/Octopus.swift -o .build/make-icon
.build/make-icon Resources/AppIcon.iconset
iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
rm -rf Resources/AppIcon.iconset

pkill -x Freefall 2>/dev/null || true
./scripts/build-app.sh
rm -rf dist/Freefall.app
open "dist/Octopod AI.app"
