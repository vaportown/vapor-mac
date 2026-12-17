// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporUI

@MainActor
final class AutomaticSummaryTests: XCTestCase {
    private let off = Data(#"{"enabled":false,"source":"off","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":0,"since":0}"#.utf8)
    private let on = Data(#"{"enabled":true,"source":"claude","daily_microfuel":20000000,"per_turn_microfuel":2000000,"used_microfuel":0,"since":1}"#.utf8)
    private let read = ["history", "auto-summaries", "status"]

    func testSessionSetupRequiresKnownProviderAndConfirmedLocalHost() {
        func offered(_ provider: ProviderKind, _ host: String?, _ local: String?) -> Bool {
            SessionSummarySetup.offered(provider: provider, host: host, localHost: local, summary: nil)
        }
        XCTAssertTrue(offered(.codex, "mac", "mac"))
        XCTAssertTrue(offered(.antigravity, "mac", "mac"))
        XCTAssertFalse(offered(.antigravity, nil, "mac"))
        XCTAssertFalse(offered(.unknown("pending"), "mac", "mac"))
        XCTAssertFalse(offered(.claude, "mac", nil))
        XCTAssertFalse(offered(.claude, "remote", "mac"))
        XCTAssertFalse(offered(.codex, "\u{00e9}", "e\u{301}"))
    }

    func testSessionExplainsSourceAndRemainingAllowanceWithoutGuessingTurnState() throws {
        let decoder = JSONDecoder()
        let disabled = try decoder.decode(AutomaticSummaries.Policy.self, from: off)
        XCTAssertTrue(disabled.guidance(for: .codex).contains("Off on this Mac"))
        let onlyClaude = try decoder.decode(AutomaticSummaries.Policy.self, from: on)
        XCTAssertTrue(onlyClaude.guidance(for: .codex).contains("Claude Code only"))
        XCTAssertTrue(onlyClaude.guidance(for: .antigravity).contains("Antigravity"))
        XCTAssertTrue(onlyClaude.guidance(for: .claude).contains("new conversations"))
        let empty = AutomaticSummaries.Policy(enabled: true, source: "all", daily: 2_000_000,
                                              perTurn: 2_000_000, used: 1, since: 1)
        XCTAssertTrue(empty.guidance(for: .codex).contains("Waiting for fuel"))
    }

    func testReadingNeverOptsInAndWritesRequireAReviewedPolicy() async throws {
        let model = AutomaticSummaries()
        XCTAssertNil(model.change(enabled: true))
        var calls = [[String]]()
        await model.read { calls.append($0); return self.off }
        XCTAssertEqual(calls, [read])
        XCTAssertFalse(model.includeOthers)
        model.daily = "10001"
        XCTAssertNil(model.allowance)
        model.daily = "20"
        model.perTurn = "21"
        XCTAssertNil(model.change(enabled: true))
        model.perTurn = "2"
        let change = try XCTUnwrap(model.change(enabled: true))
        model.includeOthers = true
        model.daily = "100"
        await model.apply(change) { arguments in
            calls.append(arguments)
            return arguments == self.read ? self.off : self.on
        }
        XCTAssertEqual(calls, [read, read, ["history", "auto-summaries", "on", "--source", "claude",
                                            "--daily-fuel", "20", "--turn-fuel", "2"]])
        XCTAssertEqual(model.policy?.enabled, true)
        XCTAssertFalse(model.includeOthers)
        let stop = try XCTUnwrap(model.change(enabled: false))
        await model.apply(stop) { arguments in
            calls.append(arguments)
            return arguments == self.read ? self.on : self.off
        }
        XCTAssertEqual(calls.last, ["history", "auto-summaries", "off"])
        XCTAssertEqual(model.policy?.enabled, false)
        model.includeOthers = true
        let resume = try XCTUnwrap(model.change(enabled: true))
        await model.apply(resume) { arguments in
            calls.append(arguments)
            if arguments == self.read { return self.off }
            throw CancellationError()
        }
        XCTAssertEqual(calls.last?[4], "all")
        XCTAssertTrue(model.failed)
        XCTAssertNil(model.policy)
        XCTAssertNil(model.change(enabled: true))
        await model.read { _ in self.off }
        XCTAssertFalse(model.failed)
        XCTAssertFalse(model.includeOthers)
    }

    func testActivationDuringAReadOrWriteCoalescesAndNeverRepeatsTheChange() async throws {
        let model = AutomaticSummaries()
        var calls = [[String]]()
        await model.read { arguments in
            calls.append(arguments)
            if calls.count == 1 {
                for _ in 0..<10 { await model.read { _ in XCTFail("Overlapping reads"); return self.on } }
                return self.on
            }
            return self.off
        }
        XCTAssertEqual(calls, [read, read])
        XCTAssertEqual(model.policy?.enabled, false)
        model.includeOthers = true
        model.daily = "30"
        await model.read { _ in self.off }
        XCTAssertTrue(model.includeOthers)
        XCTAssertEqual(model.daily, "30")
        let start = try XCTUnwrap(model.change(enabled: true))
        calls = []
        await model.apply(start) { arguments in
            calls.append(arguments)
            if arguments != self.read {
                XCTAssertNil(model.change(enabled: true))
                await model.apply(start) { _ in XCTFail("Duplicate write"); return self.on }
                await model.read { _ in XCTFail("Overlapping refresh"); return self.off }
                return self.on
            }
            return self.off
        }
        XCTAssertEqual(calls, [read, ["history", "auto-summaries", "on", "--source", "all",
                                      "--daily-fuel", "30", "--turn-fuel", "2"], read])
        XCTAssertTrue(model.changedElsewhere)
        XCTAssertEqual(model.policy?.enabled, false)
        XCTAssertFalse(model.busy)
    }

    func testExternalChangeOrReplacedPolicyCancelsAnObsoleteOptIn() async throws {
        let model = AutomaticSummaries()
        await model.read { _ in self.off }
        let start = try XCTUnwrap(model.change(enabled: true))
        let replaced = Data(#"{"enabled":false,"source":"off","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":1,"since":2}"#.utf8)
        await model.apply(start) { args in
            XCTAssertEqual(args, self.read)
            return replaced
        }
        XCTAssertEqual(model.policy?.since, 2)
        XCTAssertTrue(model.changedElsewhere)
        await model.apply(start) { _ in XCTFail("A retired policy cannot write."); return self.on }
        let another = try XCTUnwrap(model.change(enabled: true))
        await model.apply(another) { args in
            XCTAssertEqual(args, self.read)
            return self.on
        }
        XCTAssertTrue(model.policy?.enabled == true)
    }

    func testHostSupportAndFuelReflectActualAvailability() async throws {
        let pending = DaemonFeatures(version: "0.7.35", features: [], updatePending: .init(version: "0.7.49"), liveSessions: 2)
        let staged = SummaryHostNotice(capabilities: .init(healthVersion: pending.version, features: pending))
        XCTAssertTrue(staged.message.contains("0.7.49"))
        XCTAssertTrue(staged.message.contains("2 sessions"))
        typealias Connection = AutomaticSummarySettings.Connection
        let mac = Connection(host: Array("é".utf8), generation: 0)
        XCTAssertNotEqual(mac, Connection(host: Array("e\u{301}".utf8), generation: 0))
        XCTAssertNotEqual(mac, Connection(host: mac.host, generation: 1))
        let model = AutomaticSummaries()
        await model.read { _ in
            Data(#"{"enabled":true,"source":"all","daily_microfuel":20000000,"per_turn_microfuel":2000000,"used_microfuel":18000001,"since":1}"#.utf8)
        }
        let policy = try XCTUnwrap(model.policy)
        XCTAssertFalse(policy.hasRoomForTurn)
        XCTAssertEqual(policy.fraction, 0.90000005, accuracy: 0.000001)
        await model.read { _ in
            Data(#"{"enabled":false,"source":"all","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":1,"since":2}"#.utf8)
        }
        XCTAssertTrue(model.failed)
        XCTAssertNil(model.change(enabled: true))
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
