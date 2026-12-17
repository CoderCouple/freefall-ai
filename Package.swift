// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Freefall",
    platforms: [.macOS(.v14)],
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
            dependencies: ["FreefallCore"],
            path: "Sources/Freefall"
        ),
    ]
)
