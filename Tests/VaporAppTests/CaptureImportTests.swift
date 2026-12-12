// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import ImageIO
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI
import XCTest

final class CaptureImportTests: XCTestCase {
    func testPhotoCopyDropsEmbeddedCoordinatesAndBoundsTheImage() throws {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 1900, height: 1200, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let input = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(input, UTType.jpeg.identifier as CFString, 1, nil))
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 42.0, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 17.0, kCGImagePropertyGPSLongitudeRef: "E"]
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), [kCGImagePropertyGPSDictionary: gps] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        func properties(_ data: Data) throws -> NSDictionary {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil)) as NSDictionary
        }
        XCTAssertNotNil(try properties(input as Data)[kCGImagePropertyGPSDictionary])
        let copy = try CaptureImport.photo(input as Data)
        XCTAssertEqual(copy.kind, .jpeg)
        XCTAssertLessThanOrEqual(copy.data.count, ReviewedCapture.maximumBytes)
        let metadata = try properties(copy.data)
        XCTAssertNil(metadata[kCGImagePropertyGPSDictionary])
        XCTAssertLessThanOrEqual(try XCTUnwrap(metadata[kCGImagePropertyPixelWidth] as? Int), 1600)
        XCTAssertThrowsError(try CaptureImport.photo(Data("invalid".utf8)))
    }

    // spec[verify files.ingest.regular-only]
    func testFilesRejectsFoldersAndSymbolicLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = root.appendingPathComponent("note.txt")
        let link = root.appendingPathComponent("alias.txt")
        let contents = Data("review this document".utf8)
        try contents.write(to: text)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: text)
        XCTAssertThrowsError(try CaptureImport.file(root))
        XCTAssertThrowsError(try CaptureImport.file(link))
        let capture = try CaptureImport.file(text)
        XCTAssertEqual(capture.kind, .text)
        XCTAssertEqual(capture.data, contents)
    }
}
