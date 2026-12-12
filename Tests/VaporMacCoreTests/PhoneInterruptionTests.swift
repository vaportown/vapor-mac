// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore

final class PhoneInterruptionTests: XCTestCase {
    func testPresentation() {
        let now = Date(timeIntervalSince1970: 1900000000)
        func quiet(_ duration: Double?, _ driving: Bool, urgent: Bool = false) -> Bool {
            PhoneInterruption.quiet(now: now, until: duration.map { now + $0 },
                                    inCar: driving, urgent: urgent)
        }
        XCTAssertFalse(quiet(nil, false))
        XCTAssertFalse(quiet(0, false))
        XCTAssertFalse(quiet(86401, false))
        XCTAssertTrue(quiet(3600, false))
        XCTAssertTrue(quiet(nil, true))
        XCTAssertFalse(quiet(3600, true, urgent: true))
    }

    func testReminderFreshness() {
        let now = Date(timeIntervalSince1970: 1900000000)
        func accepts(_ age: Double, issued: Double = 600, expiry: Double = 10) -> Bool {
            PhoneInterruption.acceptsReminder(delivered: now - age, now: now, issued: now - issued, expires: now + expiry)
        }
        XCTAssertTrue(accepts(299))
        XCTAssertFalse(accepts(-1))
        XCTAssertFalse(accepts(300))
        XCTAssertFalse(accepts(10, issued: 9))
        XCTAssertFalse(accepts(10, expiry: 0))
    }
}
