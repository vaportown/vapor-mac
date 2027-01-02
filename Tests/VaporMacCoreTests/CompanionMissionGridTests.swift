// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import VaporMacCore

// Linux XCTest passes this instance through its generated async test thunks.
// All grid state and every test stay on the main actor.
@MainActor final class CompanionMissionGridTests: XCTestCase, @unchecked Sendable {
    private let visit = UUID()
    private let grid = CompanionMissionGrid()

    private func state(_ hosts: [String] = ["desk"], selected: String? = nil, asleep: String? = nil) -> PoolState {
        PoolState(connection: .connected(hasInitialSnapshot: true), hosts: hosts.map {
            HostSummary(hostId: $0, name: $0, online: !SessionIdentity.same($0, asleep), lastSeenSecs: 1,
                        projectCount: 1, activeTasks: 1)
        }, selectedHostId: selected)
    }

    private func task(_ host: String? = "desk", id: String = "run", state: TaskState = .working,
                      terminal: Bool = false) -> TaskRecord {
        TaskRecord(id: id, prompt: "Read", title: "Check build", provider: .codex, cwd: "/tmp", project: "research",
                   rexSession: "rex", state: state, headline: "Checking", createdAtSecs: 1, updatedAtSecs: 2,
                   hostId: host, origin: terminal ? .terminal : nil)
    }

    private func page(_ host: String, ids: [String] = ["one"], next: String? = nil,
                      run: String? = nil, status: String = "active") throws -> MissionPage {
        let rows: [[String: Any]] = ids.map { id in [
            "id": id, "host": host, "revision": 1, "status": status, "balance_microfuel": 12,
            "active_run_id": run as Any, "pending_wake": false, "goals": [], "brief": [
                "title": "Review " + id, "project": "research", "cwd": "/tmp", "instructions": "Review",
                "work_class": "routine", "daily_microfuel": 20, "capacity_microfuel": 30,
                "estimate_microfuel": 1, "wake": ["kind": "manual"]
            ]
        ] }
        return try MissionWire.decode(MissionPage.self, from: JSONSerialization.data(withJSONObject: [
            "host": host, "missions": rows, "next_cursor": next as Any
        ]))
    }

    private func show(_ tasks: [TaskRecord] = [], all: [TaskRecord]? = nil, query: String = "") -> CompanionMissionGrid.Projection {
        grid.list(tasks: tasks, allTasks: all ?? tasks, query: query)
    }

    // spec[verify mission.grid.section]
    func testSameIDsOnTwoMacsAndSessionsHaveIndependentTargets() async throws {
        let a = "caf\u{e9}", b = "cafe\u{301}"
        grid.observe(state([a, b, "off"], asleep: "off"), visit: visit, allowed: true)
        let ticket = try XCTUnwrap(grid.request)
        await grid.load(ticket) { host, _ in
            XCTAssertFalse(host == "off")
            return try self.page(host, run: "one")
        }
        let tasks = [task(a, id: "one"), task(b, id: "one"), task("other", id: "one")]
        let list = show(tasks)
        XCTAssertEqual(Set(list.rows.map(\.id)).count, 2)
        XCTAssertEqual(list.sessions.map(\.hostIdentity), [tasks[2].hostIdentity])
        for row in list.rows {
            XCTAssertTrue(SessionIdentity.same(row.id.host, row.manager?.hostId))
            XCTAssertTrue(grid.contains(row.id))
        }
        // All three rows have the same title, folder and session ID.
        // Managers appear beside ordinary rows and share the same list of names.
        let labels = list.rowContexts(visibleSessions: list.sessions)
        XCTAssertEqual(Set(labels.keys), Set(tasks.map(\.hostIdentity)))
        XCTAssertEqual(Set(labels.values).count, 3)
        XCTAssertEqual(Set(list.rowContexts(visibleSessions: []).values).count, 2)
        XCTAssertEqual(Set(list.cursors).count, 4)
        XCTAssertEqual(list.cursors.first, .mission(try XCTUnwrap(list.rows.first).id))
        let snapshot = try XCTUnwrap(list.rows.first { SessionIdentity.same($0.id.host, a) })
        let narrow = list.withManagers { $0.hostIdentity == tasks[0].hostIdentity }
        XCTAssertEqual(narrow.cursors, [.mission(snapshot.id), .session(tasks[0].hostIdentity)])
        XCTAssertEqual(narrow.sessions, list.sessions)
        XCTAssertEqual(narrow.owner(of: tasks[0]), snapshot.id)
        XCTAssertNil(narrow.owner(of: tasks[1]))
        XCTAssertTrue(list.withManagers { _ in false }.cursors.isEmpty)
        grid.observe(state([a, b], selected: a), visit: visit, allowed: true)
        XCTAssertFalse(grid.contains(snapshot.id))
        XCTAssertTrue(show().rows.isEmpty)
        await grid.load(try XCTUnwrap(grid.request)) { host, _ in
            XCTAssertTrue(SessionIdentity.same(host, a))
            return try self.page(host)
        }
        XCTAssertEqual(show().rows.count, 1)
        XCTAssertFalse(grid.contains(snapshot.id))
    }

