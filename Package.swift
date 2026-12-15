// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "Superdive",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Superdive", targets: ["Superdive"]),
        .executable(name: "superdive-cli", targets: ["superdive-cli"]),
    ],
    targets: [
        // Domain, Pilot engine, Jev client, Brain harnesses, Scribe codec. No AppKit.
        .target(name: "SuperdiveCore", swiftSettings: strict),
        // macOS adapters: ScreenCaptureKit eyes, Accessibility, CGEvent hands, takeover, microphone, Scribe socket, Keychain.
        .target(name: "SuperdiveMac", dependencies: ["SuperdiveCore"], swiftSettings: strict),
        // Menu bar app: HUD, overlay, settings, onboarding.
        .executableTarget(
            name: "Superdive", dependencies: ["SuperdiveCore", "SuperdiveMac"],
            // The icon source is rendered into AppIcon.icns by scripts/bundle.sh, not loaded at runtime.
            exclude: ["Info.plist", "Superdive.entitlements", "Resources/AppIcon.svg"],
            swiftSettings: strict,
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                           "-Xlinker", "Sources/Superdive/Info.plist"])]
        ),
        // Headless runner over the same Pilot: run, point, listen, bench.
        .executableTarget(name: "superdive-cli", dependencies: ["SuperdiveCore", "SuperdiveMac"], swiftSettings: strict),
        .testTarget(name: "SuperdiveCoreTests", dependencies: ["SuperdiveCore"], swiftSettings: strict),
        // Also the CLI's terminal pieces (`@testable import superdive_cli`).
        .testTarget(name: "SuperdiveMacTests", dependencies: ["SuperdiveMac", "SuperdiveCore", "superdive-cli"],
                    swiftSettings: strict),
    ]
)
