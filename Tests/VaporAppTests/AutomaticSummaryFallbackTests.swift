// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp

@MainActor
final class AutomaticSummaryFallbackTests: XCTestCase {
    typealias Model = AutomaticSummaries
    private let read = ["history", "auto-summaries", "status"]
    private let limited = Data(#"{"host_id":"studio","availability":"limited","models":[]}"#.utf8)
    private let ready = Data(#"{"host_id":"studio","availability":"ready","models":[{"model":"claude-sonnet-4-6","efforts":["low","medium"]}]}"#.utf8)

    private func status(_ revision: Int, _ helpers: [String] = [], _ fields: [String: Any] = [:]) throws -> Data {
        let policy: [String: Any] = [
            "enabled": true, "source": "all", "model": "sonnet", "effort": "low",
            "daily_microfuel": 20_000_000, "per_turn_microfuel": 2_000_000,
            "used_microfuel": 2_000_001, "reserved_microfuel": 0, "since": 22,
            "host_id": "studio", "revision": revision, "last_issue": "capacity",
            "last_generated_at_secs": 0, "over_turn_limit": false,
            "fallbacks": helpers, "supported_fallbacks": ["codex", "agy", "opencode"],
            "subscription_estimates": helpers.contains { $0 != "opencode" }
        ]
        return try JSONSerialization.data(withJSONObject: policy.merging(fields) { _, new in new })
    }

    // spec[verify summary.turn.automatic] spec[verify helper.vendor-setting]
    func testBusyClaudeStillAllowsOneExplicitOrderedChoiceAndOfflineWithdrawal() async throws {
        let model = Model(expectedHost: "studio", requiresCatalog: true)
        await model.read { _ in try self.status(4) }
        await model.readModels { _ in self.limited }
        XCTAssertTrue(model.includeOthers)
        XCTAssertTrue(model.backups.isEmpty)
        XCTAssertFalse(model.canSend)
        model.backups = [.opencode, .agy, .codex]
        let change = try XCTUnwrap(model.change(enabled: true))
        let list = ["codex", "agy", "opencode"]
        var calls: [[String]] = []
        let saved = await model.apply(change) { args in
            calls.append(args)
            switch calls.count {
            case 1: return try self.status(4)
            case 2: throw CocoaError(.fileWriteUnknown)
            default: return try self.status(5, list)
            }
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(calls, [read, ["history", "auto-summaries", "on", "--source", "all", "--daily-fuel", "20",
            "--turn-fuel", "2", "--model", "sonnet", "--effort", "low", "--if-host", "studio",
            "--if-revision", "4", "--fallbacks", "codex,agy,opencode"], read])
        XCTAssertEqual(model.policy?.backups, [.codex, .agy, .opencode])
        XCTAssertNil(model.change(enabled: true))
        XCTAssertEqual(model.change(enabled: false)?.arguments, ["off", "--if-host", "studio", "--if-revision", "5"])
        await model.readModels { _ in throw CocoaError(.fileReadUnknown) }
        model.backups.removeAll()
        let clear = try XCTUnwrap(model.change(enabled: true))
        XCTAssertEqual(Array(clear.arguments.suffix(2)), ["--fallbacks", "none"])
        calls.removeAll()
        let revoked = await model.apply(clear) { args in
            calls.append(args)
            return calls.count == 1 ? try self.status(5, list) : try self.status(6)
        }
        XCTAssertTrue(revoked)
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(model.policy?.backups, [])
    }

    // spec[verify helper.no-step-up]
    func testModelSourceAndRecipientConsentAreIndependent() async throws {
        let model = Model()
        await model.read { _ in try self.status(2, [], ["supported_fallbacks": ["agy", "opencode"]]) }
        await model.readModels { _ in self.ready }
        model.daily = "30"
        XCTAssertEqual(model.change(enabled: true)?.arguments.last, "none")
        model.backups = [.codex]
        XCTAssertNil(model.change(enabled: true))
        model.backups = [.opencode]
        XCTAssertEqual(model.change(enabled: true)?.arguments.last, "opencode")
        model.effort = "medium"
        XCTAssertNil(model.change(enabled: true))
        model.effort = "low"
        model.selection = "claude-sonnet-4-6"
        XCTAssertNil(model.change(enabled: true))
        model.selection = "sonnet"
        model.includeOthers = false
        XCTAssertNil(model.change(enabled: true))
        model.resetDraft()
        XCTAssertTrue(model.backups.isEmpty)
        XCTAssertTrue(model.includeOthers)
    }

    func testStaleRecipientOrCapabilityCannotBeSavedOrReapplied() async throws {
        for replacement in [try status(4), try status(3, ["opencode"]),
                            try status(3, ["codex"], ["supported_fallbacks": ["codex"]])] {
            let model = Model()
            await model.read { _ in try self.status(3, ["codex"]) }
            model.backups = [.codex, .agy]
            let change = try XCTUnwrap(model.change(enabled: true))
            let saved = await model.apply(change) { args in
                XCTAssertEqual(args, self.read)
                return replacement
            }
            XCTAssertFalse(saved)
            XCTAssertTrue(model.changedElsewhere)
            let stale = await model.apply(change) { _ in XCTFail("stale decision"); return replacement }
            XCTAssertFalse(stale)
        }
    }

    func testOldClientIgnoringTheListCannotConfirmASave() async throws {
        let model = Model()
        await model.read { _ in try self.status(1) }
        model.backups = [.agy]
        let change = try XCTUnwrap(model.change(enabled: true))
        var sent = false
        let saved = await model.apply(change) { args in
            if args != self.read { XCTAssertFalse(sent); sent = true }
            return try self.status(sent ? 2 : 1)
        }
        XCTAssertFalse(saved)
        XCTAssertTrue(model.changedElsewhere)
        XCTAssertTrue(model.backups.isEmpty)
    }

    func testUnavailableSummaryIsHostWideAndCanHaveFuelRemaining() async throws {
        let model = Model()
        await model.read { _ in try self.status(4, ["codex"], ["last_issue": "unavailable"]) }
        let policy = try XCTUnwrap(model.policy)
        XCTAssertTrue(policy.hasRoomForTurn)
        XCTAssertNil(policy.sourceNotice(for: .codex))
        XCTAssertNil(policy.sourceNotice(for: .claude))
        XCTAssertEqual(policy.lastCheckNotice, Model.Policy.unavailableNotice)
        for issue in ["model", "capacity"] {
            var waiting = policy
            waiting.lastIssue = issue
            XCTAssertTrue(try XCTUnwrap(waiting.lastCheckNotice).contains("No selected helper"))
        }
        await model.read { _ in try self.status(4, ["codex"], ["last_issue": "unavailable", "over_turn_limit": true]) }
        XCTAssertNil(model.policy?.lastCheckNotice)
        XCTAssertEqual(model.policy?.pauseNotice, Model.Policy.overLimitNotice)
    }

    func testRejectsMisleadingStatusAndExplainsAChargeAboveReservation() async throws {
        let model = Model()
        let malformed: [[String: Any]] = [
            ["source": "claude"], ["effort": "high"], ["model": "claude-sonnet-4-6"],
            ["fallbacks": ["codex", "codex"]], ["fallbacks": ["agy", "codex"]],
            ["fallbacks": ["openrouter"]], ["fallbacks": NSNull()], ["supported_fallbacks": ["agy"]],
            ["supported_fallbacks": ["agy", "codex"]], ["subscription_estimates": false],
            ["over_turn_limit": NSNull()]
        ]
        for update in malformed {
            await model.read { _ in try self.status(9, ["codex"], update) }
            XCTAssertTrue(model.failed)
            XCTAssertNil(model.policy)
        }
        await model.read { _ in try self.status(9, ["opencode"], ["over_turn_limit": true]) }
        let policy = try XCTUnwrap(model.policy)
        XCTAssertFalse(policy.hasRoomForTurn)
        XCTAssertGreaterThan(policy.remaining, policy.perTurn)
        XCTAssertTrue(try XCTUnwrap(policy.pauseNotice).contains("midnight UTC"))
        XCTAssertEqual(policy.subscriptionEstimates, false)
    }
}