    // spec[verify list.one] spec[verify ui.focus.navigation]
    func testSessionShortcutsBelongToTheRunningSessionAndNeverItsMission() async throws {
        grid.observe(state(), visit: visit, allowed: true)
        await grid.load(try XCTUnwrap(grid.request)) { host, _ in try self.page(host, run: "run") }
        let session = task()
        let list = show([session])
        let key = try XCTUnwrap(list.rows.first?.id)
        let mission = list.keyboardSelection(.mission(key), in: [session])
        let run = list.keyboardSelection(.session(session.hostIdentity), in: [session])
        XCTAssertEqual(mission.mission, key)
        XCTAssertNil(mission.session)
        XCTAssertEqual(run.session, session)
        XCTAssertNil(run.mission)
        typealias Keys = MainWindowKeys
        func press(_ context: Keys.Context, _ code: UInt16, rex: Bool = false) -> Keys.Intent? {
            Keys.intent(keyCode: code, characters: rex ? "r" : "", command: rex || code == Keys.deleteKey,
                        shift: rex, option: false, control: false, context: context)
        }
        XCTAssertEqual(press(mission.context, Keys.returnKey), .focusPanel)
        XCTAssertNil(press(mission.context, 0, rex: true))
        XCTAssertNil(press(mission.context, Keys.deleteKey))
        XCTAssertEqual(press(run.context, Keys.returnKey), .focusPanel)
        XCTAssertEqual(press(run.context, 0, rex: true), .openSelected)
        XCTAssertEqual(press(run.context, Keys.deleteKey), .archiveSelected)
        grid.observe(state(), visit: UUID(), allowed: true)
        let lost = show([session]).keyboardSelection(.mission(key), in: [session])
        XCTAssertNil(press(lost.context, Keys.returnKey))
        XCTAssertNil(press(lost.context, 0, rex: true))
    }

    // spec[verify mission.grid.section]
    func testOnlyAUniqueLiveRunLeavesTheSessionsSection() async throws {
        grid.observe(state(), visit: visit, allowed: true)
        let ticket = try XCTUnwrap(grid.request)
        await grid.load(ticket) { host, _ in try self.page(host, run: "run") }
        let run = task()
        XCTAssertEqual(show([run]).rows.first?.manager?.hostIdentity, run.hostIdentity)
        XCTAssertTrue(show([run], query: " REseARCH ").sessions.isEmpty)
        XCTAssertEqual(show([run], query: "build").sessions, [run])
        XCTAssertEqual(show([run], all: [run, run]).sessions, [run])
        XCTAssertNil(show([], all: [run]).rows.first?.manager, "An archived row must stay archived")
        for invalid in [task(nil), task("other"), task(state: .exited), task(terminal: true)] {
            XCTAssertEqual(show([invalid]).sessions, [invalid])
        }
        var claimed = run
        for (mission, session) in [("wrong", "run"), ("one", "wrong"), ("one", "run")] {
            claimed.facets["vapor.mission"] = .object(["mission_id": .string(mission), "run_id": .string(session)])
            XCTAssertEqual(show([claimed]).sessions.isEmpty, mission == "one" && session == "run")
        }
        await grid.load(ticket) { host, _ in try self.page(host, ids: ["one", "two"], run: "run") }
        XCTAssertEqual(show([run], query: "one").sessions, [run], "A hidden Mission still competes for the session")
        await grid.load(ticket) { host, _ in try self.page(host, run: "caf\u{e9}") }
        let other = task(id: "cafe\u{301}")
        XCTAssertEqual(show([other]).sessions, [other])
    }

    // spec[verify mission.grid.section] spec[verify ui.focus.navigation]
    func testSessionActionsCannotMoveFromOneMissionToAnotherOrToAnOrdinaryRow() async throws {
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture")
        let run = task()
        grid.observe(state(), visit: visit, allowed: true)
        let ticket = try XCTUnwrap(grid.request)
        await grid.load(ticket) { host, _ in try self.page(host, run: "run") }
        let key = try XCTUnwrap(show([run]).rows.first?.id)
        let original = CompanionMissionGrid.SessionTarget(run, mode: mode, owner: key)
        let ordinary = CompanionMissionGrid.SessionTarget(run, mode: mode)
        func resolve(_ target: CompanionMissionGrid.SessionTarget) -> TaskRecord? {
            target.record(in: [run], mode: mode, list: show([run]))
        }
        XCTAssertEqual(resolve(original), run)
        XCTAssertNil(resolve(ordinary))
        await grid.load(ticket) { host, _ in try self.page(host) }
        XCTAssertTrue(grid.contains(key))
        XCTAssertEqual(original.session.record(in: [run], mode: mode), run, "The same session is still live")
        XCTAssertNil(resolve(original), "The original menu lost its group when the Mission released this run")
        XCTAssertEqual(resolve(ordinary), run)
        await grid.load(ticket) { host, _ in try self.page(host, ids: ["two"], run: "run") }
        XCTAssertNil(resolve(original))
        XCTAssertNil(resolve(ordinary))
        let replacement = try XCTUnwrap(show([run]).rows.first?.id)
        XCTAssertEqual(resolve(.init(run, mode: mode, owner: replacement)), run)
    }

