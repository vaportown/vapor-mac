// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporApp

private typealias Object = [String: Any]

private func report(_ edit: (inout Object) throws -> Void) throws -> LocalHealthReport {
    var root = try XCTUnwrap(JSONSerialization.jsonObject(with: LocalHealthExample.data) as? Object)
    var development = try XCTUnwrap(root["development"] as? Object)
    var current = try XCTUnwrap(development["current"] as? Object)
    try edit(&current)
    development["current"] = current
    root["development"] = development
    return try LocalHealthReport.read(JSONSerialization.data(withJSONObject: root))
}

extension LocalHealthExample {
    static let turn = ["count": 1, "tool_only_ms": 650, "message_only_ms": 250, "overlap_ms": 550, "other_ms": 900]

    static func codexReport(_ turns: Any? = turn, samples: Int = 1) throws -> LocalHealthReport {
        try report { window in
            var output = try XCTUnwrap(window["output"] as? Object)
            output["tokens_per_second"] = ["count": samples, "p50": 50, "p95": 50]
            output["generation_ms"] = 800 * samples
            output["output_tokens"] = 40 * samples
            output["codex_turns"] = turns
            window["output"] = output
        }
    }
}

final class LocalHealthMetricsTests: XCTestCase {
    // spec[verify health.session.work] spec[verify health.sample.evidence] spec[verify health.measurement.content]
    func testCodexTurnTimeKeepsOverlapSeparateAndUsesOnlyMeasuredTurns() throws {
        var turns: Object = LocalHealthExample.turn
        turns["name"] = "private-tool"
        let value = try LocalHealthExample.codexReport(turns, samples: 3)
        let draft = try XCTUnwrap(value.draft(for: .session("private-session")))
        for line in ["Codex turns with timed calls · 1 of 3 with measured output",
                     "Matched turn time · 2350 ms", "Calls pending only · 650 ms · 27.7%",
                     "Message output only · 250 ms · 10.6%", "Calls and output together · 550 ms · 23.4%",
                     "Other turn time · 900 ms · 38.3%", "Pending calls can include approval waits. Model time remains unknown."] {
            XCTAssertEqual(draft.split(separator: "\n").filter { $0 == line }.count, 1, line)
        }
        XCTAssertFalse(draft.contains("private-"))
        XCTAssertTrue(draft.contains("Reported activity · 5s tools"))
        let together = try LocalHealthExample.codexReport(["count": 1, "tool_only_ms": 0, "message_only_ms": 0,
                                                         "overlap_ms": 800, "other_ms": 0])
        let shared = try XCTUnwrap(together.draft(for: .mac))
        XCTAssertTrue(shared.contains("Calls pending only · 0 ms · 0%"))
        XCTAssertTrue(shared.contains("Calls and output together · 800 ms · 100%"))
    }

    // spec[verify health.sample.evidence]
    func testMissingOrInconsistentTurnTimeLeavesOtherMeasurementsIntact() throws {
        let original = try LocalHealthReport.read(LocalHealthExample.data)
        XCTAssertFalse(try XCTUnwrap(original.draft(for: .mac)).contains("Codex turns"))
        let two = try LocalHealthExample.codexReport(["count": 2, "tool_only_ms": 1, "message_only_ms": 1600,
                                                      "overlap_ms": 0, "other_ms": 0], samples: 2)
        XCTAssertTrue(two.development.current.codexTurnTime.isEmpty)
        var partial = LocalHealthExample.turn
        partial["other_ms"] = nil
        let invalid: [Any?] = [nil, NSNull(), partial, "unexpected",
                               LocalHealthExample.turn.merging(["count": 0]) { $1 },
                               LocalHealthExample.turn.merging(["count": 2]) { $1 },
                               LocalHealthExample.turn.merging(["overlap_ms": 0, "tool_only_ms": 0]) { $1 },
                               LocalHealthExample.turn.merging(["message_only_ms": 251]) { $1 },
                               ["count": 1, "tool_only_ms": 1, "message_only_ms": 800, "overlap_ms": 0, "other_ms": UInt64.max]]
        for turns in invalid {
            let draft = try XCTUnwrap(LocalHealthExample.codexReport(turns).draft(for: .mac))
            XCTAssertFalse(draft.contains("Codex turns"), String(describing: turns))
            XCTAssertFalse(draft.contains("Calls pending"))
            XCTAssertTrue(draft.contains("Message output · 50 tokens/s · 1 sample"))
        }
    }

