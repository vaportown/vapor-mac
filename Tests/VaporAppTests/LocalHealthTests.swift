// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import XCTest
@testable import VaporApp

enum DisabledHealthHistory: CaseIterable {
    case empty, current, otherBuild, previous, comparison

    func report() throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: LocalHealthExample.data) as? [String: Any])
        var development = try XCTUnwrap(root["development"] as? [String: Any])
        func clearCounts(_ value: Any) -> Any {
            if let object = value as? [String: Any] { return object.mapValues(clearCounts) }
            if value is NSNumber { return 0 }
            return value
        }
        var current = try XCTUnwrap(development["current"] as? [String: Any]).mapValues(clearCounts)
        current["observations"] = self == .current ? 1 : 0
        development["enabled"] = false
        development["current"] = current
        development["other_build_observations"] = self == .otherBuild ? 1 : 0
        development["previous"] = nil
        if self == .previous { development["previous"] = ["build": "older", "observations": 2] as [String: Any] }
        let comparison: [String: Any] = ["metric": "switch_latency", "per_build": 2, "previous": 120, "current": 75,
                                         "signal": "too_few", "unit": "median_ms"]
        development["comparisons"] = self == .comparison ? [comparison] : []
        root["development"] = development
        return try JSONSerialization.data(withJSONObject: root)
    }
}

final class LocalHealthTests: XCTestCase {
    // spec[verify health.delivery.outcomes] spec[verify health.sample.evidence]
    func testHealthV1DistinguishesSubmissionReceiptAndExactClientTiming() throws {
        let report = try LocalHealthReport.read(LocalHealthExample.data)
        let current = report.development.current
        XCTAssertEqual(current.observations, 9)
        XCTAssertEqual(current.attention, [.init("Review errors", "1 of 2 attempts")])
        let timings = Dictionary(uniqueKeysWithValues: current.timing.map { ($0.label, $0.value) })
        XCTAssertEqual(timings["CLI submission to first token"], "603 to 1552 ms · 1 sample")
        XCTAssertEqual(timings["CLI submission to host"], "90 ms · 1 sample")
        XCTAssertEqual(timings["Host receipt to first token"], "513 to 1462 ms · 1 sample")
        XCTAssertEqual(timings["Client first token"], "213 ms · 1 sample")
        XCTAssertEqual(timings["Escalation to answer"], "1500 ms · 1 sample")
        XCTAssertNil(report.disk)
        let draft = try XCTUnwrap(report.draft(for: .session("private")))
        XCTAssertTrue(draft.contains("603 to 1552 ms"))
        XCTAssertFalse(draft.contains("private"))
        XCTAssertFalse(draft.contains(current.build))
    }

    private let local = RelayConnectionMode.local(.defaultLocal)
    private let online = PoolState(connection: .connected(hasInitialSnapshot: true))

    private func task(host: String? = "here", wrapper: String? = "wrapper", account: String? = "codex:a") -> TaskRecord {
        TaskRecord(id: "different", prompt: "Private prompt", title: "Private title", provider: .codex,
                   cwd: "/private", project: "Sample", rexSession: "main", accountId: account,
                   sessionId: wrapper, state: .working, headline: "Working", createdAtSecs: 2, updatedAtSecs: 3, hostId: host)
    }

    // spec[verify health.development.local]
    func testHealthFollowsTheManagedLocalSelectionAndUsesTheWrapper() throws {
        let scope = try XCTUnwrap(LocalHealthContext.session(task(), mode: local, state: online, daemonHost: "here"))
        XCTAssertEqual(scope.targets.map(\.arguments), [
            ["health", "--json", "--session", "wrapper"],
            ["health", "--json", "--harness", "codex:a"],
            ["health", "--json"]
        ])
        let mission = try XCTUnwrap(LocalHealthContext.mission("mission1", host: "here", mode: local, state: online, daemonHost: "here"))
        XCTAssertEqual(mission.targets.map(\.arguments), [["health", "--json", "--mission", "mission1"], ["health", "--json"]])
        XCTAssertNil(LocalHealthContext.mission("mission1", host: "away", mode: local, state: online, daemonHost: "here"))
        XCTAssertNil(LocalHealthContext.session(task(host: "away"), mode: local, state: online, daemonHost: "here"))
        XCTAssertNil(LocalHealthContext.session(task(), mode: local, state: online, daemonHost: nil))
        XCTAssertNil(LocalHealthContext.session(task(wrapper: nil), mode: local, state: online, daemonHost: "here"))
        for invalid in ["", "--json", "a\nb", String(repeating: "a", count: 513)] {
            XCTAssertNil(LocalHealthContext.mission(invalid, host: "here", mode: local, state: online, daemonHost: "here"))
            XCTAssertNil(LocalHealthContext.session(task(wrapper: invalid), mode: local, state: online, daemonHost: "here"))
        }
        XCTAssertEqual(LocalHealthContext.session(task(account: nil), mode: local, state: online, daemonHost: "here")?.targets.count, 2)
        XCTAssertNotEqual(LocalHealthContext.session(task(account: "codex:b"), mode: local, state: online, daemonHost: "here"), scope)
    }

