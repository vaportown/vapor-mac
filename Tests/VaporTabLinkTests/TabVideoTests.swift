// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(VideoToolbox)
import CoreGraphics
import Foundation
import XCTest
@testable import VaporTabLink

// Synthetic 64×48 black IDR and white P picture. Encoded once with x264 baseline,
// zero latency and scene cuts disabled. Four-byte start codes, no encoder SEI.
// spec[ref view.browser.embedded]
final class TabVideoTests: XCTestCase {
    let key = Data(base64Encoded: "AAAAAWdCwArZBHsBEAAAAwAQAAADACjxImSAAAAAAWjLg8sgAAAAAWWIhAS8mKAAOKMnJyddddddddeA")!
    let delta = Data(base64Encoded: "AAAAAUGaOAv83//w9FAAFTj4nxPifP5/P5/P5/P5/A==")!
    private let origin = "https://example.invalid"

    func intensity(_ image: TabImage) throws -> UInt8 {
        XCTAssertEqual(image.origin, origin)
        return try intensity(image.pixels)
    }

    func intensity(_ pixels: CGImage) throws -> UInt8 {
        XCTAssertEqual(pixels.width, 64)
        XCTAssertEqual(pixels.height, 48)
        var value: UInt8 = 127
        try withUnsafeMutablePointer(to: &value) { data in
            let context = try XCTUnwrap(CGContext(data: data, width: 1, height: 1, bitsPerComponent: 8,
                                                  bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            context.draw(pixels, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return value
    }

    func testIDRDeltaAndRestartUseOnlyThePeerBytes() async throws {
        let stream = try TabVideoStream(origin: origin)
        let first = try await stream.receive(key, revision: 1)
        XCTAssertLessThan(try intensity(first), 30)
        let next = try await stream.receive(delta, revision: 2)
        XCTAssertGreaterThan(try intensity(next), 225)
        XCTAssertEqual(next.revision, 2)
        let reset = try await stream.receive(key, revision: 9)
        XCTAssertLessThan(try intensity(reset), 30)
        XCTAssertEqual(reset.revision, 9)
        await stream.close()
    }

    func testMissingReferenceAndReplayNeverDecodeAgainstAnOldPicture() async throws {
        let stream = try TabVideoStream(origin: origin)
        let attempts: [(UInt64, Data, Bool)] = [
            (1, delta, false), (2, key, true), (4, delta, false), (5, delta, false),
            (6, key, true), (6, key, false), (4, key, false)
        ]
        for (revision, bytes, accepted) in attempts {
            do {
                _ = try await stream.receive(bytes, revision: revision)
                XCTAssertTrue(accepted)
            } catch TabLinkError.invalid {
                XCTAssertFalse(accepted)
            }
        }
        await stream.close()
        await stream.close()
        do {
            _ = try await stream.receive(key, revision: 7)
            XCTFail("A closed visit accepted a new keyframe")
        } catch TabLinkError.expired {}
    }

    func testAccessUnitsRejectBadLengthsMixedSlicesAndMidstreamParameterSets() throws {
        XCTAssertThrowsError(try TabVideoStream(origin: origin + "/secret"))
        let sps = key.prefix(27)
        let pps = key.dropFirst(27).prefix(9)
        let idr = key.dropFirst(36)
        XCTAssertNoThrow(try TabVideoAccessUnit(key))
        XCTAssertNoThrow(try TabVideoAccessUnit(delta))
        XCTAssertNoThrow(try TabVideoAccessUnit((Data([1]) + key).dropFirst()))
        let boundaries: [Data] = [Data(), Data([0, 0, 1, 5]), key + Data([0, 0, 0, 1]),
                                  key + Data([0, 0, 1, 0x65]), Data([0, 0, 0, 1, 0x61])]
        let parameters: [Data] = [sps, sps + pps, idr, pps + sps + idr, key + delta, delta + sps, delta + pps]
        let invalid: [Data] = [Data([0, 0, 0, 1, 0x81, 1]), Data([0, 0, 0, 1, 0x68, 1]),
                               Data([0, 0, 0, 1, 0x09, 0x10]), delta + Data(repeating: 0x55, count: 2 * 1024 * 1024)]
        for bytes in boundaries + parameters + invalid {
            XCTAssertThrowsError(try TabVideoAccessUnit(bytes))
        }
    }
}
#endif
