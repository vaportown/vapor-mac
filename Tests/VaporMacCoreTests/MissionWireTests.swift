// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class MissionWireTests: XCTestCase, @unchecked Sendable {
    func testExactFuelFractionsAndLimits() {
        XCTAssertEqual(MissionFuel.parse("1.000001"), 1_000_001)
        XCTAssertEqual(MissionFuel.parse("0"), 0)
        XCTAssertEqual(MissionFuel.parse(MissionFuel.format(Int64.max)), Int64.max)
        XCTAssertEqual(MissionFuel.format(Int64.min), "-9223372036854.775808")
        for bad in ["", "-1", ".5", "1.0000001", "1,000", "1e4", "9223372036854.775808", "1..4"] {
            XCTAssertNil(MissionFuel.parse(bad))
        }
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
