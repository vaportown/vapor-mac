// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import XCTest
@testable import VaporUI

final class ProviderArtworkTests: XCTestCase {
    // spec[test ui.provider.marks]
    func testFittedMarkUsesTheFrameSwiftUIRequests() throws {
        let art = try XCTUnwrap(VaporProviderArtwork.parsedArtwork(for: .codex))
        let mark = VaporProviderVectorShape(artwork: art, size: 12.5)
        for size: CGFloat in [12.5, 12, 13, 12.5] {
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            XCTAssertEqual(mark.path(in: rect), art.swiftUIPath(in: rect))
        }
    }

    func testFittingPreservesSegmentsAndEvenOddHoles() {
        let box = CGRect(x: -4, y: -2, width: 8, height: 4)
        let absolute = VaporSVGPathParser.parse("M-4 -2 H4 V2 H-4 Z M-2 -1 H2 V1 H-2 Z", viewBox: box)
        let relative = VaporSVGPathParser.parse("m-4 -2 h8 v4 h-8 z m2 1 h4 v2 h-4 z", viewBox: box)
        XCTAssertEqual(relative.segments, absolute.segments)
        for art in [absolute, relative] {
            let mark = VaporProviderVectorShape(artwork: art, size: 20)
            let rect = CGRect(x: 1.25, y: -4.5, width: 20, height: 15)
            let path = mark.path(in: rect)
            XCTAssertEqual(path.boundingRect, CGRect(x: 1.25, y: -2, width: 20, height: 10))
            let center = CGPoint(x: rect.midX, y: rect.midY)
            XCTAssertTrue(path.contains(center))
            XCTAssertFalse(path.contains(center, eoFill: true))
            XCTAssertTrue(path.contains(CGPoint(x: 2, y: 3), eoFill: true))
            XCTAssertEqual(mark.path(in: box).boundingRect, box)
            XCTAssertEqual(mark.path(in: rect), path)
        }
    }

    func testCurvesAreCenteredWhenHeightLimitsScale() {
        let art = VaporSVGPathParser.parse("M2 0 q2 2 4 0 C4 3 3 3 2 2 Z",
                                            viewBox: CGRect(x: 2, y: 0, width: 4, height: 3))
        var expected = Path()
        expected.move(to: CGPoint(x: 1, y: -1))
        expected.addQuadCurve(to: CGPoint(x: 9, y: -1), control: CGPoint(x: 5, y: 3))
        expected.addCurve(to: CGPoint(x: 1, y: 3), control1: CGPoint(x: 5, y: 5), control2: CGPoint(x: 3, y: 5))
        expected.closeSubpath()
        let mark = VaporProviderVectorShape(artwork: art, size: 14)
        XCTAssertEqual(mark.path(in: CGRect(x: -2, y: -1, width: 14, height: 6)), expected)
        for empty in [CGRect(x: 0, y: 0, width: 0, height: 1), CGRect(x: 0, y: 0, width: 1, height: 0)] {
            XCTAssertTrue(mark.path(in: empty).isEmpty)
            let noBox = VaporSVGPathParser.ParsedArtwork(viewBox: empty, segments: art.segments)
            XCTAssertTrue(noBox.swiftUIPath(in: art.viewBox).isEmpty)
        }
    }
}