    // spec[verify health.sample.evidence] spec[verify health.delivery.outcomes]
    func testDispatchAndSignInStagesIncludeOnlyRecordedTimings() throws {
        let window = try LocalHealthReport.read(LocalHealthExample.data).development.current
        let rows = Dictionary(uniqueKeysWithValues: window.timing.map { ($0.label, $0.value) })
        XCTAssertEqual(rows["Dispatch admission"], "20 ms · 1 sample")
        XCTAssertEqual(rows["Pane startup"], "300 ms · 1 sample")
        XCTAssertEqual(rows["Host receipt to wrapper"], "280 ms · 1 sample")
        XCTAssertEqual(rows["Verified sign-in change"], "532 ms · 1 sample")
        XCTAssertEqual(rows["Initial sign-in check"], "7 ms · 1 sample")
        XCTAssertEqual(rows["Authentication"], "400 ms · 1 sample")
        XCTAssertEqual(rows["Verification"], "125 ms · 1 sample")
        XCTAssertFalse(rows.values.contains("Unavailable"))
    }

    // spec[verify health.delivery.outcomes] spec[verify health.sample.evidence]
    func testRejectedDispatchCanHaveOnlyAnAdmissionTime() throws {
        let value = try report { window in
            window["observations"] = 1
            for key in ["approvals", "dispatches", "account_changes", "switches", "output", "work", "fuel"] {
                let fields = try XCTUnwrap(window[key] as? Object)
                window[key] = fields.mapValues { item -> Any in
                    guard let metric = item as? Object else { return 0 }
                    if metric["count"] != nil { return ["count": 0] }
                    if metric["numerator"] != nil { return ["numerator": 0, "denominator": 0] }
                    return Object()
                }
            }
            var dispatch = try XCTUnwrap(window["dispatches"] as? Object)
            dispatch["rejected"] = 1
            dispatch["admission_ms"] = ["count": 1, "p50": 0, "p95": 0]
            window["dispatches"] = dispatch
        }
        let window = value.development.current
        XCTAssertEqual(window.attention, [.init("Rejected dispatches", "1")])
        XCTAssertEqual(window.timing, [.init("Dispatch admission", "0 ms · 1 sample")])
        XCTAssertTrue(window.details.isEmpty)
        let draft = try XCTUnwrap(value.draft(for: .mac))
        XCTAssertTrue(draft.contains("Dispatch admission"))
        XCTAssertFalse(draft.contains("first token"))
    }

    // spec[verify health.sample.evidence] spec[verify health.delivery.outcomes]
    func testMeasuredZeroFailuresStayInDetailsAndOutOfWarnings() throws {
        let report = try report { window in
            for key in ["dispatches", "switches", "account_changes"] {
                var group = try XCTUnwrap(window[key] as? Object)
                group["unconfirmed"] = 2
                window[key] = group
            }
            window["observations"] = 15
        }
        let current = report.development.current
        let expected = [
            LocalHealthReport.Row("Failed dispatches", "0 of 1 confirmed outcome"),
            .init("Failed switches", "0 of 1 confirmed outcome"),
            .init("Sign-in changes", "0 of 1 failed or used the wrong sign-in")
        ]
        let draft = try XCTUnwrap(report.draft(for: .mac))
        for row in expected {
            XCTAssertTrue(current.details.contains(row), row.label)
            XCTAssertFalse(current.attention.contains { $0.label == row.label })
            XCTAssertTrue(draft.contains("\(row.label) · \(row.value)"), row.label)
        }
        XCTAssertEqual(current.attention.filter { $0.label.hasPrefix("Unconfirmed") }.map(\.value), ["2", "2", "2"])
    }

