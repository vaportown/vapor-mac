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

    private func matched(_ comparisons: [Object], previous: Int? = 32) throws -> LocalHealthReport {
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
        if (item as AnyObject).accessibilityIdentifier?() == id { return item }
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
        let value = try report()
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
            XCTAssertEqual(toggle.accessibilityPerformPress?(), true)
            let until = ContinuousClock.now + .seconds(2)
            while element(host, "vapor.health.approvals.intervals") == nil, ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertNotNil(element(host, "vapor.health.approvals.intervals"))
            XCTAssertFalse(window.isVisible)
        }
    }
}
