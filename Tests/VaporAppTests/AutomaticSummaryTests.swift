// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
final class AutomaticSummaryTests: XCTestCase {
    let off = Data(#"{"enabled":false,"source":"claude","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":0}"#.utf8)
    let on = Data(#"{"enabled":true,"source":"claude","daily_microfuel":20000000,"per_turn_microfuel":2000000,"used_microfuel":0}"#.utf8)

    func testReadingNeverOptsInAndWritesRequireAReviewedPolicy() async {
        let model = AutomaticSummaries()
        await model.update(enabled: true) { _ in XCTFail("Missing policy"); return self.on }
        var calls = [[String]]()
        await model.read { calls.append($0); return self.off }
        XCTAssertEqual(calls, [["history", "auto-summaries", "status"]])
        XCTAssertFalse(model.includeOthers)
        model.daily = "10001"
        XCTAssertNil(model.allowance)
        model.daily = "20"
        model.perTurn = "21"
        await model.update(enabled: true) { _ in XCTFail("Over daily limit"); return self.on }
        model.perTurn = "2"
        await model.update(enabled: true) { calls.append($0); return self.on }
        XCTAssertEqual(calls.last, ["history", "auto-summaries", "on", "--source", "claude", "--daily-fuel", "20", "--turn-fuel", "2"])
        XCTAssertEqual(model.policy?.enabled, true)
        await model.update(enabled: false) { calls.append($0); return self.off }
        XCTAssertEqual(calls.last, ["history", "auto-summaries", "off"])
        XCTAssertEqual(model.policy?.enabled, false)
        model.includeOthers = true
        await model.update(enabled: true) { calls.append($0); throw CancellationError() }
        XCTAssertEqual(calls.last?[4], "all")
        XCTAssertTrue(model.failed)
        XCTAssertNil(model.policy)
        await model.update(enabled: true) { _ in XCTFail("Unknown outcome"); return self.on }
        await model.read { _ in self.off }
        XCTAssertFalse(model.failed)
        XCTAssertFalse(model.includeOthers)
    }

    func testMissionExcerptFoldsLongResultsWithoutCuttingTheSource() {
        XCTAssertFalse(MissionResult.folds("Finished."))
        XCTAssertTrue(MissionResult.folds("Two\nlines."))
        let prefix = String(repeating: "👩🏽‍💻", count: 180)
        XCTAssertTrue(MissionResult.folds(prefix + " More."))
        XCTAssertFalse(MissionResult.folds(String(repeating: "é", count: 180)))
        XCTAssertTrue(MissionResult.folds(String(repeating: "é", count: 181)))
    }
}