    // spec[verify mission.grid.section] spec[verify ui.focus.navigation]
    func testPausedAndIdleMissionsAreReachableWithoutAnActiveSession() async throws {
        grid.observe(state(), visit: visit, allowed: true)
        let ticket = try XCTUnwrap(grid.request)
        for status in ["paused", "active", "ended"] {
            await grid.load(ticket) { host, _ in try self.page(host, status: status) }
            let list = show([task()])
            XCTAssertEqual(list.sessions.count, 1)
            XCTAssertEqual(list.cursors.count, status == "ended" ? 0 : 1)
            if let row = list.rows.first {
                let session = CompanionMissionGrid.Cursor.session(task().hostIdentity)
                let lines = [list.cursors, [session]]
                XCTAssertEqual(SpatialNavigation.move(rows: lines, current: session, direction: .up, preferredColumn: nil)?.id,
                               .mission(row.id))
            }
        }
    }

    // spec[verify mission.grid.section]
    func testIndependentCursorsIncompleteClaimsAndWithdrawal() async throws {
        grid.observe(state(["desk", "laptop"]), visit: visit, allowed: true)
        await grid.load(try XCTUnwrap(grid.request)) { host, after in
            XCTAssertNil(after)
            return try self.page(host, next: host == "desk" ? "one" : nil, run: "run")
        }
        let run = task()
        XCTAssertTrue(grid.hasMore)
        XCTAssertEqual(show([run]).sessions, [run])
        grid.refresh(more: true)
        await grid.load(try XCTUnwrap(grid.request)) { host, after in
            XCTAssertEqual(host, "desk")
            XCTAssertEqual(after, "one")
            return try self.page(host, ids: ["two"])
        }
        XCTAssertFalse(grid.hasMore)
        XCTAssertTrue(show([run]).sessions.isEmpty)
        XCTAssertEqual(show().rows.count, 3)
        let desk = try XCTUnwrap(show().rows.first { $0.id.host == "desk" }).id
        let laptop = try XCTUnwrap(show().rows.first { $0.id.host == "laptop" }).id
        grid.refresh()
        await grid.load(try XCTUnwrap(grid.request)) { host, after in
            if host == "desk" {
                if after != nil { throw VaporClientError.httpError(statusCode: 403, message: "Withdrawn") }
                return try self.page(host, next: "one")
            }
            return try self.page(host)
        }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(show().rows.map(\.id.host), ["laptop"])
        XCTAssertEqual(show([run]).sessions, [run])
        await grid.load(try XCTUnwrap(grid.request)) { host, _ in try self.page(host) }
        XCTAssertFalse(grid.contains(desk), "A tap from before the withdrawal cannot use a replacement grant")
        XCTAssertTrue(grid.contains(laptop), "A valid peer remains selectable")
        await grid.load(try XCTUnwrap(grid.request)) { host, _ in try self.page(host == "desk" ? "laptop" : "desk") }
        XCTAssertTrue(grid.failed)
        XCTAssertTrue(show().rows.isEmpty)
    }

    // spec[verify mission.grid.section]
    func testReplacedVisitDisconnectedHostOrCancelledRequestCannotRestoreRows() async throws {
        let original = state()
        grid.observe(original, visit: visit, allowed: true)
        let request = try XCTUnwrap(grid.request)
        await grid.load(request) { host, _ in
            self.grid.observe(self.state(asleep: "desk"), visit: self.visit, allowed: true)
            self.grid.observe(original, visit: self.visit, allowed: true)
            return try self.page(host)
        }
        XCTAssertTrue(show().rows.isEmpty)
        await grid.load(request) { _, _ in
            XCTFail("An old task cannot start a read after a reconnect")
            throw CancellationError()
        }
        await grid.load(try XCTUnwrap(grid.request)) { host, _ in
            self.grid.observe(original, visit: UUID(), allowed: true)
            return try self.page(host)
        }
        XCTAssertTrue(show().rows.isEmpty)
        let ticket = try XCTUnwrap(grid.request)
        let cancelled = Task { @MainActor in
            await grid.load(ticket) { host, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return try self.page(host)
            }
        }
        await cancelled.value
        XCTAssertTrue(show().rows.isEmpty)
        await grid.load(ticket) { host, _ in try self.page(host) }
        XCTAssertEqual(show().rows.count, 1)
        grid.observe(original, visit: visit, allowed: false)
        XCTAssertNil(grid.request)
        XCTAssertTrue(show().rows.isEmpty)
        grid.observe(state(["desk", "desk"]), visit: visit, allowed: true)
        XCTAssertNil(grid.request)
        var blocked = original
        blocked.subscriptionRequired = true
        grid.observe(blocked, visit: visit, allowed: true)
        XCTAssertNil(grid.request)
    }
}
