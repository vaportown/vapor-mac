// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporApp

@MainActor
final class ApprovalHealthTests: XCTestCase, @unchecked Sendable {
    private typealias Object = [String: Any]

    private func report(comparison: Object? = nil, _ edit: (inout Object) -> Void = { _ in }) throws -> LocalHealthReport {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: LocalHealthExample.data) as? Object)
        var development = try XCTUnwrap(root["development"] as? Object)
        var current = try XCTUnwrap(development["current"] as? Object)
        var approvals = try XCTUnwrap(current["approvals"] as? Object)
        // One automatic approval and two Auto handoffs. The other handoff was in Review.
        approvals["auto"] = 4
        approvals["review"] = 1
        approvals["reviewing"] = 1
        approvals["waiting"] = 2
        approvals["reached_person"] = 3
        approvals["autonomy"] = ["numerator": 1, "denominator": 3]
        approvals["intervention"] = ["numerator": 2, "denominator": 3]
        approvals["oldest_review_age_secs"] = 40
        approvals["oldest_wait_age_secs"] = 0
        approvals["answer_expired"] = 1
        approvals["untimed"] = 2
        approvals["review_ms"] = ["count": 3, "p50": 20, "p95": 55]
        approvals["auto_review_ms"] = ["count": 1, "p50": 55, "p95": 55]
        approvals["queue_ms"] = ["count": 3, "p50": 0, "p95": 1]
        approvals["lookup_ms"] = ["count": 2, "p50": 2, "p95": 3]
        approvals["judge_ms"] = ["count": 2, "p50": 10, "p95": 42]
        approvals["verdict_delivery_ms"] = ["count": 1, "p50": 1, "p95": 1]
        approvals["verdict_to_write_ms"] = ["count": 1, "p50": 5, "p95": 5]
        approvals["request_to_write_ms"] = ["count": 1, "p50": 50, "p95": 50]
        approvals["acceptance_ms"] = ["count": 1, "p50": 5, "p95": 5]
        approvals["withdrawn_ms"] = ["count": 0, "p50": NSNull(), "p95": NSNull()] as Object
        edit(&approvals)
        current["approvals"] = approvals
        development["current"] = current
        if let comparison {
            development["previous"] = ["build": "older", "observations": 32] as Object
            development["comparisons"] = [comparison]
        }
        root["development"] = development
        return try LocalHealthReport.read(JSONSerialization.data(withJSONObject: root))
    }

    // spec[verify health.review.outcomes] spec[verify health.sample.evidence]
    func testAutoHandoffsAndEachMeasuredIntervalKeepTheirOwnCounts() throws {
        let value = try report()
        let window = value.development.current
        let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(window, for: .session("one")))
        XCTAssertEqual(data.handoffs, .init("Handed to you in Auto", "2 of 3 · 66.7%"))
        XCTAssertEqual(data.reviewTime, .init("Review time", "20 ms median · 55 ms p95 · 3 samples"))
        XCTAssertEqual(data.untimed, .init("Without a review time", "2 of 5 requests"))
        XCTAssertEqual(data.observations, [
            .init("Oldest review observation", "40 s old"),
            .init("Oldest wait observation", "0 s old"),
            .init("Expired before Enter", "1")
        ])
        XCTAssertEqual(data.intervals, [
            .init("Approved in Auto", "55 ms · 1 sample"),
            .init("Queue", "0 ms median · 1 ms p95 · 3 samples"),
            .init("Harness lookup", "2 ms median · 3 ms p95 · 2 samples"),
            .init("Judge and retries", "10 ms median · 42 ms p95 · 2 samples"),
            .init("Verdict delivery", "1 ms · 1 sample"),
            .init("Verdict to Enter", "5 ms · 1 sample"),
            .init("Request to Enter", "50 ms · 1 sample"),
            .init("Client acceptance", "5 ms · 1 sample"),
            .init("Handoff to answer", "1500 ms · 1 sample")
        ])
        XCTAssertNil(LocalHealthReport.ApprovalTiming(window, for: .mission("one")))
        XCTAssertNil(LocalHealthReport.ApprovalTiming(window, for: .harness("one")))
        XCTAssertEqual(window.timings(includingApprovals: false),
                       window.timing.filter { !["Review time", "Escalation to answer"].contains($0.label) })
    }

    // spec[verify health.review.outcomes] spec[verify health.sample.evidence]
    func testClientAcceptanceCannotOutnumberApprovedRequests() throws {
        let sample = try report { a in
            // Enter can be written twice even when the client accepts only one answer.
            a["approved"] = 1
            a["request_to_write_ms"] = ["count": 2, "p50": 21, "p95": 48]
            a["acceptance_ms"] = ["count": 2, "p50": 5, "p95": 5]
        }
        for target in [LocalHealthContext.Target.mac, .session("one")] {
            let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(sample.development.current, for: target))
            XCTAssertFalse(data.intervals.contains { $0.label == "Client acceptance" })
            XCTAssertTrue(data.intervals.contains(.init("Request to Enter", "21 ms median · 48 ms p95 · 2 samples")))
        }
    }

    // spec[verify health.measurement.content]
    func testUnobservedOrInconsistentTimesDoNotBecomeZero() throws {
        let sample = try report { a in
            a["intervention"] = ["numerator": 1, "denominator": 3]
            a["queue_ms"] = ["count": 0, "p50": 0, "p95": 0]
            a["lookup_ms"] = nil
            a["judge_ms"] = ["count": 2, "p50": 6, "p95": 5]
            a["verdict_delivery_ms"] = ["count": 1, "p50": 0]
            a["verdict_to_write_ms"] = ["count": 6, "p50": 10, "p95": 12]
            a["request_to_write_ms"] = ["count": 1, "p50": 2, "p95": 3]
            a["acceptance_ms"] = ["count": 0]
            a["auto_review_ms"] = ["count": 0]
            a["person_ms"] = ["count": 0]
            a["withdrawn"] = 1
            a["withdrawn_ms"] = ["count": 1, "p50": 0, "p95": 0]
            a["reviewing"] = 0
            a["waiting"] = 0
            a["answer_expired"] = 0
            a["unknown_stage"] = "private text"
        }
        let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(sample.development.current, for: .mac))
        XCTAssertNil(data.handoffs)
        XCTAssertEqual(data.intervals, [.init("Request to withdrawal", "0 ms · 1 sample")])
        XCTAssertTrue(data.observations.isEmpty)
        let draft = try XCTUnwrap(sample.draft(for: .mac))
        XCTAssertFalse(draft.contains("private text"))
        XCTAssertFalse(draft.contains("Request to withdrawal"))
    }

    // spec[verify health.review.outcomes]
    func testOlderHealthAndEmptyHandoffDenominatorsKeepTheOriginalEvidence() throws {
        let old = try LocalHealthReport.read(LocalHealthExample.data).development.current
        XCTAssertNil(LocalHealthReport.ApprovalTiming(old, for: .mac))
        XCTAssertTrue(old.timing.contains { $0.label == "Review time" })
        for share in [["numerator": 0, "denominator": 0], ["numerator": 2, "denominator": 1],
                      ["numerator": 2, "denominator": 5]] {
            let value = try report { $0["intervention"] = share }
            let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(value.development.current, for: .mac))
            XCTAssertNil(data.handoffs)
        }
        let noHandoffs = try report { a in
            a["autonomy"] = ["numerator": 1, "denominator": 1]
            a["intervention"] = ["numerator": 0, "denominator": 1]
        }
        let zero = try XCTUnwrap(LocalHealthReport.ApprovalTiming(noHandoffs.development.current, for: .mac))
        XCTAssertEqual(zero.handoffs?.value, "0 of 1 · 0%")
        let noSamples = try report { a in
            a["review_ms"] = ["count": 0]
            a["untimed"] = 5
        }
        let timing = try XCTUnwrap(LocalHealthReport.ApprovalTiming(noSamples.development.current, for: .mac))
        XCTAssertEqual(timing.untimed?.value, "5 of 5 requests")
        XCTAssertNil(timing.reviewTime)
        XCTAssertFalse(timing.intervals.contains { $0.label == "Approved in Auto" })
        let inconsistent = try report { $0["untimed"] = 4 }
        let gaps = try XCTUnwrap(LocalHealthReport.ApprovalTiming(inconsistent.development.current, for: .mac))
        XCTAssertNil(gaps.untimed)
        XCTAssertNil(gaps.reviewTime)
        XCTAssertFalse(gaps.intervals.contains { $0.label == "Approved in Auto" })
    }

    // spec[verify health.development.revisions]
    func testAutomaticReviewComparesOnlyMatchedMedianTimes() throws {
        var comparison: Object = ["metric": "auto_review_latency", "per_build": 19, "previous": 10,
                                  "current": 500, "signal": "too_few", "unit": "median_ms"]
        let early = try report(comparison: comparison)
        XCTAssertEqual(early.development.comparisonNotes, [.init("Approved in Auto", "Too few samples · 19 per build")])
        comparison["signal"] = "review"
        XCTAssertTrue(try report(comparison: comparison).development.comparisonNotes.isEmpty)
        comparison["per_build"] = 20
        let matched = try report(comparison: comparison)
        XCTAssertEqual(matched.development.comparisonNotes, [
            .init("Approved in Auto", "Review · 10 ms median to 500 ms median · 20 per build")
        ])
        comparison["unit"] = "failure_percent"
        XCTAssertTrue(try report(comparison: comparison).development.comparisonNotes.isEmpty)
    }

    // spec[verify health.review.outcomes] spec[verify health.development.revisions]
    func testMatchedAutoHandoffsAreSeparateFromReviewErrors() throws {
        let handoffs: Object = [
            "metric": "auto_review_intervention", "unit": "intervention_percent",
            "per_build": 20, "previous": 80, "current": 30, "signal": "improved"
        ]
        let errors: Object = [
            "metric": "auto_review_failure", "unit": "failure_percent",
            "per_build": 20, "previous": 5, "current": 5, "signal": "overlap"
        ]
        let sample = try matched([handoffs, errors])
        XCTAssertEqual(sample.development.comparisonNotes, [
            .init("Handed to you in Auto", "Improved · 80% to 30% · 20 per build"),
            .init("Automatic review errors", "Ranges overlap · 5% to 5% · 20 per build")
        ])
        let older = try matched([errors])
        XCTAssertEqual(older.development.comparisonNotes, [
            .init("Automatic review errors", "Ranges overlap · 5% to 5% · 20 per build")
        ])
        XCTAssertEqual(sample.draft(for: .mac), older.draft(for: .mac))
        XCTAssertTrue(try matched([]).development.comparisonNotes.isEmpty)
        XCTAssertTrue(try matched([handoffs], previous: nil).development.comparisonNotes.isEmpty)
        XCTAssertTrue(try matched([handoffs], previous: 19).development.comparisonNotes.isEmpty)
        var overcount = handoffs
        overcount["per_build"] = 21
        XCTAssertTrue(try matched([overcount]).development.comparisonNotes.isEmpty)
    }

    // spec[verify health.sample.evidence] spec[verify health.development.revisions]
    func testAutoHandoffRatesRequireMatchedCountsAndPercentages() {
        func note(_ signal: String, _ previous: Double, _ current: Double,
                  count: UInt64 = 20, unit: String = "intervention_percent") -> LocalHealthReport.Row? {
            LocalHealthReport.Comparison(metric: "auto_review_intervention", signal: signal, unit: unit,
                                         perBuild: count, previous: previous, current: current).note
        }
        XCTAssertEqual(note("review", 0, 100)?.value, "Review · 0% to 100% · 20 per build")
        XCTAssertEqual(note("overlap", 5, 5)?.value, "Ranges overlap · 5% to 5% · 20 per build")
        XCTAssertEqual(note("too_few", 100, 0, count: 19)?.value, "Too few samples · 19 per build")
        for unit in ["failure_percent", "median_ms", "", "percent"] {
            XCTAssertNil(note("review", 0, 100, unit: unit))
        }
        for value in [-1, 101, Double.infinity, Double.nan] {
            XCTAssertNil(note("overlap", 5, value))
            XCTAssertNil(note("overlap", value, 5))
        }
        XCTAssertNil(note("too_few", 0, 100, count: 0))
        XCTAssertNil(note("too_few", 0, 100))
        XCTAssertNil(note("review", 0, 100, count: 19))
        XCTAssertNil(note("improved", 0, 100))
        XCTAssertNil(note("review", 100, 0))
        XCTAssertNil(note("unknown", 0, 100))
    }

    // spec[verify health.review.outcomes] spec[verify health.development.revisions]
    func testWithdrawalsUseClosedAutoRequestsAndStagesCoverEveryMode() throws {
        let rate: Object = ["metric": "auto_review_withdrawal", "unit": "withdrawal_percent",
                            "per_build": 20, "previous": 80, "current": 10, "signal": "improved"]
        let sample = try matched([rate]) { a in
            // Two of the 20 closed Auto requests and one request in Review were withdrawn.
            a["review"] = 1
            a["reviewing"] = 1
            a["answered"] = 4
            a["withdrawn"] = 3
            a["withdrawal"] = ["numerator": 2, "denominator": 20]
            a["withdrawn_at"] = ["after_write": 2, "after_handoff": 1]
        }
        for scope in [LocalHealthContext.Target.mac, .session("selected")] {
            let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(sample.development.current, for: scope))
            XCTAssertEqual(data.withdrawals, .init("Withdrawn in Auto", "2 of 20 closed · 10%"))
            XCTAssertTrue(data.observations.contains(.init("Withdrawals across all modes", "2 after Enter · 1 after handoff")))
            let draft = try XCTUnwrap(sample.draft(for: scope))
            XCTAssertFalse(draft.contains("after Enter"))
            XCTAssertFalse(draft.contains("Withdrawn in Auto"))
        }
        XCTAssertEqual(sample.development.comparisonNotes, [
            .init("Withdrawn in Auto", "Improved · 80% to 10% · 20 per build")
        ])
        XCTAssertTrue(try matched([rate]).development.comparisonNotes.isEmpty)
    }

    // spec[verify health.review.outcomes] spec[verify health.measurement.content]
    func testClosingEventsDescribeTheSameWithdrawalsAndStayOutOfOptimizationDrafts() throws {
        let sample = try matched([]) { a in
            a["review"] = 1
            a["withdrawn"] = 3
            a["withdrawn_at"] = ["after_write": 2, "after_handoff": 1]
            a["withdrawn_on"] = ["menu_disappeared": 1, "client_exited": 1, "unmeasured": 1]
        }
        let window = sample.development.current
        for target in [LocalHealthContext.Target.mac, .session("selected")] {
            let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(window, for: target))
            XCTAssertEqual(data.observations, [
                .init("Withdrawals across all modes", "2 after Enter · 1 after handoff"),
                .init("Closing events for those requests", "Menu disappeared (1) · Client exited (1) · No closing event recorded (1)")
            ])
            let draft = try XCTUnwrap(sample.draft(for: target))
            XCTAssertFalse(draft.contains("Menu disappeared"))
            XCTAssertFalse(draft.contains("Client exited"))
        }
        XCTAssertNil(LocalHealthReport.ApprovalTiming(window, for: .mission("one")))
        XCTAssertNil(LocalHealthReport.ApprovalTiming(window, for: .harness("one")))
    }

    // spec[verify health.review.outcomes]
    func testEventsSurviveAnUnknownWithdrawalStage() throws {
        let sample = try matched([]) { a in
            a["withdrawn"] = 6
            a["withdrawn_at"] = ["unknown stage": 6]
            a["withdrawn_on"] = ["client_moved_on": 1, "different_request": 1, "other_dialog": 1,
                                 "client_switched": 1, "interrupted": 1, "session_ended": 1]
        }
        let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(sample.development.current, for: .mac))
        let expected = "Client moved on (1) · Another request appeared (1) · Another dialog appeared (1) · "
            + "Session switched clients (1) · Session ended without a complete screen (1) · "
            + "Session ended before a final report (1)"
        XCTAssertEqual(data.observations, [.init("Withdrawal events across all modes", expected)])
    }

    // spec[verify health.review.outcomes] spec[verify health.sample.evidence]
    func testClosingEventsRequireACompleteKnownBreakdown() throws {
        for events: [String: UInt64]? in [
            nil, [:], ["unmeasured": 2], ["client_exited": 1], ["client_exited": 3],
            ["client_exited": 1, "interrupted": .max], ["private content": 1, "client_exited": 1]
        ] {
            let sample = try matched([]) { a in
                a["withdrawn"] = 2
                a["withdrawn_at"] = ["in_review": 2]
                a["withdrawn_on"] = events
            }
            let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(sample.development.current, for: .mac))
            XCTAssertEqual(data.observations, [.init("Withdrawals across all modes", "2 in review")])
            XCTAssertFalse(try XCTUnwrap(sample.draft(for: .mac)).contains("private content"))
        }
    }

    // spec[verify health.review.outcomes] spec[verify health.development.revisions]
    func testWithdrawalComparisonsRequireMeasuredAndConsistentClosures() throws {
        let rate: Object = ["metric": "auto_review_withdrawal", "unit": "withdrawal_percent",
                            "per_build": 20, "previous": 95, "current": 0, "signal": "improved"]
        func fixture(_ edit: (inout Object) -> Void = { _ in }, change: Object = [:]) throws -> LocalHealthReport.Development {
            try matched([rate.merging(change) { _, new in new }]) { a in
                a["answered"] = 6
                a["withdrawal"] = ["numerator": 0, "denominator": 20]
                edit(&a)
            }.development
        }
        let zero = try fixture()
        let timing = try XCTUnwrap(LocalHealthReport.ApprovalTiming(zero.current, for: .mac))
        XCTAssertEqual(timing.withdrawals, .init("Withdrawn in Auto", "0 of 20 closed · 0%"))
        XCTAssertEqual(zero.comparisonNotes.count, 1)
        for bad in [
            try fixture { $0["withdrawal"] = ["numerator": 0, "denominator": 21] },
            try fixture { $0["withdrawal"] = ["numerator": 1, "denominator": 20] },
            try fixture { $0["approved"] = UInt64.max },
            try fixture { $0["waiting"] = 2 },
            try fixture { $0["withdrawal"] = nil }
        ] {
            XCTAssertNil(LocalHealthReport.ApprovalTiming(bad.current, for: .mac)?.withdrawals)
            XCTAssertTrue(bad.comparisonNotes.isEmpty)
        }
        for change: Object in [
            ["unit": "intervention_percent"], ["per_build": 21], ["signal": "review"], ["current": 101]
        ] {
            XCTAssertTrue(try fixture(change: change).comparisonNotes.isEmpty)
        }
    }

    // spec[verify health.review.outcomes] spec[verify health.sample.evidence]
    func testUnknownOrInconsistentWithdrawalStagesDoNotBecomeEvidence() throws {
        for stages: [String: UInt64] in [
            ["private content": 1], ["after_write": 2], ["after_write": 1, "after_verdict": .max],
            ["in_review": 1, "private content": 1], [:]
        ] {
            let sample = try matched([]) { a in
                a["withdrawn"] = 1
                a["withdrawn_at"] = stages
            }
            let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(sample.development.current, for: .mac))
            XCTAssertFalse(data.observations.contains { $0.label == "Withdrawals across all modes" })
            XCTAssertFalse(try XCTUnwrap(sample.draft(for: .mac)).contains("private content"))
        }
    }

    // spec[verify health.development.revisions] spec[verify health.review.outcomes]
    func testMatchedRatesMustBePossibleSubsetsOfMeasuredDecisions() throws {
        func notes(_ count: Int, _ before: Double, _ after: Double, handoff: Bool = false) throws -> [LocalHealthReport.Row] {
            let rate: Object = ["metric": handoff ? "auto_review_intervention" : "auto_review_withdrawal",
                                "unit": handoff ? "intervention_percent" : "withdrawal_percent",
                                "per_build": count, "previous": before, "current": after,
                                "signal": count < 20 ? "too_few" : "overlap"]
            return try matched([rate]) { a in
                // Six of 24 closed requests were withdrawn. Six of 20 decisions reached the person.
                a["auto"] = 24
                a["answered"] = 4
                a["withdrawn"] = 6
                a["withdrawal"] = ["numerator": 6, "denominator": 24]
            }.development.comparisonNotes
        }
        XCTAssertEqual(try notes(20, 10, 10).count, 1)
        XCTAssertEqual(try notes(20, 30, 30).count, 1)
        XCTAssertEqual(try notes(24, 100.0 * 2.0 / 24.0, 25).count, 1)
        XCTAssertTrue(try notes(20, 10, 5).isEmpty)
        XCTAssertTrue(try notes(20, 20, 35).isEmpty)
        XCTAssertTrue(try notes(20, 10, 12.5).isEmpty)
        XCTAssertTrue(try notes(20, 12.5, 10).isEmpty)
        XCTAssertTrue(try notes(20, 30, 100, handoff: true).isEmpty)
        XCTAssertEqual(try notes(10, 100, 60, handoff: true).count, 1)
    }

    // spec[verify health.review.outcomes] spec[verify health.sample.evidence]
    func testUnreadableHandoffsExplainWhatWasVisibleWithoutChangingTheDraft() throws {
        func sample(_ details: Object?) throws -> LocalHealthReport {
            try matched([]) { a in
                a["causes"] = ["unreadable": 5, "timeout": 1]
                a["unreadable_by_reason"] = details
            }
        }
        let prior = try sample(nil)
        let report = try sample(["wrap_limit": 2, "hidden_lines": 1, "other": 1, "unmeasured": 1])
        let window = report.development.current
        for target in [LocalHealthContext.Target.mac, .session("selected")] {
            let earlier = try XCTUnwrap(LocalHealthReport.ApprovalTiming(prior.development.current, for: target))
            let current = try XCTUnwrap(LocalHealthReport.ApprovalTiming(window, for: target))
            let reasons = current.observations.filter { $0.label == "Unreadable requests" }
            XCTAssertEqual(reasons, [.init("Unreadable requests",
                                           "Ambiguous line breaks (2) · Hidden lines (1) · Other reasons (1) · No detail recorded (1)")])
            XCTAssertEqual(current.handoffs, earlier.handoffs)
            XCTAssertEqual(try XCTUnwrap(report.draft(for: target)), try XCTUnwrap(prior.draft(for: target)))
        }
        XCTAssertNil(LocalHealthReport.ApprovalTiming(window, for: .mission("selected")))
        XCTAssertNil(LocalHealthReport.ApprovalTiming(window, for: .harness("selected")))
    }

    // spec[verify health.sample.evidence]
    func testEachApprovalDetailNeedsItsOwnCompleteCount() throws {
        for reasons: Any in [
            ["hidden_lines": 1], ["other": 3], ["unmeasured": 2],
            ["wrap_limit": 2, "unknown": 0], ["unknown": 2],
            ["wrap_limit": UInt64.max], ["hidden_lines": -1],
            ["other": "private content"], "private content", NSNull()
        ] {
            let sample = try matched([]) { a in
                a["causes"] = ["unreadable": 2]
                a["unreadable_by_reason"] = reasons
                a["withdrawn"] = 1
                a["withdrawn_at"] = ["after_handoff": 1]
                a["withdrawn_on"] = "private content"
            }
            let data = try XCTUnwrap(LocalHealthReport.ApprovalTiming(sample.development.current, for: .mac))
            XCTAssertEqual(data.observations, [.init("Withdrawals across all modes", "1 after handoff")])
            XCTAssertFalse(try XCTUnwrap(sample.draft(for: .mac)).contains("private content"))
        }
    }

    private func matched(_ comparisons: [Object], previous: Int? = 32,
                         _ edit: (inout Object) -> Void = { _ in }) throws -> LocalHealthReport {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: LocalHealthExample.data) as? Object)
        var dev = try XCTUnwrap(root["development"] as? Object)
        var current = try XCTUnwrap(dev["current"] as? Object)
        var approvals = try XCTUnwrap(current["approvals"] as? Object)
        // Six handoffs and 14 approvals count. Outstanding requests and other modes do not.
        approvals["auto"] = 21
        approvals["approved"] = 14
        approvals["reached_person"] = 6
        approvals["autonomy"] = ["numerator": 14, "denominator": 20]
        approvals["intervention"] = ["numerator": 6, "denominator": 20]
        edit(&approvals)
        current["observations"] = 32
        current["approvals"] = approvals
        dev["current"] = current
        dev["previous"] = previous.map { ["build": "older", "observations": $0] as Object }
        dev["comparisons"] = comparisons
        root["development"] = dev
        return try LocalHealthReport.read(JSONSerialization.data(withJSONObject: root))
    }

    private func element(_ item: NSObject, _ id: String, depth: Int = 0) -> AnyObject? {
        guard depth < 24 else { return nil }
        let node = item as AnyObject
        if node.accessibilityIdentifier?() == id { return item }
        let value = NSSelectorFromString("accessibilityValue")
        if item.responds(to: value),
           let text = item.perform(value)?.takeUnretainedValue() as? String, text.contains(id) { return item }
        let selector = NSSelectorFromString("accessibilityChildren")
        guard item.responds(to: selector),
              let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { return nil }
        for case let child as NSObject in children {
            if let found = element(child, id, depth: depth + 1) { return found }
        }
        return nil
    }

    // spec[verify health.review.outcomes]
    func testApprovalDetailsStartClosedForThisMacAndTheSelectedSession() async throws {
        _ = NSApplication.shared
        let value = try report { approvals in
            approvals["causes"] = ["unreadable": 3]
            approvals["unreadable_by_reason"] = ["wrap_limit": 2, "hidden_lines": 1]
        }
        let detail = try XCTUnwrap(LocalHealthReport.ApprovalTiming(value.development.current, for: .mac))
        XCTAssertEqual(detail.observations.first { $0.label == "Unreadable requests" }?.value,
                       "Ambiguous line breaks (2) · Hidden lines (1)")
        for target in [LocalHealthContext.Target.mac, .session("selected")] {
            let content = LocalHealthContent(report: value, target: target, refresh: { XCTFail("Opening details triggered a read") })
            let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
            let frame = NSRect(x: 0, y: 0, width: 340, height: 1_400)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.frame = frame
            host.layoutSubtreeIfNeeded()
            let ready = ContinuousClock.now + .seconds(2)
            while element(host, "vapor.health.approvals") == nil, ContinuousClock.now < ready {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            let toggle = try XCTUnwrap(element(host, "vapor.health.approvals"))
            XCTAssertNil(element(host, "vapor.health.approvals.intervals"))
            XCTAssertNil(element(host, "Hidden lines (1)"))
            XCTAssertEqual(toggle.accessibilityPerformPress?(), true)
            let until = ContinuousClock.now + .seconds(2)
            while element(host, "vapor.health.approvals.intervals") == nil, ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertNotNil(element(host, "vapor.health.approvals.intervals"))
            XCTAssertNotNil(element(host, "Ambiguous line breaks (2)"))
            XCTAssertNotNil(element(host, "Hidden lines (1)"))
            XCTAssertFalse(window.isVisible)
        }
    }
}
