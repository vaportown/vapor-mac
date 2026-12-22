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

    private func status(_ revision: UInt64, enabled: Bool = false, effort: String = "low", host: String = "studio") -> Data {
        Data(#"{"enabled":\#(enabled),"source":"\#(enabled ? "all" : "off")","daily_microfuel":\#(enabled ? 20000000 : 0),"per_turn_microfuel":\#(enabled ? 2000000 : 0),"used_microfuel":1800000,"since":\#(revision == 0 ? 0 : 15),"host_id":"\#(host)","revision":\#(revision),"model":"sonnet","effort":"\#(effort)","reserved_microfuel":1000000,"last_generated_at_secs":0,"last_issue":""}"#.utf8)
    }

    private let models = Data(#"{"host_id":"studio","availability":"ready","models":[{"model":"claude-sonnet-4-6","efforts":["low","medium"]}]}"#.utf8)

    // spec[verify summary.turn.automatic] spec[verify helper.no-step-up]
    func testThePersonReviewsTheSelectedRecipientAndEffortBeforeSending() async throws {
        let model = AutomaticSummaries(expectedHost: "studio", requiresCatalog: true)
        await model.read { _ in self.status(0) }
        XCTAssertTrue(model.policy?.undecided == true)
        XCTAssertNil(model.change(enabled: true))
        await model.readModels { args in
            XCTAssertEqual(args, ["history", "auto-summaries", "models"])
            return self.models
        }
        XCTAssertEqual(model.choices, ["low","medium"])
        model.includeOthers = true
        model.effort = "max"
        XCTAssertNil(model.change(enabled: true))
        model.effort = "medium"
        let send = try XCTUnwrap(model.change(enabled: true))
        var calls: [[String]] = []
        let saved = await model.apply(send) { args in
            calls.append(args)
            if calls.count == 1 { return self.status(0) }
            if calls.count == 2 { throw CocoaError(.fileWriteUnknown) }
            return self.status(1,enabled:true,effort:"medium")
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(calls,[read,["history","auto-summaries","on","--source","all","--daily-fuel","20",
            "--turn-fuel","2","--model","sonnet","--effort","medium","--if-host","studio","--if-revision","0"],read])
        XCTAssertNil(model.change(enabled: true))
        XCTAssertEqual(model.policy?.remaining,18_200_000)
        XCTAssertEqual(model.policy?.reserved,1_000_000)
        model.daily = "30"
        let edit = try XCTUnwrap(model.change(enabled: true))
        let applied = await model.apply(edit) { args in
            XCTAssertEqual(args, self.read)
            return self.status(3,enabled:true,effort:"medium")
        }
        XCTAssertFalse(applied)
        XCTAssertTrue(model.changedElsewhere)
        XCTAssertEqual(model.daily, "20")
    }

    func testDeclineAndAnUnknownDecisionAreDifferentAndNeverEnrollTheMac() async throws {
        let model = AutomaticSummaries(expectedHost: "studio",requiresCatalog:true)
        for wrong in [off, Data("{}".utf8), status(0,host:"elsewhere")] {
            await model.read { _ in wrong }
            XCTAssertTrue(model.failed)
            XCTAssertNil(model.policy)
            XCTAssertNil(model.change(enabled:false,decline:true))
        }
        await model.read { _ in self.status(0) }
        await model.readModels { _ in Data(#"{"host_id":"other","availability":"ready","models":[]}"#.utf8) }
        XCTAssertFalse(model.canSend)
        let decline = try XCTUnwrap(model.change(enabled:false,decline:true))
        XCTAssertEqual(decline.arguments, ["off","--if-host","studio","--if-revision","0"])
        var writes = 0
        let saved = await model.apply(decline) { args in
            if args != self.read {
                XCTAssertEqual(args[2],"off")
                writes += 1
            }
            return self.status(UInt64(writes))
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(writes,1)
        XCTAssertFalse(try XCTUnwrap(model.policy).undecided)
        XCTAssertNil(model.change(enabled:false,decline:true))
    }

    // spec[verify helper.vendor-setting]
    func testOldClientCannotSaveANumberedChoiceOrRetryWithoutTheGuard() async throws {
        for enabled in [false, true] {
            let model = AutomaticSummaries(expectedHost: "studio", requiresCatalog: true)
            let value = status(enabled ? 1 : 0, enabled: enabled)
            var writes: [[String]] = []
            func command(_ args: [String]) async throws -> Data {
                if args == read { return value }
                if args.last != "models" { writes.append(args) }
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            await model.read(run: command)
            await model.readModels(run: command)
            XCTAssertFalse(model.canSend)
            let decision = try XCTUnwrap(model.change(enabled: false, decline: !enabled))
            let saved = await model.apply(decision, run: command)
            XCTAssertFalse(saved)
            XCTAssertFalse(model.changedElsewhere, "The host confirmed the reviewed policy is unchanged")
            XCTAssertTrue(model.saveUnconfirmed)
            XCTAssertTrue(model.needsClientHelp)
            await model.read { _ in value }
            await model.readModels { _ in self.models }
            XCTAssertFalse(model.needsClientHelp)
            XCTAssertEqual(model.policy?.enabled, enabled)
            XCTAssertEqual(writes, [["history", "auto-summaries", "off", "--if-host", "studio",
                                      "--if-revision", enabled ? "1" : "0"]])
        }
    }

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

    // spec[verify summary.reader.recovery] spec[verify summary.turn.automatic]
    func testNewPromptRequiresTheCurrentSourceAllowanceAndModel() async throws {
        let model = AutomaticSummaries(expectedHost: "studio")
        await model.read { _ in self.on }
        XCTAssertFalse(model.canOpenPrompt(try XCTUnwrap(model.policy), for: .claude))
        await model.read { _ in self.status(2) }
        await model.readModels { _ in self.models }
        XCTAssertFalse(model.canOpenPrompt(try XCTUnwrap(model.policy), for: .codex))

        let ready = status(3, enabled: true)
        await model.read { _ in ready }
        let policy = try XCTUnwrap(model.policy)
        await model.readModels { _ in
            XCTAssertFalse(model.canOpenPrompt(policy, for: .codex))
            return self.models
        }
        XCTAssertTrue(model.canOpenPrompt(policy, for: .codex))
        XCTAssertFalse(model.canOpenPrompt(policy, for: .unknown("future")))
        let blocked: [[String: Any]] = [
            ["source": "claude"], ["used_microfuel": 19_000_000], ["last_issue": "capacity"],
            ["last_issue": "model"], ["last_issue": "unavailable"], ["effort": "high"]
        ]
        for fields in blocked {
            var row = try XCTUnwrap(JSONSerialization.jsonObject(with: ready) as? [String: Any])
            row.merge(fields) { _, next in next }
            let bytes = try JSONSerialization.data(withJSONObject: row)
            await model.read { _ in bytes }
            let current = try XCTUnwrap(model.policy)
            XCTAssertFalse(model.canOpenPrompt(current, for: .codex))
            XCTAssertFalse(model.canOpenPrompt(policy, for: .codex))
        }
        await model.read { _ in self.status(4, enabled: true) }
        XCTAssertFalse(model.canOpenPrompt(policy, for: .codex))
        let updated = try XCTUnwrap(model.policy)
        await model.readModels { _ in Data(#"{"host_id":"studio","availability":"limited","models":[]}"#.utf8) }
        XCTAssertFalse(model.canOpenPrompt(updated, for: .codex))
    }

    func testSessionExplainsSourceAndRemainingAllowanceWithoutGuessingTurnState() throws {
        let decoder = JSONDecoder()
        let disabled = try decoder.decode(AutomaticSummaries.Policy.self, from: off)
        let notice = try XCTUnwrap(disabled.sourceNotice(for: .codex))
        XCTAssertTrue(notice.contains("Off on this Mac"))
        XCTAssertTrue(notice.contains("wait one second"))
        XCTAssertNil(disabled.pauseNotice)
        XCTAssertNil(disabled.firstTurnTip(for: nil))
        let onlyClaude = try decoder.decode(AutomaticSummaries.Policy.self, from: on)
        XCTAssertTrue(try XCTUnwrap(onlyClaude.sourceNotice(for: .codex)).contains("Claude Code only"))
        XCTAssertTrue(try XCTUnwrap(onlyClaude.sourceNotice(for: .antigravity)).contains("Antigravity"))
        XCTAssertNil(onlyClaude.sourceNotice(for: .claude))
        let empty = AutomaticSummaries.Policy(enabled: true, source: "all", daily: 2_000_000,
                                              perTurn: 2_000_000, used: 1, since: 1)
        XCTAssertNil(empty.sourceNotice(for: .codex))
        XCTAssertTrue(try XCTUnwrap(empty.pauseNotice).contains("Another turn needs more fuel"))
    }

    func testFirstTurnAdviceIsLimitedToEligibleIdleSources() throws {
        let ready = AutomaticSummaries.Policy(enabled: true, source: "claude", daily: 2_000_000,
                                              perTurn: 2_000_000, used: 0, since: 1,
                                              reserved: 0, lastGenerated: 0, lastIssue: "")
        XCTAssertEqual(ready.firstTurnTip(for: nil), ready.firstTurnTip(for: .claude))
        XCTAssertTrue(try XCTUnwrap(ready.firstTurnTip(for: .claude)).contains("new Claude Code conversation"))
        XCTAssertNil(ready.firstTurnTip(for: .codex))
        XCTAssertNil(ready.firstTurnTip(for: .antigravity))
        for issue in ["capacity", "model", "unavailable"] {
            var waiting = ready
            waiting.lastIssue = issue
            XCTAssertNil(waiting.firstTurnTip(for: .claude))
            XCTAssertNotNil(waiting.lastCheckNotice)
        }
        var active = ready
        active.reserved = 1
        XCTAssertNil(active.firstTurnTip(for: nil))
        active.reserved = 0
        active.lastGenerated = 10
        XCTAssertNil(active.firstTurnTip(for: nil))
        let invalidTime = AutomaticSummaries.Policy(enabled: true, source: "all", daily: 2_000_000,
                                                    perTurn: 2_000_000, used: 0, since: .max)
        XCTAssertFalse(invalidTime.valid)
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
