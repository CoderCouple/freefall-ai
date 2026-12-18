// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Freefall",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        // The phone bridge, shared by the Mac app and the iPhone companion (ios/FreefallRemote).
        .library(name: "FFBridge", targets: ["FFBridge"]),
    ],
    targets: [
        // Everything that isn't UI: screen context, the model, voice, hotkey. Kept separate so the
        // phone bridge and background agents (later versions) can reuse it without the overlay.
        .target(
            name: "FreefallCore",
            path: "Sources/FreefallCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "Freefall",
            dependencies: ["FreefallCore", "FFBridge"],
            path: "Sources/Freefall"
        ),
        // Phone bridge: wire protocol, pairing, encrypted session, Network.framework transport.
        // Foundation, CryptoKit, Network and Security only, so it builds for macOS and iOS.
        .target(
            name: "FFBridge",
            path: "Sources/FFBridge"
        ),
        // A stand-in Mac for developing the iPhone app: `swift run FFBridgeDemo`.
        .executableTarget(
            name: "FFBridgeDemo",
            dependencies: ["FFBridge"],
            path: "Sources/FFBridgeDemo"
        ),
        // Bridge tests as a binary (Command Line Tools have no XCTest): .build/debug/FFBridgeTests
        .executableTarget(
            name: "FFBridgeTests",
            dependencies: ["FFBridge"],
            path: "Tests/FFBridgeTests"
        ),
    ]
)
