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
        // Shared types, prompts, the agent's actions and safety policy, settings. No AppKit, no
        // screen access: the policy can't reach the screen even by accident.
        .target(name: "FFKit", path: "Sources/FFKit", linkerSettings: [.linkedFramework("Security")]),
        // Screen capture, the accessibility reader, global hotkeys.
        .target(
            name: "FFPerception", dependencies: ["FFKit"], path: "Sources/FFPerception",
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("ScreenCaptureKit")]
        ),
        // Claude and on-device models, for answers and for Agent mode.
        .target(name: "FFModels", dependencies: ["FFKit"], path: "Sources/FFModels"),
        // Listening and speaking: Apple Speech, Kokoro, ElevenLabs, the system voice.
        .target(
            name: "FFVoice", dependencies: ["FFKit"], path: "Sources/FFVoice",
            linkerSettings: [.linkedFramework("AVFoundation"), .linkedFramework("Speech")]
        ),
        // Searchable conversation history (SQLite FTS5 from macOS).
        .target(name: "FFMemory", dependencies: ["FFKit"], path: "Sources/FFMemory", linkerSettings: [.linkedLibrary("sqlite3")]),
        // The umbrella the app imports.
        .target(name: "FreefallCore", dependencies: ["FFKit", "FFPerception", "FFModels", "FFVoice", "FFMemory"], path: "Sources/FreefallCore"),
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
