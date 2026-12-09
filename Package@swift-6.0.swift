// swift-tools-version: 6.0
import PackageDescription

// The Foundation-only client and wire tests also build on the supported Swift 6.0 Linux image.
// The known-answer entry of the audio sealer exists in debug builds alone.
let audioSealTestSalt: [SwiftSetting] = [.define("AUDIO_SEAL_TEST_SALT", .when(configuration: .debug))]

let package = Package(
    name: "VaporMac",
    products: [.library(name: "VaporMacCore", targets: ["VaporMacCore"])],
    targets: [
        .target(name: "VaporMacCore", swiftSettings: audioSealTestSalt),
        .testTarget(name: "VaporMacCoreTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VaporMacSpeechTests", dependencies: ["VaporMacCore"]),
        .testTarget(name: "VaporMacComposeTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VaporMacCaptureTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")],
                    swiftSettings: audioSealTestSalt),
        .testTarget(name: "VaporMacCaptureLongRunTests", dependencies: ["VaporMacCore"]),
        .testTarget(name: "VaporMacSpeechServiceTests", dependencies: ["VaporMacCore"]),
    ],
    swiftLanguageModes: [.v6]
)
