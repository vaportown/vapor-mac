// swift-tools-version: 6.2

// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import PackageDescription

var dependencies: [Package.Dependency] = []
var products: [Product] = [
    .library(name: "VaporMacCore", targets: ["VaporMacCore"]),
]
var coreDependencies: [Target.Dependency] = []
var nativeFrameworks: [Target] = []
#if os(macOS)
// SwiftPM caches manifest evaluation without tracking files read by the manifest.
nativeFrameworks = [
    .binaryTarget(name: "CVaporAppCore",
                  url: "https://github.com/vaportown/vapor/releases/download/v0.7.70/VaporAppCore.xcframework.zip",
                  checksum: "2244a0bbdaabe18c3b2d47fd616d80f9db47508ac609e3eeacb570b13688a8a4"),
    // The SDK includes its qualified SQLite engine. A separate system link can claim its symbols first.
    .target(name: "VaporCoreBindings", dependencies: ["CVaporAppCore"])
]
coreDependencies.append("VaporCoreBindings")
#endif
// The known-answer entry of the audio sealer, the only operation that takes a salt, exists
// in debug builds alone: release builds never define this condition.
let audioSealTestSalt: [SwiftSetting] = [.define("AUDIO_SEAL_TEST_SALT", .when(configuration: .debug))]
// Speech lives in its own module so that the speech service's executable links it without the
// rest of VaporMacCore and the Rust core. Its files stay under Sources/VaporMacCore/Speech, and
// VaporMacCore re-exports it.
var targets: [Target] = nativeFrameworks + [
    .target(name: "VaporSpeechCore", path: "Sources/VaporMacCore/Speech", swiftSettings: audioSealTestSalt),
    .target(name: "VaporMacCore", dependencies: coreDependencies + ["VaporSpeechCore"], exclude: ["Speech"]),
    .testTarget(
        name: "VaporMacCoreTests",
        dependencies: ["VaporMacCore"],
        resources: [.copy("Fixtures")]
    ),
    // Pure speech tests run in their own CI step, outside the timed VaporMacCoreTests run.
    .testTarget(name: "VaporMacSpeechTests", dependencies: ["VaporMacCore"]),
    // Pure composer editor tests run in their own CI step, timed against compose_test_ms.
    .testTarget(name: "VaporMacComposeTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")]),
    // Chunked capture's pipeline, recovery, and kill tests, timed in their own CI step.
    .testTarget(name: "VaporMacCaptureTests", dependencies: ["VaporSpeechCore"], resources: [.copy("Fixtures")],
                swiftSettings: audioSealTestSalt),
    // Two hours of stub audio through the capture pipeline, in its own CI job.
    .testTarget(name: "VaporMacCaptureLongRunTests", dependencies: ["VaporSpeechCore"]),
    // The speech service's rules, wire, and secrets, timed in their own CI step.
    .testTarget(name: "VaporMacSpeechServiceTests", dependencies: ["VaporSpeechCore"]),
]