    // spec[verify health.sample.evidence]
    func testTimingsAndUnmatchedTotalsCannotSupplyAnOutcomeRate() throws {
        let value = try report { window in
            var dispatch = try XCTUnwrap(window["dispatches"] as? Object)
            dispatch["failed"] = 1
            dispatch["failure"] = ["numerator": 1, "denominator": 3]
            window["dispatches"] = dispatch
            var switches = try XCTUnwrap(window["switches"] as? Object)
            switches["failure"] = nil
            window["switches"] = switches
            var changes = try XCTUnwrap(window["account_changes"] as? Object)
            changes["verified"] = 0
            window["account_changes"] = changes
        }
        let current = value.development.current
        XCTAssertTrue(current.attention.contains(.init("Failed dispatches", "1")))
        XCTAssertTrue(current.timing.contains(.init("Verified sign-in change", "532 ms · 1 sample")))
        XCTAssertFalse(current.details.contains { ["Failed dispatches", "Failed switches", "Sign-in changes"].contains($0.label) })
        let draft = try XCTUnwrap(value.draft(for: .mac))
        XCTAssertFalse(draft.contains("of 3 confirmed outcomes"))
        XCTAssertFalse(draft.contains("Sign-in changes · 0 of 1"))
    }

    // spec[verify health.delivery.outcomes]
    func testFailureRatesSeparateDispatchRejectionsAndCountWrongSignIns() throws {
        let value = try report { window in
            var dispatch = try XCTUnwrap(window["dispatches"] as? Object)
            dispatch["rejected"] = 1
            dispatch["failed"] = 1
            dispatch["failure"] = ["numerator": 1, "denominator": 2]
            window["dispatches"] = dispatch
            var account = try XCTUnwrap(window["account_changes"] as? Object)
            account["wrong_account"] = 1
            account["failed"] = 1
            account["failure"] = ["numerator": 2, "denominator": 3]
            window["account_changes"] = account
            window["observations"] = 13
        }
        let current = value.development.current
        XCTAssertTrue(current.attention.contains(.init("Failed dispatches", "1 of 2 confirmed outcomes")))
        XCTAssertTrue(current.attention.contains(.init("Rejected dispatches", "1")))
        XCTAssertTrue(current.attention.contains(.init("Wrong sign-in after change", "1")))
        XCTAssertTrue(current.details.contains(.init("Sign-in changes", "2 of 3 failed or used the wrong sign-in")))
    }

    // spec[verify health.review.outcomes] spec[verify health.measurement.content]
    func testAutoCountsExcludeReviewModeAndKeepUnrecognizedReasonsOutOfTheDraft() throws {
        let value = try report { window in
            var approvals = try XCTUnwrap(window["approvals"] as? Object)
            approvals["review"] = 1
            approvals["reached_person"] = 2
            approvals["causes"] = ["judge_timeout": 1, "private detail": 1]
            window["approvals"] = approvals
            window["observations"] = 10
        }
        let draft = try XCTUnwrap(value.draft(for: .mac))
        XCTAssertTrue(draft.contains("1 approved automatically · 1 reached a person"))
        XCTAssertTrue(draft.contains("Review timed out"))
        XCTAssertFalse(draft.contains("private detail"))
        XCTAssertTrue(draft.contains("2 reached a person"))
    }

    // spec[verify health.session.work]
    func testUnclassifiedTimeKeepsItsShareWithoutReportingAnUnseenPhase() throws {
        let value = try report { window in
            window["work"] = [
                "tool_ms": 220_000, "model_ms": 0, "unknown_ms": 10_000_000,
                "tool_share": ["numerator": 220_000, "denominator": 10_220_000],
                "model_share": ["numerator": 0, "denominator": 10_220_000],
            ] as Object
        }
        let activity = value.development.current.work.activity
        XCTAssertEqual(activity, "3m 40s tools (2.2%) · 2h 47m unclassified (97.8%)")
        XCTAssertFalse(activity.contains("thinking"))
    }

    // spec[verify health.session.work] spec[verify health.fuel.purpose] spec[verify health.inference.throughput]
    func testObservedWorkMeasuredFuelAndTwoDistinctOutputClocks() throws {
        let value = try report { window in
            var output = try XCTUnwrap(window["output"] as? Object)
            output["tokens_per_second"] = ["count": 1, "p50": 35, "p95": 35]
            output["effective_api_tokens_per_second"] = ["count": 1, "p50": 0, "p95": 0]
            window["output"] = output
        }
        let rows = Dictionary(uniqueKeysWithValues: value.development.current.details.map { ($0.label, $0.value) })
        XCTAssertTrue(rows["Reported activity"]?.contains("23.3s thinking") == true)
        XCTAssertTrue(rows["Measured microfuel"]?.contains("12300 Mission work · 500 summaries") == true)
        XCTAssertEqual(rows["Message output"], "35 tokens/s · 1 sample")
        XCTAssertEqual(rows["Summary API output"], "0 tokens/s · 1 sample")
    }

