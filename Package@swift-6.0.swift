// swift-tools-version: 6.0
import PackageDescription

// The Foundation-only client and wire tests also build on the supported Swift 6.0 Linux image.
let package = Package(
    name: "VaporMac",
    products: [.library(name: "VaporMacCore", targets: ["VaporMacCore"])],
    targets: [
        .target(name: "VaporMacCore"),
        .testTarget(name: "VaporMacCoreTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VaporMacSpeechTests", dependencies: ["VaporMacCore"]),
        .testTarget(name: "VaporMacComposeTests", dependencies: ["VaporMacCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VaporMacCaptureTests", dependencies: ["VaporMacCore"]),
        .testTarget(name: "VaporMacCaptureLongRunTests", dependencies: ["VaporMacCore"]),
        .testTarget(name: "VaporMacSpeechServiceTests", dependencies: ["VaporMacCore"]),
    ],
    swiftLanguageModes: [.v6]
)
