// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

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

    func testPlaceReminderRequiresARecentAccurateFix() {
        let now = Date(timeIntervalSince1970: 1900000000)
        func accepts(_ accuracy: Double, _ age: Double = 0) -> Bool {
            PhoneInterruption.acceptsLocation(accuracy: accuracy, measured: now - age, now: now)
        }
        XCTAssertTrue(accepts(0))
        XCTAssertTrue(accepts(100, 30))
        XCTAssertTrue(accepts(10, -30))
        XCTAssertFalse(accepts(101))
        XCTAssertFalse(accepts(-1))
        XCTAssertFalse(accepts(.infinity))
        XCTAssertFalse(accepts(.nan))
        XCTAssertFalse(accepts(100, 31))
        XCTAssertFalse(accepts(0, -31))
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

@MainActor final class PhoneSessionRefreshTests: XCTestCase, @unchecked Sendable {
    func testPullToRefreshWaitsForTheMatchingAcceptedList() async {
        let refresh = PhoneSessionRefresh(generation: 12)
        refresh.observe(generation: 11, loadedSessionList: true)
        refresh.observe(generation: 12, loadedSessionList: false)
        refresh.interrupt()
        refresh.observe(generation: 13, loadedSessionList: true)
        let interrupted = await refresh.wait()
        XCTAssertEqual(interrupted, .interrupted)
        for generation: UInt64 in [12, 13] {
            let next = PhoneSessionRefresh(generation: 12)
            next.observe(generation: generation, loadedSessionList: true)
            next.interrupt()
            let result = await next.wait()
            XCTAssertEqual(result, .updated)
        }
    }

    func testNoResponseAndCancellationBothEndTheSpinner() async {
        let refresh = PhoneSessionRefresh(generation: 1)
        let timeout = await refresh.wait(timeout: .zero)
        XCTAssertEqual(timeout, .timedOut)
        let second = PhoneSessionRefresh(generation: 2)
        let task = Task { await second.wait() }
        task.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled, .interrupted)
    }
}
