// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
private final class RetainedNotificationCenter: SessionNotificationDelivering {
    var delivered = Set<String>()
    var pending = Set<String>()
    var posts: [String] = []
    var read: (@MainActor (Set<String>) -> Void)?

    func post(_ intent: NotificationIntent) {
        posts.append(intent.identifier)
        delivered.insert(intent.identifier)
    }

    func withdraw(_ identifiers: [String]) {
        delivered.subtract(identifiers)
        pending.subtract(identifiers)
    }

    func readIdentifiers(_ receive: @escaping @MainActor (Set<String>) -> Void) {
        read = receive
    }

    func finishRead() {
        let receive = read
        read = nil
        receive?(delivered.union(pending))
    }
}

@MainActor
final class RetainedNeedsYouTests: XCTestCase {
    private let center = RetainedNotificationCenter()
    private lazy var store: PoolStore = {
        let domain = "vapor.tests.retained-notifications." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: domain) }
        return PoolStore(environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:9899"], allowConnections: false,
                         notificationDefaults: defaults, notificationDelivery: center)
    }()
    private var sequence = 0

    private func task(_ host: String, waiting: Bool = true, updated: UInt64? = nil) -> TaskRecord {
        var row = TaskRecord(id: "row", prompt: "", title: "", provider: .claude, cwd: "/fixture", project: "p", rexSession: "fixture",
                             state: waiting ? .waiting : .working, headline: "", createdAtSecs: 1,
                             updatedAtSecs: updated ?? (waiting ? 2 : 3),
                             attention: waiting ? TaskAttention(kind: .question, message: "Continue?", sinceSecs: 2) : nil)
        row.hostId = host
        return row
    }

    private func send(_ kind: String, body: some Encodable, resource: String? = nil, started: Int? = nil) throws {
        sequence += 1
        var wire: [String: Any] = ["kind": kind, "sequence": sequence, "started_sequence": started ?? (sequence - 1),
                                   "body": try JSONSerialization.jsonObject(with: JSONEncoder().encode(body))]
        if let resource { wire["resource"] = resource; wire["status"] = 200 }
        let data = try JSONSerialization.data(withJSONObject: wire)
        store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: data))
    }

    // spec[verify notification.needs-you.withdrawn]
    func testAnsweredAfterRelaunchWithdrawsDeliveredAndPendingWithoutInterruptingAgain() throws {
        let a = "needs_you:a:row", b = "needs_you:b:row"
        center.delivered = [a, b, "other"]
        center.pending = [a, b]
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        try send("http", body: [task("a"), task("b")], resource: "tasks")
        center.finishRead()
        XCTAssertEqual(center.delivered, [a, b, "other"])
        let answer = PoolEvent.taskUpdated(task("a", waiting: false))
        try send("event", body: answer)
        try send("event", body: answer)
        XCTAssertEqual(center.delivered, [b, "other"])
        XCTAssertEqual(center.pending, [b])
        XCTAssertTrue(center.posts.isEmpty)
    }

    func testReconnectRetainsOtherHostsUntilTheNewListArrivesWhileMuted() throws {
        let a = "needs_you:a:row", b = "needs_you:b:row"
        store.notificationsEnabled = false
        center.delivered = [a, b]
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        try send("http", body: [task("a"), task("b")], resource: "tasks")
        center.finishRead()

        try send("stopped", body: [String: String]())
        try send("connected", body: [String: String]())
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 2)))
        try send("event", body: PoolEvent.taskUpdated(task("a", waiting: false)))
        XCTAssertEqual(center.delivered, [a, b])

        try send("http", body: [task("b")], resource: "tasks")
        center.finishRead()
        XCTAssertEqual(center.delivered, [b])
        XCTAssertEqual(store.state.needsYouTasks.map(\.hostId), ["b"])
        XCTAssertTrue(center.posts.isEmpty)
    }

    func testAnUnrelatedUpdateCannotWithdrawAQuestionOutsideTheVisibleRowLimit() throws {
        let retained = "needs_you:z:row"
        center.delivered = [retained]
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        let others = (0..<(PoolState.maxTrackedTasks - 1)).map { task("host-" + String($0), waiting: false) }
        try send("http", body: others + [task("z")], resource: "tasks")
        center.finishRead()
        try send("event", body: PoolEvent.taskUpdated(task("new", waiting: false)))
        XCTAssertFalse(store.state.tasks.contains { $0.hostId == "z" })
        XCTAssertEqual(center.delivered, [retained])

        try send("event", body: PoolEvent.taskUpdated(task("z", waiting: false, updated: 4)))
        XCTAssertTrue(center.delivered.isEmpty)
    }

    func testRacedFullListTracksHiddenQuestionsAndTheirNextAnswerWhileConnected() throws {
        let answered = "needs_you:a:row", other = "needs_you:b:row", raced = "needs_you:c:row"
        let earlierAnswer = "needs_you:d:row", absent = "needs_you:gone:row"
        center.delivered = [answered, other, raced, earlierAnswer, absent]
        try send("connected", body: [String: String]())
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        let started = sequence
        try send("event", body: PoolEvent.taskUpdated(task("c")))
        try send("event", body: PoolEvent.taskUpdated(task("d", waiting: false, updated: 3)))
        let foreground = (0..<PoolState.maxTrackedTasks).map { task("host-" + String($0), waiting: false, updated: 10) }
        try send("http", body: foreground + [task("a"), task("b"), task("d")], resource: "tasks", started: started)
        XCTAssertTrue(store.state.tasks.allSatisfy { $0.hostId?.hasPrefix("host-") == true })
        center.finishRead()
        XCTAssertEqual(center.delivered, [answered, other, raced])

        try send("event", body: PoolEvent.taskUpdated(task("a", waiting: false, updated: 1)))
        XCTAssertEqual(center.delivered, [answered, other, raced])
        try send("event", body: PoolEvent.taskUpdated(task("a", waiting: false, updated: 3)))
        XCTAssertEqual(center.delivered, [other, raced])
        XCTAssertTrue(store.state.tasks.allSatisfy { $0.hostId?.hasPrefix("host-") == true })
        XCTAssertEqual(center.posts, [raced])
    }

    func testPartialListCannotClearOtherHostsAndAnInventoryReadUsesCurrentRequests() throws {
        let a = "needs_you:a:row", b = "needs_you:b:row", stale = "needs_you:gone:row"
        center.delivered = [a, b, stale]
        center.pending = [stale]
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        try send("event", body: PoolEvent.taskRemoved(taskId: "absent"))
        XCTAssertNil(center.read)
        try send("http", body: [task("a")], resource: "tasks")
        XCTAssertNotNil(center.read)
        try send("event", body: PoolEvent.taskUpdated(task("b")))
        center.finishRead()
        XCTAssertEqual(center.delivered, [a, b])
        XCTAssertTrue(center.pending.isEmpty)
    }
}
