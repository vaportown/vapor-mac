// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class TrailRunwaysTests: XCTestCase {
    private func account(_ id: String, profile: String = "/fixture/account", meterAt: UInt64 = 2000, used: UInt16 = 100, reset: UInt64 = 99_000) -> AccountRecord {
        AccountRecord(id: id, label: id, provider: .codex, configDir: profile, readiness: .ready,
                      usage: UsageSnapshot(observedAtSecs: meterAt, weekly: QuotaWindow(used: used, resetsAtSecs: reset, windowSecs: 604800)))
    }

    func testMixedFacetsPreserveAccountsAndProtectEnrollmentBoundaries() throws {
        let valid: [String: Any] = ["bucket": "weekly", "hours": [1, 4.5], "observed_at": 1990,
                                    "resets_at": 99_000, "reset_first": false]
        let facets: [Any?] = [nil, "unexpected", ["unrelated-plugin": ["data": 14]],
                              ["vapor-trail-runway": ["hours": "broken"]], ["vapor-trail-runway": valid]]
        let rows = try facets.enumerated().map { i, facet -> [String: Any] in
            let data = try JSONEncoder().encode(account("fixture-\(i)"))
            var row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            row["facets"] = facet
            return row
        }
        let data = try JSONSerialization.data(withJSONObject: ["accounts": rows])
        let runways = try JSONDecoder().decode(TrailRunways.self, from: data)
        for i in 0..<4 { XCTAssertNil(runways.description(for: account("fixture-\(i)"), at: 2001)) }
        let value = try XCTUnwrap(runways.description(for: account("fixture-4"), at: 2001))
        XCTAssertTrue(value.contains("4.5h"))
        XCTAssertNil(runways.description(for: account("fixture-4", profile: "/fixture/other"), at: 2001))
        XCTAssertNil(runways.description(for: account("fixture-4", meterAt: 2001), at: 2001))
        XCTAssertNil(runways.description(for: account("fixture-4"), at: 3000))
    }

    func testRunwayMustAgreeWithTheVisibleMeter() {
        let estimate = TrailRunway(bucket: .weekly, hours: [1, 2], observedAt: 1990, resetsAt: 99_000, resetFirst: false)
        for record in [account("exhausted", used: 10_000), account("other-reset", reset: 100_000)] {
            let runways = TrailRunways([(record, estimate)])
            XCTAssertNil(runways.description(for: record, at: 2001))
        }
    }

    func testResetFirstAndInvalidOrExpiredRanges() {
        func value(_ hours: [Double], reset: UInt64 = 5600, first: Bool = false, now: UInt64 = 2000) -> String? {
            TrailRunway(bucket: .primary, hours: hours, observedAt: 2000, resetsAt: reset,
                        resetFirst: first).description(at: now)
        }
        XCTAssertTrue(value([1, 2], first: true)?.contains("reset before") == true)
        XCTAssertNil(value([1, 2], first: false))
        XCTAssertNil(value([1]))
        XCTAssertNil(value([-.infinity, 2]))
        XCTAssertNil(value([0.8, 0.1]))
        XCTAssertNil(value([0.1, 5], now: 5600))
        XCTAssertNil(value([0.1, 5], now: 1900))
    }
}
