// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "Skyclone",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Skyclone", targets: ["Skyclone"]),
        .executable(name: "skyclone-cli", targets: ["skyclone-cli"]),
    ],
    targets: [
        // Domain, Pilot engine, Jev client, Brain harnesses, Scribe codec. No AppKit.
        .target(name: "SkycloneCore", swiftSettings: strict),
        // macOS adapters: ScreenCaptureKit eyes, Accessibility, CGEvent hands, takeover, microphone, Scribe socket, Keychain.
        .target(name: "SkycloneMac", dependencies: ["SkycloneCore"], swiftSettings: strict),
        // Menu bar app: HUD, overlay, settings, onboarding.
        .executableTarget(
            name: "Skyclone", dependencies: ["SkycloneCore", "SkycloneMac"],
            // The icon source is rendered into AppIcon.icns by scripts/bundle.sh, not loaded at runtime.
            exclude: ["Info.plist", "Resources/AppIcon.svg"],
            swiftSettings: strict,
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                           "-Xlinker", "Sources/Skyclone/Info.plist"])]
        ),
        // Headless runner over the same Pilot: run, point, listen, bench.
        .executableTarget(name: "skyclone-cli", dependencies: ["SkycloneCore", "SkycloneMac"], swiftSettings: strict),
        .testTarget(name: "SkycloneCoreTests", dependencies: ["SkycloneCore"], swiftSettings: strict),
        .testTarget(name: "SkycloneMacTests", dependencies: ["SkycloneMac", "SkycloneCore"], swiftSettings: strict),
    ]
)
