import AppKit
import SwiftUI
import VaporML
import XCTest
@testable import VaporUI

@MainActor
final class ModelVendorIconTests: XCTestCase {
    func testCatalogMarksResolveInTheShippingBundle() throws {
        let modelIDs = try NativeModelCatalog.manifests().keys.sorted() + ["parakeet-ultra"]
        var assets: Set<String> = []
        for id in modelIDs {
            let vendor = try XCTUnwrap(ModelVendor.lookup(id), id)
            XCTAssertFalse(vendor.name.isEmpty, id)
            if let asset = vendor.asset { assets.insert(asset) }
        }
        XCTAssertNotNil(ModelVendor.lookup("gemma-4-e2b")?.asset)
        XCTAssertNil(ModelVendor.lookup("unlisted-model"))

        for asset in assets.sorted() {
            let image = try XCTUnwrap(ModelVendor.bundle.image(forResource: asset), asset)
            let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil), asset)
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            var samples: [NSColor] = []
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: max(1, bitmap.pixelsHigh / 32)) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: max(1, bitmap.pixelsWide / 32)) {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        samples.append(color)
                    }
                }
            }
            let ink = try XCTUnwrap(samples.first { $0.alphaComponent > 0.75 }, asset)
            XCTAssertTrue(samples.contains {
                $0.alphaComponent < 0.25 || abs($0.redComponent - ink.redComponent) > 0.15
                    || abs($0.greenComponent - ink.greenComponent) > 0.15
                    || abs($0.blueComponent - ink.blueComponent) > 0.15
            }, "Single-color rectangle: \(asset)")
        }
    }

    func testSettingsModelLabelsRender() throws {
        let ids = try (Array(NativeModelCatalog.manifests().keys) + ["parakeet-ultra"]).sorted()
        let labels = VStack(alignment: .leading, spacing: 8) {
            ForEach(ids, id: \.self) { LocalModelLabel(modelID: $0) }
        }
        .padding(12)
        .background(VaporTheme.panelBg)
        let renderer = ImageRenderer(content: labels)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        if let path = ProcessInfo.processInfo.environment["VAPOR_MODEL_LABELS_SNAPSHOT"] {
            let output = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: output)
        }
    }
}