#if os(macOS)
// The phone and browser share one transport without linking either app or the Rust SDK.
products.append(.library(name: "VaporTabLink", targets: ["VaporTabLink"]))
targets.append(.target(name: "VaporTabLink"))
targets.append(.testTarget(name: "VaporTabLinkTests", dependencies: ["VaporTabLink"]))
dependencies.append(.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.6.4"))
dependencies.append(.package(url: "https://github.com/vaportown/vapor-ui", exact: "0.1.13"))
dependencies.append(.package(url: "https://github.com/vaportown/vapor.git", revision: "27a0cb0c72cbba4c08632a9fe9b8fd7d0e65a36c"))
let vaporAgents = Target.Dependency.product(name: "VaporAgents", package: "vapor", condition: .when(platforms: [.macOS]))
dependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "e396cf780c4abf8e395087467c0585d3b0d17f68", traits: []))
dependencies.append(.package(url: "https://github.com/ml-explore/mlx-swift-lm", revision: "d8d2de27f4d5e8b90e28e1759af4489021f4154f"))
dependencies.append(.package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.0")))
dependencies.append(.package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"))
targets.append(.target(name: "ClefHalfPrecision", path: "Vendor/ClefHalfPrecision"))
targets.append(.target(name: "ClefFlash", dependencies: ["ClefHalfPrecision"], path: "Vendor/ClefFlash", exclude: ["UPSTREAM"], resources: [.copy("LICENSE")]))
products.append(.library(name: "VaporML", targets: ["VaporML"]))
products.append(.library(name: "VaporUI", targets: ["VaporUI"]))
// Keep a test host for the shared Apple views and their existing replays.
products.append(.executable(name: "VaporCompanionFixture", targets: ["VaporApp"]))
targets.append(.target(name: "WhistleRuntime", path: "Vendor/WhistleRuntime", cSettings: [
    .headerSearchPath("generated"),
    .define("WASM_RT_USE_MMAP", to: "0"),
    .define("WASM_RT_USE_SEGUE", to: "0"),
    .define("WASM_RT_MEMCHECK_BOUNDS_CHECK", to: "1"),
    .define("WASM_RT_STACK_DEPTH_COUNT", to: "1"),
]))
targets.append(.target(name: "WhistleEngine", dependencies: ["WhistleRuntime", "VaporSpeechCore"],
    path: "Vendor/WhistleEngine", resources: [.process("Resources")]))
targets.append(
    .target(
        name: "VaporML",
        dependencies: ["VaporMacCore", "ClefFlash", "WhistleEngine", vaporAgents,
            .product(name: "MLXVLM", package: "mlx-swift-lm"),
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXNN", package: "mlx-swift"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "Tokenizers", package: "swift-transformers"),
            .product(name: "FluidAudio", package: "FluidAudio")],
        resources:[.copy("Resources/model-catalog.json"), .copy("Resources/silero-vad.json"), .copy("Resources/parakeet-keywords.json"), .copy("Resources/inkling-dspark.json"), .copy("Resources/cerebellum-heads.json")]
    )
)
targets.append(
    .target(
        name: "VaporUI",
        dependencies: [
            "VaporMacCore", "VaporML", "VaporTabLink",
            .product(name: "VaporUITokens", package: "vapor-ui"),
            .product(name: "VaporViewport", package: "vapor-ui"),
        ],
        resources: [.process("Resources")]
    )
)
// The speech service: its XPC adapter (both ends of the connection), and the executable that
// scripts/bundle-app.sh puts in Contents/XPCServices/VaporSpeech.xpc. The executable holds the
// process entry (its main calls straight into xpc_main), so the app links no xpc_main caller.
// The app depends on the executable target only so that building the app builds it: an
// executable target is built, never linked, by its dependents, and the code scans that build
// the app's graph then read the service's sources too.
// The client side (the codec over XPC, the requirements, and the app's client) is all the app
// links. The service side, the Mac's capture adapters, and the recorder choice are sources of
// the executable target itself, so no dependent links them: the app depends on it to build it.
targets.append(.target(name: "VaporSpeechXPC", dependencies: ["VaporSpeechCore"]))
targets.append(.executableTarget(name: "VaporSpeech", dependencies: ["VaporSpeechXPC"]))
products.append(.executable(name: "VaporSpeech", targets: ["VaporSpeech"]))
// The page decoder loads Core Graphics without starting the app or loading the SDK.
targets.append(.target(name: "VaporPDFWire"))
targets.append(.executableTarget(name: "VaporPDFRenderer", dependencies: ["VaporPDFWire"]))
products.append(.executable(name: "VaporPDFRenderer", targets: ["VaporPDFRenderer"]))
targets.append(
    .executableTarget(
        name: "VaporApp",
        dependencies: [
            vaporAgents,
            "VaporTabLink",
            "VaporMacCore",
            "VaporML",
            "VaporUI",
            .product(name: "VaporViewport", package: "vapor-ui"),
            "VaporSpeechXPC",
            "VaporSpeech",
            "VaporPDFWire",
            "VaporPDFRenderer",
            .product(name: "Sparkle", package: "Sparkle"),
        ],
        exclude: [
            "Resources/AppIcon.svg",
            "Resources/MenuBarIcon.svg",
            "Resources/vapor-mark.svg",
        ],
        resources: [
            .copy("Resources/AppIcon.icns"),
            .copy("Resources/MenuBarIcon.png"),
            .copy("Resources/MenuBarIcon@2x.png"),
            .copy("Resources/Fonts"),
        ]
    )
)
targets.append(.testTarget(name: "VaporMLTests", dependencies: ["VaporML", "VaporMacCore", "ClefHalfPrecision", vaporAgents]))
// The XPC adapter over an anonymous listener in this process: no launchd, no service launch.
targets.append(.testTarget(name: "VaporSpeechXPCTests", dependencies: ["VaporSpeechXPC", "VaporSpeech"]))
let appTestDependencies: [Target.Dependency] = ["VaporApp", "VaporUI", "VaporML", "VaporSpeechXPC", "VaporTabLink", vaporAgents]
#if VAPOR_SCROLL_MEASUREMENT
// Xcode 26 SwiftBuild needs --build-tests to discover XCTest bundles. Keep
// only the probes here. Other tests use helpers built only in Debug.
targets.removeAll { $0.type == .test }
targets.append(.testTarget(name: "VaporAppTests", dependencies: appTestDependencies, path: "Tests/VaporAppTests/Scroll"))
#else
targets.append(.testTarget(name: "VaporAppTests", dependencies: appTestDependencies, resources: [.copy("MediaFixtures")]))
#endif
#endif

// Keep diagnostics strict on shipped Swift sources and their tests. Passing
// -warnings-as-errors to every dependency conflicts with Xcode's package-level
// -suppress-warnings on some supported SwiftBuild releases.
for target in targets where target.type != .binary && !["WhistleRuntime", "ClefHalfPrecision"].contains(target.name) {
    target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
}

let package = Package(
    name: "VaporMac",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: products,
    dependencies: dependencies,
    targets: targets
)
