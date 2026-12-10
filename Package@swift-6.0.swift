// swift-tools-version: 6.0

// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import PackageDescription

// The Foundation-only client and wire tests also build on the supported Swift 6.0 Linux image.
// The known-answer entry of the audio sealer exists in debug builds alone.
let audioSealTestSalt: [SwiftSetting] = [.define("AUDIO_SEAL_TEST_SALT", .when(configuration: .debug))]

let package = Package(
    name: "VaporMac",
    products: [.library(name: "VaporMacCore", targets: ["VaporMacCore"])],
    targets: [
        .target(name: "VaporSpeechCore", path: "Sources/VaporMacCore/Speech", swiftSettings: audioSealTestSalt),
        .target(name: "VaporMacCore", dependencies: ["VaporSpeechCore"], exclude: ["Speech"]),
        .testTarget(name: "VaporMacCoreTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VaporMacSpeechTests", dependencies: ["VaporMacCore"]),
        .testTarget(name: "VaporMacComposeTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VaporMacCaptureTests", dependencies: ["VaporSpeechCore"], resources: [.copy("Fixtures")],
                    swiftSettings: audioSealTestSalt),
        .testTarget(name: "VaporMacCaptureLongRunTests", dependencies: ["VaporSpeechCore"]),
        .testTarget(name: "VaporMacSpeechServiceTests", dependencies: ["VaporSpeechCore"]),
    ],
    swiftLanguageModes: [.v6]
)
