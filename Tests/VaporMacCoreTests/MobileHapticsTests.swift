// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class MobileHapticsTests: XCTestCase {
    private func waiting(_ host: String, since: UInt64 = 80) -> TaskRecord {
        TaskRecord(id: "same", prompt: "", title: "", provider: .codex, cwd: "", project: "", rexSession: "",
                   state: .waiting, headline: "", createdAtSecs: 1, updatedAtSecs: since, hostId: host,
                   attention: TaskAttention(kind: .question, message: "", sinceSecs: since))
    }

    private func update(_ row: TaskRecord) -> SurfaceUpdate {
        var update = SurfaceUpdate()
        update.intents = [NotificationPolicy.needsYouIntent(task: row, approval: nil)]
        return update
    }

    private func baseline(_ state: PoolState) -> ForegroundSessionHaptics {
        var policy = ForegroundSessionHaptics()
        var snapshot = SurfaceUpdate()
        snapshot.loadedSessionList = true
        XCTAssertFalse(policy.receive(snapshot, state: state, active: true, now: 80))
        return policy
    }

    private func push(_ host: String) throws -> ForegroundSessionHaptics.WaitingPush {
        try XCTUnwrap(.init(["vapor": ["eventType": "task_updated", "status": "waiting", "hostId": host, "taskId": "same"]]))
    }

    // spec[verify notification.system.single]
    func testFreshVisibleIntentOnlyAndNoBurstOrReplay() throws {
        let row = waiting("a"), other = waiting("b")
        var state = PoolState()
        state.connection = .connected(hasInitialSnapshot: true)
        state.tasks = [row, other]
        var feedback = ForegroundSessionHaptics()
        XCTAssertFalse(feedback.receive(update(row), state: state, active: true, now: 81))
        feedback = baseline(state)
        state.selectedHostId = "b"
        XCTAssertFalse(feedback.receive(update(row), state: state, active: true, now: 82))
        state.selectedHostId = nil
        XCTAssertFalse(feedback.receive(update(row), state: state, active: false, now: 83))
        XCTAssertTrue(feedback.receive(update(row), state: state, active: true, now: 84))
        XCTAssertFalse(feedback.receive(update(other), state: state, active: true, now: 85))
        XCTAssertFalse(feedback.receive(update(row), state: state, active: true, now: 94))
        state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
        XCTAssertFalse(feedback.receive(SurfaceUpdate(), state: state, active: true, now: 110))
        state.connection = .connected(hasInitialSnapshot: true)
        XCTAssertFalse(feedback.receive(update(row), state: state, active: true, now: 111))
    }

    func testReducerOnlySignalsLiveChangesAfterAConfirmedSessionList() throws {
        var state = PoolState(), feed = SurfaceFeed(), feedback = ForegroundSessionHaptics()
        state.connection = .connected(hasInitialSnapshot: true)
        func apply(_ raw: String, now: UInt64) throws -> Bool {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8))
            let change = feed.apply(frame, state: &state, now: now)
            return feedback.receive(change, state: state, active: true, now: now)
        }
        func event(_ host: String, at time: UInt64) throws -> Bool {
            let row = PoolEvent.taskUpdated(waiting(host, since: time))
            let body = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
            return try apply(#"{"kind":"event","sequence":\#(time),"body":\#(body)}"#, now: time)
        }
        XCTAssertFalse(try event("a", at: 80))
        XCTAssertFalse(try apply(#"{"kind":"http","sequence":81,"started_sequence":79,"status":200,"resource":"tasks","body":[]}"#, now: 81))
        XCTAssertFalse(try event("a", at: 80))
        XCTAssertTrue(try event("b", at: 82))
        XCTAssertFalse(try event("b", at: 82))
        var missedEvents = SurfaceUpdate()
        missedEvents.needsBaseline = true
        XCTAssertFalse(feedback.receive(missedEvents, state: state, active: true, now: 83))
        XCTAssertFalse(try event("c", at: 90))
        XCTAssertFalse(try apply(#"{"kind":"http","sequence":91,"started_sequence":90,"status":200,"resource":"tasks","body":[]}"#, now: 91))
        XCTAssertTrue(try event("d", at: 95))
    }

    func testQuietTimeAndDrivingLeaveTheBadgeAndUrgentPushAvailable() throws {
        let row = waiting("a")
        var state = PoolState()
        state.connection = .connected(hasInitialSnapshot: true)
        state.tasks = [row]
        let now = Date(timeIntervalSince1970: 81)
        for driving in [false, true] {
            var feedback = baseline(state)
            let until = driving ? nil : now.addingTimeInterval(600)
            let quiet = PhoneInterruption.quiet(now: now, until: until, inCar: driving, urgent: false)
            XCTAssertFalse(feedback.receive(update(row), state: state, active: true, quiet: quiet, now: 81))
            XCTAssertTrue(state.filteredTasks.first?.needsYou == true)
            XCTAssertFalse(feedback.suppressBanner(try push("a"), state: state, now: 82))
        }
    }

    func testWaitingPushAndSessionEventShareOneAlertInEitherOrder() throws {
        let row = waiting("a"), other = waiting("b")
        var state = PoolState()
        state.connection = .connected(hasInitialSnapshot: true)
        state.tasks = [row, other]
        var feedback = baseline(state)
        XCTAssertFalse(feedback.suppressBanner(try push("a"), state: state, now: 81))
        XCTAssertFalse(feedback.receive(update(row), state: state, active: true, now: 82))
        XCTAssertTrue(feedback.receive(update(other), state: state, active: true, now: 83))
        XCTAssertTrue(feedback.suppressBanner(try push("b"), state: state, now: 84))
        state.tasks = [waiting("b", since: 85)]
        XCTAssertFalse(feedback.suppressBanner(try push("b"), state: state, now: 86))
        XCTAssertTrue(feedback.receive(update(state.tasks[0]), state: state, active: true, now: 111))
        XCTAssertFalse(feedback.suppressBanner(try push("b"), state: state, now: 140))
    }

    // spec[verify notification.system.single]
    func testAnotherMacWithACanonicallyEquivalentNameKeepsItsBanner() throws {
        let first = "caf\u{e9}", second = "cafe\u{301}"
        let row = waiting(first)
        var state = PoolState()
        state.connection = .connected(hasInitialSnapshot: true)
        state.tasks = [row]
        var feedback = baseline(state)
        XCTAssertTrue(feedback.receive(update(row), state: state, active: true, now: 81))
        XCTAssertEqual(try Set([push(first), push(second)]).count, 2)
        XCTAssertFalse(feedback.suppressBanner(try push(second), state: state, now: 82))
        XCTAssertTrue(feedback.suppressBanner(try push(first), state: state, now: 83))
        state.tasks = [waiting(second)]
        XCTAssertFalse(feedback.suppressBanner(try push(first), state: state, now: 84))
    }

    func testUnrelatedPushDataNeverSuppressesNormalDelivery() {
        let metadata = ["eventType": "task_updated", "status": "waiting", "hostId": "a", "taskId": "same"]
        for key in metadata.keys {
            var fields = metadata
            fields[key] = ""
            XCTAssertNil(ForegroundSessionHaptics.WaitingPush(["vapor": fields]))
        }
        var failure = metadata
        failure["status"] = "failed"
        XCTAssertNil(ForegroundSessionHaptics.WaitingPush(["vapor": failure]))
    }
}
