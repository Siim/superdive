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
    dependencies: [
        // Native Apple Silicon local VLM inference (Qwen3-VL, Gemma 4, UI-TARS/Qwen2.5-VL, FastVLM) — macOS only.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", from: "3.33.0", traits: []),
        .package(url: "https://github.com/huggingface/swift-huggingface", from: "1.0.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        // On-device streaming speech recognition (Zipformer transducer models — Kroko, TalTech ET/EN, Vosk).
        .package(url: "https://github.com/k2-fsa/sherpa-onnx", exact: "1.13.7"),
        // Automatic updates. scripts/bundle.sh embeds and signs Sparkle.framework.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        // Domain, Pilot engine, Jev client, Brain harnesses, Scribe codec. No AppKit or external deps.
        .target(name: "SuperdiveCore", swiftSettings: strict),
        // macOS adapters: ScreenCaptureKit eyes, Vision OCR, local MLX vision, Accessibility, CGEvent hands, takeover, microphone, Scribe socket, Keychain.
        .target(
            name: "SuperdiveMac",
            dependencies: [
                "SuperdiveCore",
                .product(name: "MLXVLM", package: "mlx-swift-lm", condition: .when(platforms: [.macOS])),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm", condition: .when(platforms: [.macOS])),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm", condition: .when(platforms: [.macOS])),
                .product(name: "HuggingFace", package: "swift-huggingface", condition: .when(platforms: [.macOS])),
                .product(name: "Tokenizers", package: "swift-transformers", condition: .when(platforms: [.macOS])),
                .product(name: "sherpa-onnx", package: "sherpa-onnx", condition: .when(platforms: [.macOS])),
            ],
            swiftSettings: strict
        ),
        // Menu bar app: HUD, overlay, settings, onboarding.
        .executableTarget(
            name: "Superdive",
            dependencies: ["SuperdiveCore", "SuperdiveMac", .product(name: "Sparkle", package: "Sparkle")],
            // The icon source is rendered into AppIcon.icns by scripts/bundle.sh, not loaded at runtime.
            exclude: ["Info.plist", "Superdive.entitlements", "Resources/AppIcon.svg"],
            swiftSettings: strict,
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                           "-Xlinker", "Sources/Superdive/Info.plist",
                                           "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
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
