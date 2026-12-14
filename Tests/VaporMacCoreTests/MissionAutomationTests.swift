// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class MissionAutomationTests: XCTestCase, @unchecked Sendable {
    private let now = Date(timeIntervalSinceReferenceDate: 123.25)

    private func mission(host: String = "studio", id: String = "briefing", revision: UInt64 = 3,
                         status: MissionStatus = .active, instructions: String = "Prepare a summary", pool: String? = nil,
                         wake: MissionWakeKind = .manual, pending: Bool = false, run: String? = nil) -> VaporMission {
        let brief = MissionBrief(title: "Morning", project: "example", cwd: "/work", instructions: instructions,
                                 workClass: .routine, dailyMicrofuel: 100, capacityMicrofuel: 200,
                                 estimateMicrofuel: 2, wake: .init(wake))
        return VaporMission(id: id, host: host, revision: revision, status: status, brief: brief, fundingPool: pool,
                            balanceMicrofuel: 100, goals: [], lastResult: nil, activeRunId: run, pendingWake: pending,
                            nextWorkClass: nil, pendingEvent: nil)
    }

    func testOnlySavedCommandReachesHostAndUsesCurrentRevision() throws {
        for action in [MissionAutomationAction.wake, .pause] {
            var grant = try MissionAutomationGrant(mission: mission(), action: action, label: "Private trigger", now: now)
            let command = try grant.reserve(mission(revision: 7), at: now)
            XCTAssertEqual(command.missionId, "briefing")
            XCTAssertEqual(command.host, "studio")
            XCTAssertEqual(command.expectedRevision, 7)
            XCTAssertEqual(command.action, .init(action == .wake ? .wake : .pause))
            let encoded = try MissionWire.encode(command)
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(grant.label))
        }
    }

    func testRefusesHostOrMissionChangesAndBusyOrPausedMission() throws {
        var grant = try MissionAutomationGrant(mission: mission(), action: .wake, label: "Morning", now: now)
        for candidate in [mission(host: "other"), mission(id: "other"), mission(revision: 2),
                          mission(status: .paused), mission(status: .ended), mission(instructions: "Edited"),
                          mission(pool: "other"), mission(pending: true), mission(run: "busy")] {
            XCTAssertThrowsError(try grant.reserve(candidate, at: now))
        }
        var question = try MissionAutomationGrant(mission: mission(wake: .question), action: .wake, label: "Wait", now: now)
        XCTAssertThrowsError(try question.reserve(mission(wake: .question), at: now))
        XCTAssertNil(grant.lastRequested)
    }

    // spec[ref mission.mailbox.control-first]
    func testResumeCannotOverrideALaterPauseOrRepeat() throws {
        let paused = mission(status: .paused)
        var grant = try MissionAutomationGrant(mission: paused, action: .resume, label: "Continue", now: now)
        XCTAssertThrowsError(try grant.reserve(mission(revision: 5, status: .paused), at: now))
        XCTAssertEqual(try grant.reserve(paused, at: now).action, .init(.resume))
        XCTAssertFalse(grant.active(at: now.addingTimeInterval(61)))
        XCTAssertThrowsError(try grant.reserve(paused, at: now.addingTimeInterval(61)))
        XCTAssertThrowsError(try MissionAutomationGrant(mission: mission(), action: .resume, label: "Resume", now: now))
    }

    func testCooldownExpiryAndClockRollback() throws {
        var grant = try MissionAutomationGrant(mission: mission(), action: .wake, label: "Morning", now: now)
        XCTAssertThrowsError(try grant.reserve(mission(), at: now.addingTimeInterval(-1)))
        _ = try grant.reserve(mission(), at: now)
        XCTAssertThrowsError(try grant.reserve(mission(), at: now.addingTimeInterval(59)))
        _ = try grant.reserve(mission(), at: now.addingTimeInterval(60))
        XCTAssertThrowsError(try grant.reserve(mission(), at: grant.expires))
    }

    #if canImport(CryptoKit)
    @MainActor
    func testPairingIsolationCooldownAfterRelaunchAndRevocationDuringReservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = try XCTUnwrap(URL(string: "https://relay.example"))
        let mode = RelayConnectionMode.cloudRelay(baseURL: origin, token: "fixture")
        let store = try MissionAutomationStore(mode: mode, root: root)
        let other = try MissionAutomationStore(mode: .cloudRelay(baseURL: origin, token: "different"), root: root)
        let grant = try MissionAutomationGrant(mission: mission(), action: .wake, label: "Morning", now: now)
        try store.allow(grant, at: now)
        XCTAssertThrowsError(try store.allow(grant, at: now))
        XCTAssertEqual(try other.list(at: now), [])
        let requested = now.addingTimeInterval(0.128)
        _ = try store.reserve(id: grant.id, mission: mission(), at: requested)
        let reopened = try MissionAutomationStore(mode: mode, root: root)
        XCTAssertTrue(try reopened.isReserved(grant.id, requested: requested, now: requested))
        XCTAssertThrowsError(try reopened.reserve(id: grant.id, mission: mission(), at: requested))
        try reopened.revoke(grant.id, at: requested)
        XCTAssertFalse(try store.isReserved(grant.id, requested: requested, now: requested))
        XCTAssertThrowsError(try store.reserve(id: grant.id, mission: mission(), at: now.addingTimeInterval(90)))
        try reopened.allow(grant, at: requested)
        try reopened.revokeAll()
        XCTAssertEqual(try store.list(at: requested), [])
    }
    #endif
}
