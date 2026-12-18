# Freefall Remote (iPhone)

A SwiftUI companion app for iOS 17 and later. Pair it with your Mac, watch what Freefall is doing, ask by voice or text, approve or deny risky actions, press Stop, and ask for a screen snapshot. The protocol, crypto and safety model are described in [docs/BRIDGE.md](../docs/BRIDGE.md). All networking and crypto logic lives in the `FFBridge` Swift package target. This folder holds only the UI.

## Open in Xcode

Requirements: Xcode 15 or later (tested with Xcode 26.0.1) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
cd ios
xcodegen                      # writes FreefallRemote.xcodeproj (git-ignored)
open FreefallRemote.xcodeproj
```

1. Select the **FreefallRemote** target, open **Signing & Capabilities**, and choose your Team. The bundle id is `dev.freefall.remote`; change it if it is already taken.
2. Pick an iPhone or a simulator and press Run.

Command-line build for the simulator:

```bash
xcodebuild -project FreefallRemote.xcodeproj -scheme FreefallRemote \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath build/DerivedData build
```

Build with signing enabled, even for the simulator (the default ad-hoc "Sign to Run Locally" is enough). With `CODE_SIGNING_ALLOWED=NO` the Keychain refuses to store the app's key and pairing fails.

## Try it without the Mac app

The Mac side of the bridge is not wired into Freefall yet. Use the demo instead:

```bash
swift run FFBridgeDemo --host 127.0.0.1     # from the repo root; prints PAIR_URL freefall://pair?...
```

- **Simulator:** it shares the Mac's network. Paste the link into the pairing screen, or for debug builds only run `xcrun simctl launch booted dev.freefall.remote -autoPair '<PAIR_URL>'`, which skips the confirm screen.
- **iPhone:** run the demo without `--host`, on the same Wi-Fi. Turn the link into a QR code (for example `qrencode -t ansiutf8 '<url>'`) and scan it, or AirDrop or paste the link.

## Notes

- Fonts: the app uses Inter and JetBrains Mono when they are bundled and falls back to SF and SF Mono otherwise. To bundle them, add the `.ttf` files to `FreefallRemote/` and list them under `UIAppFonts` in `project.yml`.
- Permissions requested: camera (scanning the QR code), microphone and speech recognition (hold to talk, on-device when supported), local network and Bonjour `_freefall._tcp`. The app also asks for notification permission after pairing.
- Background: iOS suspends the app soon after it leaves the foreground, so approval notifications only fire briefly after you leave the app. See the limitations in BRIDGE.md.