    // spec[verify health.session.work] spec[verify health.fuel.purpose] spec[verify health.review.outcomes]
    func testPercentagesUseTheReportedDenominatorsAndKeepUnknownActivityVisible() throws {
        let value = try report { window in
            var fuel = try XCTUnwrap(window["fuel"] as? Object)
            fuel["unknown_microfuel"] = 12800
            fuel["coverage"] = ["numerator": 12800, "denominator": 25600]
            window["fuel"] = fuel
        }
        let rows = Dictionary(uniqueKeysWithValues: value.development.current.details.map { ($0.label, $0.value) })
        XCTAssertEqual(rows["Autonomy in Auto"], "50% · 1 approved automatically · 1 reached a person")
        XCTAssertEqual(rows["Reported activity"], "5s tools (16.9%) · 23.3s thinking (78.7%) · 1.324s unclassified (4.5%)")
        XCTAssertEqual(rows["System share of classified Fuel"], "3.9% · 500 of 12800 microfuel")
        XCTAssertEqual(rows["Measured microfuel"], "12300 Mission work · 500 summaries · 12800 unclassified")
    }

    // spec[verify health.sample.evidence]
    func testDoNotCalculateAPercentageWithMissingOrContradictoryEvidence() throws {
        let value = try report { window in
            var fuel = try XCTUnwrap(window["fuel"] as? Object)
            fuel["system_share_of_classified"] = ["numerator": 500, "denominator": 500]
            window["fuel"] = fuel
            var work = try XCTUnwrap(window["work"] as? Object)
            work["tool_share"] = ["numerator": 5000, "denominator": 28300]
            work["model_share"] = nil
            window["work"] = work
        }
        let rows = Dictionary(uniqueKeysWithValues: value.development.current.details.map { ($0.label, $0.value) })
        XCTAssertNil(rows["System share of classified Fuel"])
        XCTAssertEqual(rows["Reported activity"], "5s tools · 23.3s thinking · 1.324s unclassified")
        typealias Ratio = LocalHealthReport.Fraction
        XCTAssertNil(Ratio(numerator: 0, denominator: 0).percentage)
        XCTAssertNil(Ratio(numerator: 2, denominator: 1).percentage)
        XCTAssertEqual(Ratio(numerator: 1, denominator: UInt64.max).percentage, "<0.1%")
        XCTAssertEqual(Ratio(numerator: UInt64.max - 1, denominator: UInt64.max).percentage, ">99.9%")
    }

    // spec[verify health.inference.throughput]
    func testOutputShowsTheRecordedRangeAndMeanOnlyWhenTheyFitTheDistribution() throws {
        let value = try report { window in
            var output = try XCTUnwrap(window["output"] as? Object)
            output["tokens_per_second"] = ["count": 4, "p50": 27, "p95": 41, "mean": 29.25, "min": 19, "max": 41]
            output["effective_api_tokens_per_second"] = ["count": 3, "p50": 5, "p95": 7, "mean": 91, "min": 2, "max": 7]
            window["output"] = output
        }
        let rows = Dictionary(uniqueKeysWithValues: value.development.current.details.map { ($0.label, $0.value) })
        XCTAssertEqual(rows["Message output"], "27 tokens/s median · 29.25 mean · 19 to 41 · 4 samples")
        XCTAssertEqual(rows["Summary API output"], "5 tokens/s median · 3 samples")
    }

    // spec[verify health.development.revisions] spec[verify health.sample.evidence]
    func testBuildComparisonsRequireKnownSignalsAndTheRightUnits() {
        typealias Comparison = LocalHealthReport.Comparison
        XCTAssertNil(Comparison(metric: "switch_latency", signal: "unknown", unit: "median_ms",
                                perBuild: 8, previous: 30, current: 40).note)
        XCTAssertNil(Comparison(metric: "dispatch_failure", signal: "improved", unit: "median_ms",
                                perBuild: 45, previous: 70, current: 1).note)
        XCTAssertNil(Comparison(metric: "account_failure", signal: "review", unit: "failure_percent",
                                perBuild: 50, previous: 90, current: 110).note)
        XCTAssertNotNil(Comparison(metric: "auto_review_failure", signal: "overlap", unit: "failure_percent",
                                   perBuild: 20, previous: 0, current: 0).note)
    }
}
