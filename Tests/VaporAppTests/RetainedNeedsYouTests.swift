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

    private func task(_ host: String, waiting: Bool = true, updated: UInt64? = nil,
                      session: String? = nil, pane: String? = nil, since: UInt64 = 2, message: String = "Continue?") -> TaskRecord {
        var row = TaskRecord(id: "row", prompt: "", title: "", provider: .claude, cwd: "/fixture", project: "p", rexSession: "fixture",
                             rexBlock: pane, sessionId: session,
                             state: waiting ? .waiting : .working, headline: "", createdAtSecs: 1,
                             updatedAtSecs: updated ?? (waiting ? 2 : 3),
                             attention: waiting ? TaskAttention(kind: .question, message: message, sinceSecs: since) : nil)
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

    // spec[verify notification.needs-you.withdrawn]
    func testDeliveredQuestionReturnsInAnotherPaneWithoutInterruptingTwice() throws {
        let first = "needs_you:a:row", unrelated = "needs_you:b:row"
        center.delivered = [first, unrelated]
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        let foreground = (0..<(PoolState.maxTrackedTasks - 1)).map { task("host-\($0)", waiting: false, updated: 10) }
        let original = task("a", session: "owner", pane: "first")
        let other = task("b", updated: 15, session: "other")
        try send("http", body: foreground + [original, other], resource: "tasks")
        center.finishRead()
        XCTAssertFalse(store.state.tasks.contains { $0.hostId == "a" })

        let continued = task("a", updated: 11, session: "owner", pane: "next")
        try send("event", body: PoolEvent.taskUpdated(continued))
        try send("event", body: PoolEvent.taskUpdated(original))
        XCTAssertEqual(store.state.needsYouTasks.compactMap(\.rexBlock), ["next"])
        XCTAssertEqual(center.delivered, [first, unrelated])
        XCTAssertTrue(center.posts.isEmpty)

        try send("stopped", body: [String: String]())
        try send("connected", body: [String: String]())
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 2)))
        try send("http", body: foreground + [continued, other], resource: "tasks")
        center.finishRead()
        XCTAssertEqual(store.state.needsYouTasks.compactMap(\.rexBlock), ["next"])
        XCTAssertEqual(center.delivered, [first, unrelated])
        XCTAssertTrue(center.posts.isEmpty)

        let answered = task("a", waiting: false, updated: 12, session: "owner", pane: "next")
        try send("event", body: PoolEvent.taskUpdated(answered))
        try send("event", body: PoolEvent.taskUpdated(continued))
        XCTAssertEqual(store.state.needsYouTasks.map(\.hostId), ["b"])
        XCTAssertEqual(center.delivered, [unrelated])
        XCTAssertTrue(center.posts.isEmpty)

        // A replay must not consume the cooldown for the next real request.
        let fresh = task("a", updated: 13, session: "owner", pane: "next", since: 13)
        try send("event", body: PoolEvent.taskUpdated(fresh))
        try send("event", body: PoolEvent.taskUpdated(fresh))
        XCTAssertEqual(center.posts, [first])
        XCTAssertEqual(center.delivered, [first, unrelated])
    }

    func testQuestionDeliveredDuringThisRunWithdrawsAfterLeavingTheGrid() throws {
        let first = "needs_you:a:row", unrelated = "needs_you:b:row"
        let other = task("b", updated: 15, session: "other")
        center.delivered = [unrelated]
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        try send("http", body: [other], resource: "tasks")
        center.finishRead()

        let question = task("a", session: "owner", pane: "first")
        try send("event", body: PoolEvent.taskUpdated(question))
        XCTAssertEqual(center.posts, [first])
        let foreground = (0..<(PoolState.maxTrackedTasks - 1)).map { task("host-\($0)", waiting: false, updated: 10) }
        try send("http", body: foreground + [question, other], resource: "tasks")
        XCTAssertFalse(store.state.tasks.contains { $0.hostId == "a" })
        XCTAssertEqual(center.delivered, [first, unrelated])

        let closed = task("a", waiting: false, updated: 3, session: "owner", pane: "next")
        try send("event", body: PoolEvent.taskUpdated(closed))
        XCTAssertEqual(store.state.needsYouTasks.map(\.hostId), ["b"])
        XCTAssertEqual(center.delivered, [unrelated])
        XCTAssertEqual(center.posts, [first])
    }

    func testAnotherQuestionOrAnUndeliveredOneCanInterruptAfterReturning() throws {
        let hosts = ["changed-session", "changed-message", "changed-time", "no-wrapper", "changed-list", "undelivered"]
        center.delivered = Set(hosts.dropLast().map { "needs_you:\($0):row" })
        try send("event", body: PoolEvent.snapshot(.init(generatedAtSecs: 1)))
        let foreground = (0..<PoolState.maxTrackedTasks).map { task("host-\($0)", waiting: false, updated: 10) }
        let hidden = hosts.map { task($0, session: $0 == "no-wrapper" ? nil : "owner", pane: "first") }
        try send("http", body: foreground + hidden, resource: "tasks")
        center.finishRead()
        // A list can replace the hidden question before its event arrives.
        // Only the original request produced the delivered alert.
        var refreshed = hidden
        refreshed[4] = task(hosts[4], updated: 4, session: "owner", since: 4)
        try send("http", body: foreground + refreshed, resource: "tasks")
        let requests = [
            task(hosts[0], updated: 11, session: "other", pane: "next"),
            task(hosts[1], updated: 11, session: "owner", pane: "next", message: "Different?"),
            task(hosts[2], updated: 11, session: "owner", pane: "next", since: 11),
            task(hosts[3], updated: 11, pane: "next"),
            task(hosts[4], updated: 11, session: "owner", pane: "next", since: 4),
            task(hosts[5], updated: 11, session: "owner", pane: "next"),
        ]
        for request in requests { try send("event", body: PoolEvent.taskUpdated(request)) }
        XCTAssertEqual(center.posts, hosts.map { "needs_you:\($0):row" })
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
