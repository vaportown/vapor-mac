// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class MissionWireTests: XCTestCase, @unchecked Sendable {
    // spec[verify summary.mission.replies] spec[verify summary.reader.recovery]
    func testLastSummaryIsReadOnlyLocalAndWithdrawnWithNoLedgerChange() throws {
        let full = String(repeating: "Step verifies migration.\n", count: 1_710) + "Can we publish now?"
        let summary = "Migration verified. Can we publish now?"
        // Encode the same long response directly from Swift values. Linux
        // JSONSerialization otherwise bridges it for every malformed summary.
        var row: [String: JSONValue] = [
            "id": .string("publish"), "host": .string("studio"), "revision": .int(8),
            "status": .string("active"), "pending_wake": .bool(false), "balance_microfuel": .int(25),
            "goals": .array([]), "last_result": .string(full), "last_summary": .string(summary),
            "brief": .object([
                "title": .string("Release"), "project": .string("demo"), "cwd": .string("/demo"),
                "instructions": .string("Review the release"), "work_class": .string("routine"),
                "daily_microfuel": .int(20), "capacity_microfuel": .int(30),
                "estimate_microfuel": .int(1), "wake": .object(["kind": .string("manual")])
            ])
        ]
        func read() throws -> VaporMission {
            let bytes = try JSONEncoder().encode(row)
            return try MissionWire.decode(VaporMission.self, from: bytes, localSummaries: true)
        }
        let current = try read()
        XCTAssertEqual(current.lastSummary, summary)
        XCTAssertEqual(current.lastResult, full)
        let encoded = try MissionWire.encode(current)
        XCTAssertNil((try JSONSerialization.jsonObject(with: encoded) as? [String: Any])?["last_summary"])
        let bytes = try JSONEncoder().encode(["host": JSONValue.string("studio"), "missions": .array([.object(row)])])
        let page = try MissionWire.decode(MissionPage.self, from: bytes, localSummaries: true)
        XCTAssertEqual(page.missions.first, current)
        XCTAssertNil(try MissionWire.decode(MissionPage.self, from: bytes).missions.first?.lastSummary)
        row.removeValue(forKey: "last_summary")
        let withdrawn = try read()
        XCTAssertNil(withdrawn.lastSummary)
        XCTAssertEqual(withdrawn.revision, current.revision)
        XCTAssertNotEqual(withdrawn, current)
        XCTAssertEqual(withdrawn.lastResult, full)
        let invalidText = ["", "first\nsecond", "one\u{2028}two", "Excerpt · Old",
                           "Summary unavailable. Turn exceeds the size limit.", String(repeating: "é", count: 257)]
        for invalid in [.null, .int(4)] + invalidText.map(JSONValue.string) {
            row["last_summary"] = invalid
            XCTAssertEqual(try read(), withdrawn)
        }
        row["last_summary"] = .string(String(repeating: "é", count: 256))
        XCTAssertEqual(try read().lastSummary?.utf8.count, 512)
        row["last_result"] = .string(summary)
        row["last_summary"] = .string(summary)
        XCTAssertNil(try read().lastSummary)
        row.removeValue(forKey: "last_result")
        XCTAssertNil(try read().lastSummary)

        // Compare bytes, including a result with a different Unicode spelling.
        row["last_summary"] = .string("é")
        for result in ["", "  \t", "é", "e\u{301}", "a b", "🪚", "ab\n", "\u{a0}ab", "\u{3000}abc\r\n"] {
            row["last_result"] = .string(result)
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            let decoded = try read()
            XCTAssertEqual(decoded.lastSummary, trimmed.utf8.count > 2 ? "é" : nil, result.debugDescription)
            XCTAssertEqual(decoded.lastResult.map { Array($0.utf8) }, Array(result.utf8))
        }
    }

    func testExactFuelFractionsAndLimits() {
        XCTAssertEqual(MissionFuel.parse("1.000001"), 1_000_001)
        XCTAssertEqual(MissionFuel.parse("0"), 0)
        XCTAssertEqual(MissionFuel.parse(MissionFuel.format(Int64.max)), Int64.max)
        XCTAssertEqual(MissionFuel.format(Int64.min), "-9223372036854.775808")
        for bad in ["", "-1", ".5", "1.0000001", "1,000", "1e4", "9223372036854.775808", "1..4"] {
            XCTAssertNil(MissionFuel.parse(bad))
        }
    }

    func testFuelStopEvidenceCanChangeWithoutChangingSettlementOrTheCheckpoint() throws {
        var fields: [String: Any] = [
            "id": "run", "mission_id": "guide", "started_at_secs": 30, "state": "measured",
            "reserved_microfuel": 20, "launch_claimed": true, "estimated_settlement": false,
            "actual_microfuel": 47, "price_basis": "closed/v1", "routes": [],
            "checkpoint": ["result": "Index checked.", "next_wake": ["kind": "question", "question_id": "q-23"]]
        ]
        func read(_ flag: Any? = nil) throws -> MissionPass {
            fields["fuel_stop_requested"] = flag
            return try MissionWire.decode(MissionPass.self, from: JSONSerialization.data(withJSONObject: fields))
        }

        let absent = try read()
        XCTAssertNil(absent.fuelStopRequested)
        XCTAssertEqual(try read(NSNull()), absent)
        let clear = try read(false)
        let requested = try read(true)
        XCTAssertEqual(clear.fuelStopRequested, false)
        XCTAssertEqual(requested.fuelStopRequested, true)
        XCTAssertNotEqual(requested, clear)
        XCTAssertNotEqual(requested, absent)
        XCTAssertEqual(requested.state, "measured")
        XCTAssertEqual(requested.measuredMicrofuel, 47)
        XCTAssertEqual(requested.reservedMicrofuel, 20)
        XCTAssertEqual(requested.priceBasis, "closed/v1")
        XCTAssertEqual(requested.checkpoint, absent.checkpoint)
        XCTAssertEqual(requested.checkpoint?.nextWake.questionId, "q-23")

        fields.removeValue(forKey: "checkpoint")
        fields.removeValue(forKey: "actual_microfuel")
        fields["estimated_settlement"] = true
        fields["state"] = "estimated"
        let estimate = try read(true)
        XCTAssertTrue(estimate.estimatedSettlement)
        XCTAssertNil(estimate.measuredMicrofuel)
        XCTAssertNil(estimate.checkpoint)
        for bad in ["true", 1, ["requested": true]] as [Any] {
            XCTAssertThrowsError(try read(bad))
        }
    }

    func testRelativeFuelComparesOtherMeasuredPassesInTheRecentWindow() {
        func pass(_ id: String, _ amount: Int64?, estimated: Bool = false, basis: String? = "fixture-v1") -> MissionPass {
            MissionPass(id: id, missionId: "one", project: nil, workClass: nil, startedAtSecs: 1,
                        state: nil, retryAtSecs: nil, reservedMicrofuel: 900, launchClaimed: true,
                        fuelStopRequested: nil, estimatedSettlement: estimated, actualMicrofuel: amount,
                        priceBasis: basis, checkpoint: nil, routes: [])
        }
        let target = pass("target", 10)
        let recent = [pass("a", 0), pass("b", 10), pass("c", 10), pass("d", 20), pass("e", .max)]
        let window = RecentPassFuel(recent + [target, target, pass("pending", nil), pass("estimate", 90, estimated: true),
                                             pass("old-price", 2, basis: "fixture-v0"), pass("legacy", 1, basis: nil)])
        let comparison = window.comparison(for: target)
        XCTAssertEqual(comparison.count, 5)
        XCTAssertEqual(comparison.percentile, 0.4)
        XCTAssertEqual(window.comparison(for: pass("older", 0)).percentile ?? -1, 0.5 / 6, accuracy: 0.0001)
        XCTAssertNil(window.comparison(for: pass("pending", nil)).percentile)
        XCTAssertNil(window.comparison(for: pass("bad", -1)).percentile)
        XCTAssertNil(pass("estimated", 12, estimated: true).measuredMicrofuel)
        XCTAssertNil(window.comparison(for: pass("no-snapshot", 10, basis: nil)).percentile)
        XCTAssertEqual(window.comparison(for: pass("old", 10, basis: "fixture-v0")).count, 1)
        XCTAssertNil(window.comparison(for: pass("old", 10, basis: "fixture-v0")).percentile)
        XCTAssertNil(RecentPassFuel(Array(recent.prefix(4))).comparison(for: target).percentile)
        XCTAssertEqual(RecentPassFuel(recent.map { pass($0.id, 0) }).comparison(for: pass("older", 0)).percentile, 0.5)
    }

    func testRetryKeepsRequestIdentityAndExpectedRevision() throws {
        let command = MissionCommand(missionId: "onboarding", host: "studio", expectedRevision: 4, action: .init(.grant, microfuel: 12))
        let bytes = try MissionWire.encode(command)
        XCTAssertEqual(try MissionWire.encode(command), bytes)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(payload["host"] as? String, "studio")
        XCTAssertEqual(payload["expected_revision"] as? Int, 4)
        XCTAssertEqual(payload["request_id"] as? String, command.requestId)
        XCTAssertEqual((payload["action"] as? [String: Any])?["microfuel"] as? Int, 12)
        XCTAssertNotEqual(command.requestId, MissionCommand(missionId: "onboarding", host: "studio", expectedRevision: 4, action: .init(.grant, microfuel: 12)).requestId)
    }

    func testRemovingSpareCapacityIsAnExplicitHostCommand() throws {
        let command = MissionCommand(missionId: "guides", host: "studio", expectedRevision: 2, action: .init(.disableSpareCapacity))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: MissionWire.encode(command)) as? [String: Any])
        XCTAssertEqual(json["action"] as? [String: String], ["kind": "disable_spare_capacity"])
    }

    #if canImport(CryptoKit)
    func testUnconfirmedChangeSurvivesReopenOnlyInTheSamePairingAndHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: .init(string: "https://relay.example")!, token: "paired-owner")
        let other = RelayConnectionMode.cloudRelay(baseURL: .init(string: "https://relay.example")!, token: "other-owner")
        let command = MissionCommand(missionId: "review", host: "studio", expectedRevision: 7, action: .init(.pause))
        let original = MissionCommandJournal(root: root)
        try await original.reserve(command, mode: mode)
        let reopened = MissionCommandJournal(root: root)
        let recovered = try await reopened.pending(mode, host: "studio")
        XCTAssertEqual(recovered, command)
        let otherHost = try await reopened.pending(mode, host: "laptop")
        let otherOwner = try await reopened.pending(other, host: "studio")
        XCTAssertNil(otherHost)
        XCTAssertNil(otherOwner)
        let newer = MissionCommand(missionId: "review", host: "studio", expectedRevision: 7, action: .init(.end))
        do {
            try await reopened.reserve(newer, mode: mode)
            XCTFail("Overwrote an uncertain change")
        } catch VaporClientError.httpError(409, _) {}
        try await reopened.resolve(newer, mode: mode)
        let stillPending = try await reopened.pending(mode, host: "studio")
        XCTAssertEqual(stillPending, command)
        try await reopened.reserve(command, mode: mode)
        try await reopened.resolve(command, mode: mode)
        let done = try await original.pending(mode, host: "studio")
        XCTAssertNil(done)
    }
    #endif

    func testScopeCursorAndReservedRouteNames() throws {
        let row: [String: Any] = [
            "id": "onboarding", "host": "studio", "revision": 2, "status": "active", "balance_microfuel": -150,
            "goals": [], "pending_wake": true, "brief": ["title": "Keep onboarding clear", "project": "app",
            "cwd": "/work/app", "instructions": "Review the first five minutes.", "work_class": "taste",
            "daily_microfuel": 10, "capacity_microfuel": 20, "estimate_microfuel": 10,
            "wake": ["kind": "question", "question_id": "q-23"]]
        ]
        func page(_ host: String, _ rows: [[String: Any]]) throws -> MissionPage {
            try MissionWire.decode(MissionPage.self, from: JSONSerialization.data(withJSONObject: ["host": host, "missions": rows]))
        }
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        var alternate = row
        alternate["host"] = composed
        let exact = try page(composed, [alternate])
        XCTAssertNoThrow(try MissionWire.validate(exact, host: composed, after: nil))
        XCTAssertThrowsError(try MissionWire.validate(exact, host: decomposed, after: nil))
        XCTAssertThrowsError(try MissionWire.validate(page(decomposed, [alternate]), host: nil, after: nil))
        let result = try page("studio", [row])
        XCTAssertNoThrow(try MissionWire.validate(result, host: "studio", after: nil))
        XCTAssertEqual(result.missions[0].brief.wake.questionId, "q-23")
        XCTAssertThrowsError(try MissionWire.validate(result, host: "other", after: nil))
        XCTAssertThrowsError(try MissionWire.validate(result, host: "studio", after: "onboarding"))
        XCTAssertThrowsError(try MissionWire.validate(page("other", [row]), host: "other", after: nil))
        XCTAssertThrowsError(try MissionWire.validate(page("studio", [row, row]), host: "studio", after: nil))
        for id in ["", "commands", "runs", "../bad", "a/b", "café", String(repeating: "a", count: 129)] {
            XCTAssertFalse(MissionWire.accepts(id: id))
        }
    }
}