    func testFailedDispatchCannotPointAtAnotherHostsMeasurements() {
        func context(_ host: String?, connection: String?, phase: PendingDispatch.Phase = .failed("timeout", .timedOut)) -> LocalHealthContext? {
            let row = PendingDispatch(prompt: "Private", composerText: "Private", project: nil, provider: .codex,
                                      hostId: host, connection: connection, createdAtSecs: 1, phase: phase)
            return LocalHealthContext.dispatch(row, mode: local, state: online, daemonHost: "here")
        }
        XCTAssertEqual(context("here", connection: local.connectionKey)?.targets, [.mac])
        XCTAssertNil(context("away", connection: local.connectionKey))
        XCTAssertNil(context(nil, connection: nil))
        XCTAssertNil(context(nil, connection: "relay:elsewhere"))
        XCTAssertNil(context(nil, connection: local.connectionKey, phase: .queued))
    }

    func testRelayCustomEndpointsAndStaleOnlineFlagsCannotSupplyLocalMeasurements() throws {
        let custom = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:9898"))
        let relay = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "synthetic")
        for mode in [relay, .local(custom)] {
            XCTAssertNil(LocalHealthContext.installation(mode: mode, state: online, daemonHost: "here"))
            XCTAssertNil(LocalHealthContext.session(task(), mode: mode, state: online, daemonHost: "here"))
        }
        for state in [PoolState(), PoolState(connection: .connecting), PoolState(connection: .connected(hasInitialSnapshot: false)),
                      PoolState(connection: online.connection, selectedHostId: "away")] {
            XCTAssertNil(LocalHealthContext.session(task(), mode: local, state: state, daemonHost: "here"))
        }
        XCTAssertNil(LocalHealthContext.installation(mode: local, state: PoolState(selectedHostId: "away"), daemonHost: "here"))
        XCTAssertNotNil(LocalHealthContext.installation(mode: local, state: PoolState(), daemonHost: nil))
    }

    // A wire fixture built independently of the Decodable types. Match the local CLI's version 1 report.
    private func fixture(enabled: Bool = true, count: Int = 19, upperCount: Int = 3, version: Int = 1) throws -> Data {
        func time(_ n: Int, _ median: Int, _ p95: Int) -> [String: Int] { ["count": n, "p50": median, "p95": p95] }
        let noTime = ["count": 0]
        let approvals: [String: Any] = [
            "auto": 3, "review": 1, "off": 0, "waiting": 2, "failed": 1, "reached_person": 3,
            "answered": 1, "approved": 1, "withdrawn": 0, "declined": 0,
            "autonomy": ["numerator": 1, "denominator": 3], "review_ms": noTime, "person_ms": time(1, 555, 555)
        ]
        let dispatches: [String: Any] = [
            "attached": 0, "output": 3, "failed": 1, "rejected": 2, "unconfirmed": 1, "wrapper_ms": noTime,
            "first_model_output_lower_ms": time(3, 100, 600), "first_model_output_upper_ms": time(upperCount, 140, 760)
        ]
        let current: [String: Any] = [
            "build": "1.2.3@local", "observations": count, "approvals": approvals, "dispatches": dispatches,
            "switches": ["failed": 1, "unconfirmed": 2, "exhausted": 0, "continued": 1,
                         "continued_ms": time(1, 75, 75)] as [String: Any],
            "account_changes": ["failed": 0, "wrong_account": 1, "unconfirmed": 0, "refused": 1],
            "output": ["first_token_ms": time(2, 75, 80), "tokens_per_second": time(1, 10, 10)],
            "work": ["tool_ms": 10, "model_ms": 20, "unknown_ms": 30],
            "fuel": ["system_microfuel": 15, "user_microfuel": 100, "unknown_microfuel": 25],
            "secret": "Private prompt"
        ]
        let comparison: [String: Any] = ["metric": "switch_latency", "per_build": 2, "previous": 120, "current": 75,
                                         "signal": "too_few", "unit": "median_ms"]
        let development: [String: Any] = [
            "enabled": enabled, "at_secs": 1_780_000_000, "retention_secs": 604_800, "max_observations": 8_192,
            "current": current, "previous": ["build": "1.2.2@local", "observations": 21] as [String: Any],
            "comparisons": [comparison], "other_build_observations": 1
        ]
        let disk: [String: Any] = ["available_bytes": 0, "total_bytes": 1_000, "location": "existing_ancestor"]
        let host: [String: Any] = ["version": 1, "observed_at_unix_ms": 1_780_000_000_000, "vapor_data_filesystem": disk]
        return try JSONSerialization.data(withJSONObject: ["version": version, "host": host, "development": development])
    }

    // spec[verify health.delivery.outcomes] spec[verify health.review.outcomes] spec[verify health.sample.evidence]
    func testTimeBoundsOutcomeLabelsAndDraftOnlyContainApprovedEvidence() throws {
        let report = try LocalHealthReport.read(fixture())
        let current = report.development.current
        XCTAssertEqual(current.hostLatency, "100 to 140 ms median · 600 to 760 ms p95 · 3 samples")
        XCTAssertEqual(current.output.firstTokenMs.timing, "75 ms median · 80 ms p95 · 2 samples")
        XCTAssertNil(current.approvals.reviewMs.timing)
        XCTAssertNil(try LocalHealthReport.read(fixture(upperCount: 2)).development.current.hostLatency)
        XCTAssertEqual(current.attention.first?.label, "Last seen waiting for a person")
        XCTAssertEqual(current.attention.first?.value, "2")
        XCTAssertEqual(current.attention.first { $0.label == "Failed dispatches" }?.value, "1")
        XCTAssertTrue(report.disk?.label.contains("parent") == true)
        XCTAssertNotNil(report.disk?.value)
        let draft = try XCTUnwrap(report.draft(for: .session("private-session")))
        for secret in ["Private prompt", "private-session", "1.2.3@local", "1.2.2@local", "disk"] {
            XCTAssertFalse(draft.contains(secret))
        }
        XCTAssertTrue(draft.contains("100 to 140 ms"))
        XCTAssertTrue(draft.contains("75 ms"))
        XCTAssertTrue(draft.contains("555 ms"))
        XCTAssertTrue(draft.contains("19 observations"))
        XCTAssertTrue(report.development.comparisonNotes.first?.value.contains("Too few") == true)
    }

    // spec[verify health.development.revisions] spec[verify health.measurement.content]
    func testDisabledEmptyOversizedAndFutureReportsHaveNoOptimizationDraft() throws {
        for report in [try LocalHealthReport.read(fixture(enabled: false)), try LocalHealthReport.read(fixture(count: 0))] {
            XCTAssertNil(report.draft(for: .mac))
            XCTAssertFalse(report.hasEvidence)
        }
        XCTAssertThrowsError(try LocalHealthReport.read(fixture(version: 2)))
        XCTAssertThrowsError(try LocalHealthReport.read(fixture(count: 8_193)))
        XCTAssertThrowsError(try LocalHealthReport.read(Data(repeating: 0, count: 300_000)))
    }

    // spec[verify health.development.local]
    @MainActor
    func testOnlyAnEmptyHistoryConfirmsStopAndErase() async throws {
        let reader = LocalHealthReader()
        for history in DisabledHealthHistory.allCases {
            let off = try history.report()
            await reader.read(.mac) { _ in LocalHealthExample.data }
            var commands = [[String]]()
            await reader.changeCapture(false) { arguments in
                commands.append(arguments)
                return arguments == ["health", "--json"] ? off : Data()
            }
            XCTAssertEqual(commands, [["health", "development", "off"], ["health", "--json"]])
            XCTAssertFalse(reader.changing)
            if history == .empty {
                XCTAssertEqual(reader.report?.development.enabled, false)
                XCTAssertFalse(reader.failed || reader.changeUnconfirmed)
                await reader.changeCapture(true) { args in args == ["health", "--json"] ? LocalHealthExample.data : Data() }
                XCTAssertEqual(reader.report?.development.enabled, true)
                XCTAssertEqual(reader.report?.development.current.observations, 9)
            } else {
                XCTAssertTrue(reader.report == nil && reader.failed && reader.changeUnconfirmed, "\(history)")
                await reader.changeCapture(false) { _ in XCTFail("Do not repeat a write"); return Data() }
                await reader.read(.mac) { arguments in
                    XCTAssertEqual(arguments, ["health", "--json"])
                    return off
                }
                XCTAssertTrue(reader.report == nil && reader.failed && !reader.changeUnconfirmed, "\(history)")
            }
        }
    }

    // spec[verify health.development.local]
    @MainActor
    func testLateEraseReadbackCannotReplaceANewerEnabledReport() async throws {
        let reader = LocalHealthReader()
        let off = try DisabledHealthHistory.empty.report()
        await reader.read(.mac) { _ in LocalHealthExample.data }
        await reader.changeCapture(false) { arguments in
            if arguments == ["health", "development", "off"] { return Data() }
            XCTAssertEqual(arguments, ["health", "--json"])
            await reader.read(.mac) { _ in LocalHealthExample.data }
            return off
        }
        XCTAssertEqual(reader.report?.development.enabled, true)
        XCTAssertFalse(reader.failed || reader.changeUnconfirmed || reader.changing)
    }

    // spec[verify health.development.local]
    @MainActor
    func testCaptureChangeReadsBackTheLocalSettingOnceAndDropsStaleResults() async throws {
        let reader = LocalHealthReader()
        let off = try DisabledHealthHistory.empty.report()
        let on = try fixture()
        var calls = [[String]]()
        let reject: LocalHealthReader.Load = { _ in
            XCTFail("Only a change to the visible installation can edit local capture")
            throw CocoaError(.fileReadUnknown)
        }
        await reader.changeCapture(true, using: reject)
        await reader.read(.session("one")) { _ in off }
        await reader.changeCapture(true, using: reject)
        await reader.read(.mac) { _ in off }
        await reader.changeCapture(false, using: reject)
        await reader.changeCapture(true) { args in
            calls.append(args)
            if args == ["health", "development", "on"] {
                XCTAssertTrue(reader.changing)
                XCTAssertNil(reader.report)
                await reader.changeCapture(true, using: reject)
                return Data()
            }
            return on
        }
        XCTAssertEqual(calls, [["health", "development", "on"], ["health", "--json"]])
        XCTAssertEqual(reader.report?.development.enabled, true)
        XCTAssertFalse(reader.changing)
        await reader.changeCapture(false) { args in
            calls.append(args)
            reader.clear()
            return Data()
        }
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.last, ["health", "development", "off"])
        XCTAssertFalse(reader.changing)
        XCTAssertNil(reader.report)
        XCTAssertFalse(reader.failed)
    }

    // spec[verify health.development.local]
    @MainActor
    func testAnUnconfirmedCaptureChangeNeverRepeatsTheWriteOrShowsAnOldReport() async throws {
        let reader = LocalHealthReader()
        let on = try fixture()
        for lostReply in [true, false] {
            await reader.read(.mac) { _ in on }
            var calls = [[String]]()
            await reader.changeCapture(false) { args in
                calls.append(args)
                if lostReply { throw CocoaError(.fileWriteUnknown) }
                return on
            }
            XCTAssertEqual(calls, lostReply ? [["health", "development", "off"]] :
                           [["health", "development", "off"], ["health", "--json"]])
            XCTAssertNil(reader.report)
            XCTAssertFalse(reader.changing)
            XCTAssertTrue(reader.failed)
            XCTAssertTrue(reader.changeUnconfirmed)
            await reader.read(.mac) { args in
                XCTAssertEqual(args, ["health", "--json"])
                return on
            }
            XCTAssertFalse(reader.changeUnconfirmed)
        }
    }

    @MainActor
    func testOneReadPerRequestAndNoScopeFallbackOrLatePrivateResult() async throws {
        let reader = LocalHealthReader()
        let report = try fixture()
        var commands: [[String]] = []
        await reader.read(.mission("mission1")) { command in
            commands.append(command)
            throw CocoaError(.fileReadUnknown)
        }
        XCTAssertEqual(commands, [["health", "--json", "--mission", "mission1"]])
        XCTAssertNil(reader.report)
        XCTAssertTrue(reader.failed)
        await reader.read(.session("first")) { command in
            commands.append(command)
            // A completed read for another scope takes priority over this late reply.
            await reader.read(.mac) { _ in try DisabledHealthHistory.empty.report() }
            return report
        }
        XCTAssertEqual(reader.report?.development.enabled, false)
        XCTAssertFalse(reader.failed)
        await reader.read(.session("first")) { _ in
            reader.clear()
            return report
        }
        XCTAssertNil(reader.report)
        XCTAssertFalse(reader.failed)
    }
}
