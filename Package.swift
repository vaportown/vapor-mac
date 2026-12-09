// swift-tools-version: 6.2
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
                  url: "https://github.com/vaportown/vapor/releases/download/v0.7.0/VaporAppCore.xcframework.zip",
                  checksum: "f74ff243f1d1710b403442e78e1f61646b425703d4a5ef9507f1060116b8a73d"),
    .target(name: "VaporCoreBindings", dependencies: ["CVaporAppCore"], linkerSettings: [.linkedLibrary("sqlite3")])
]
coreDependencies.append("VaporCoreBindings")
#endif
// The known-answer entry of the audio sealer, the only operation that takes a salt, exists
// in debug builds alone: release builds never define this condition.
let audioSealTestSalt: [SwiftSetting] = [.define("AUDIO_SEAL_TEST_SALT", .when(configuration: .debug))]
var targets: [Target] = nativeFrameworks + [
    .target(name: "VaporMacCore", dependencies: coreDependencies, swiftSettings: audioSealTestSalt),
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
    .testTarget(name: "VaporMacCaptureTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")],
                swiftSettings: audioSealTestSalt),
    // Two hours of stub audio through the capture pipeline, in its own CI job.
    .testTarget(name: "VaporMacCaptureLongRunTests", dependencies: ["VaporMacCore"]),
    // The speech service's rules, wire, and secrets, timed in their own CI step.
    .testTarget(name: "VaporMacSpeechServiceTests", dependencies: ["VaporMacCore"]),
]

#if os(macOS)
dependencies.append(.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.6.4"))
dependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "e396cf780c4abf8e395087467c0585d3b0d17f68", traits: []))
dependencies.append(.package(url: "https://github.com/ml-explore/mlx-swift-lm", revision: "d8d2de27f4d5e8b90e28e1759af4489021f4154f"))
dependencies.append(.package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.0")))
dependencies.append(.package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"))
targets.append(.target(name: "BonsaiEngine", dependencies: [
    .product(name: "MLX", package: "mlx-swift"),
    .product(name: "MLXRandom", package: "mlx-swift"),
    .product(name: "MLXFast", package: "mlx-swift"),
    .product(name: "Tokenizers", package: "swift-transformers")
], path:"Vendor/BonsaiEngine", exclude:["UPSTREAM"], resources:[.copy("LICENSE"),.copy("NOTICE")],swiftSettings:[.swiftLanguageMode(.v5)]))
targets.append(.target(name: "ClefHalfPrecision", path: "Vendor/ClefHalfPrecision"))
targets.append(.target(name: "ClefFlash", dependencies: ["ClefHalfPrecision"], path: "Vendor/ClefFlash", exclude: ["UPSTREAM"], resources: [.copy("LICENSE")]))
products.append(.library(name: "VaporML", targets: ["VaporML"]))
products.append(.library(name: "VaporUI", targets: ["VaporUI"]))
products.append(.executable(name: "Vapor", targets: ["VaporApp"]))
targets.append(.target(name: "WhistleRuntime", path: "Vendor/WhistleRuntime", cSettings: [
    .headerSearchPath("generated"),
    .define("WASM_RT_USE_MMAP", to: "0"),
    .define("WASM_RT_USE_SEGUE", to: "0"),
    .define("WASM_RT_MEMCHECK_BOUNDS_CHECK", to: "1"),
    .define("WASM_RT_STACK_DEPTH_COUNT", to: "1"),
]))
targets.append(.target(name: "WhistleEngine", dependencies: ["WhistleRuntime"],
    path: "Vendor/WhistleEngine", resources: [.process("Resources")]))
targets.append(
    .target(
        name: "VaporML",
        dependencies: ["VaporMacCore", "BonsaiEngine", "ClefFlash", "WhistleEngine",
            .product(name: "MLXVLM", package: "mlx-swift-lm"),
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXNN", package: "mlx-swift"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "Tokenizers", package: "swift-transformers"),
            .product(name: "FluidAudio", package: "FluidAudio")],
        resources:[.copy("Resources/model-catalog.json"), .copy("Resources/inkling-dspark.json"), .copy("Resources/cerebellum-heads.json")]
    )
)
targets.append(
    .target(
        name: "VaporUI",
        dependencies: ["VaporMacCore", "VaporML"],
        resources: [.process("Resources")]
    )
)
targets.append(
    .executableTarget(
        name: "VaporApp",
        dependencies: [
            "VaporMacCore",
            "VaporML",
            "VaporUI",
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
targets.append(.testTarget(name: "VaporMLTests", dependencies: ["VaporML", "VaporMacCore", "ClefHalfPrecision"]))
targets.append(.testTarget(name: "VaporAppTests", dependencies: ["VaporApp", "VaporUI", "VaporML"]))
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
