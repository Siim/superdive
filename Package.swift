// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "Superdive",
    platforms: [.macOS(.v26), .iOS("18.4")],
    products: [
        .library(name: "SuperdiveCore", targets: ["SuperdiveCore"]),
        .executable(name: "Superdive", targets: ["Superdive"]),
        .executable(name: "superdive-cli", targets: ["superdive-cli"]),
        .executable(name: "BackgroundFixture", targets: ["BackgroundFixture"]),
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
        // Headless runner over the same Pilot: run, point, listen, bench, bgcheck, eval.
        .executableTarget(name: "superdive-cli", dependencies: ["SuperdiveCore", "SuperdiveMac"], swiftSettings: strict),
        // The measuring stick for background mode (`superdive bgcheck`): a tiny AppKit app that is only ever launched
        // without activation, and logs what reaches it. Wrapped into BackgroundFixture.app by bgcheck or bundle.sh.
        .executableTarget(
            name: "BackgroundFixture", exclude: ["Info.plist"], swiftSettings: strict,
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                           "-Xlinker", "Sources/BackgroundFixture/Info.plist"])]
        ),
        .testTarget(name: "SuperdiveCoreTests", dependencies: ["SuperdiveCore"], swiftSettings: strict),
        // Also the CLI's terminal pieces (`@testable import superdive_cli`).
        .testTarget(name: "SuperdiveMacTests", dependencies: ["SuperdiveMac", "SuperdiveCore", "superdive-cli"],
                    swiftSettings: strict),
    ]
)
