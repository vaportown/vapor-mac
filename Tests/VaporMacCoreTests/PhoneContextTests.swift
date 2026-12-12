// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class PhoneContextTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 1_000)

    func testLocationRequiresFreshValidReadingAndRoundsForPreview() {
        func preview(_ latitude: Double = 20.172396, _ longitude: Double = -10.182347,
                     accuracy: Double = 1, age: Double = 0, precise: Bool = false) -> String? {
            PhoneContext.location(latitude: latitude, longitude: longitude, accuracy: accuracy,
                                  timestamp: instant.addingTimeInterval(-age), now: instant, precise: precise)
        }
        XCTAssertTrue(preview(age: 120)?.hasSuffix("20.2, -10.2") == true)
        XCTAssertTrue(preview(precise: true)?.hasSuffix("20.17240, -10.18235") == true)
        XCTAssertNil(preview(age: 121))
        XCTAssertNil(preview(age: -1))
        XCTAssertNil(preview(accuracy: -1))
        XCTAssertNil(preview(.nan))
        XCTAssertNil(preview(90.01))
        XCTAssertNil(preview(0, -181))
    }

    func testContactNamesStayOnOneLineAndFitPreview() {
        XCTAssertTrue(PhoneContext.contactName("  R\n\tS\u{202e} T ")?.hasSuffix("R S T") == true)
        XCTAssertNil(PhoneContext.contactName(" \n\t"))
        XCTAssertNil(PhoneContext.contactName(String(repeating: "é", count: 257)))
    }

    func testBusyTimeEndsAtFirstGap() {
        func block(_ start: Double, _ end: Double) -> DateInterval {
            DateInterval(start: instant.addingTimeInterval(start), end: instant.addingTimeInterval(end))
        }
        XCTAssertNil(PhoneContext.busyUntil([], at: instant))
        XCTAssertNil(PhoneContext.busyUntil([block(-5, 0), block(1, 10)], at: instant))
        let blocks = [block(20, 30), block(5, 20), block(31, 90), block(-10, 10), block(-100, -50)]
        XCTAssertEqual(PhoneContext.busyUntil(blocks, at: instant), instant.addingTimeInterval(30))
    }
}
