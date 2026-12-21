// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import XCTest
@testable import VaporApp

@MainActor
final class RexGridRefreshTests: XCTestCase {
    private let features = DaemonFeatures(version: nil, features: ["rex-session-grid-v1"], host: "demo")

    private func task(_ id: String, _ created: UInt64, _ updated: UInt64, _ title: String,
                      _ block: String? = nil, project: String = "park") -> TaskRecord {
        TaskRecord(id: id, prompt: "", title: title, provider: .codex, cwd: "", project: project,
                   rexSession: "", rexBlock: block ?? "block:\(id)", sessionId: "wrapper-\(id)",
                   pid: UInt32(created), state: .working, headline: "", createdAtSecs: created,
                   updatedAtSecs: updated, hostId: "demo")
    }

    // spec[verify session.grid.pin] spec[verify session.grid.semantic] spec[verify session.grid.recent]
    func testRexFollowsProjectOrderAndPinsButNeverTemporaryViews() throws {
        let a = task("a", 30, 50, "Repair bridges"), b = task("b", 20, 70, "Paint signs")
        let c = task("c", 10, 60, "Plan bridges")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [a, b, c])
        let model = MainWindowModel(defaults: nil)
        func grid() -> RexSessionGrid? { model.rexGrid(store, rows: model.gridDocument(store), features: features) }
        func assertOrder(_ order: [TaskRecord], line: UInt = #line) {
            XCTAssertEqual(model.drawn(store).map(\.id), order.map(\.id), line: line)
            XCTAssertEqual(grid(), RexSessionGrid(features: features, ordered: order), line: line)
        }
        assertOrder([a, c, b])
        model.togglePin(c, store: store)
        assertOrder([c, a, b])
        model.chooseGrouping(.topics)
        XCTAssertNil(grid())
        model.chooseOrder(.latest)
        XCTAssertEqual(model.drawn(store).map(\.id), ["c", "b", "a"])
        XCTAssertNil(grid())
        model.chooseOrder(.map)
        model.filter = "bridges"
        XCTAssertNil(grid())
        model.filter = ""
        model.showsArchive = true
        XCTAssertNil(grid())
        model.showsArchive = false
        assertOrder([c, a, b])
        // Renders and offline journeys can exercise the projection but cannot send it.
        XCTAssertNil(RexGridRefresh.snapshot(store, model: model))
    }

    // spec[verify session.grid.stable-order]
    func testAChangedTitleDoesNotMoveCellsAndLiveActivityNeverRearrangesRex() throws {
        let a = task("a", 30, 30, "Repair bridges")
        let b = task("b", 20, 20, "Paint signs")
        let c = task("c", 10, 10, "Draw a map")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [a, b, c])
        let model = MainWindowModel(defaults: nil)
        func grid() -> RexSessionGrid? { model.rexGrid(store, rows: model.gridDocument(store), features: features) }
        let initial = try XCTUnwrap(grid())
        XCTAssertEqual(model.drawn(store).map(\.id), ["a", "b", "c"])
        store.state.tasks[2] = task("c", 10, 40, "Repaint bridges")
        XCTAssertEqual(model.drawn(store).map(\.id), ["a", "b", "c"])
        XCTAssertEqual(grid(), initial)
        model.filter = "bridge"
        XCTAssertEqual(model.drawn(store).map(\.id), ["a", "c"])
        model.filter = ""
        XCTAssertEqual(grid(), initial)
        model.chooseOrder(.latest)
        XCTAssertEqual(model.drawn(store).map(\.id), ["c", "a", "b"])
        XCTAssertNil(grid())
        model.chooseGrouping(.projects)
        XCTAssertEqual(grid(), initial)
        store.state.tasks.insert(task("d", 40, 60, "More signs"), at: 0)
        XCTAssertEqual(model.drawn(store).map(\.id), ["a", "b", "c", "d"])
        store.state.tasks.removeAll { $0.id == "b" }
        XCTAssertEqual(model.drawn(store).map(\.id), ["a", "c", "d"])
        model.chooseGrouping(.topics)
        XCTAssertNil(grid())
        model.chooseGrouping(.projects)
        XCTAssertEqual(model.drawn(store).map(\.id), ["a", "c", "d"])
    }

    func testPaneReattachmentChangesTheRequestWithoutChangingTheOrder() throws {
        let first = task("one", 10, 30, "Test")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [first])
        let model = MainWindowModel(defaults: nil)
        let rows = model.gridDocument(store)
        let before = try XCTUnwrap(model.rexGrid(store, rows: rows, features: features))
        store.state.tasks = [task("one", 10, 40, "Test", "block:other")]
        let after = model.gridDocument(store)
        XCTAssertNotEqual(before, model.rexGrid(store, rows: after, features: features))
    }

    // spec[verify session.grid.stable-order]
    func testReconnectAndRegroupingPlaceOnlyNewcomers() throws {
        let a = task("a", 30, 30, "One", project: "A")
        let b = task("b", 20, 20, "Two", project: "B")
        let c = task("c", 10, 10, "Three", project: "C")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [a, b, c])
        let model = MainWindowModel(defaults: nil)
        func ids() -> [String] { model.drawn(store).map(\.id) }
        XCTAssertEqual(ids(), ["a", "b", "c"])
        let changed = task("c", 10, 44, "Edited", project: "A")
        store.state.tasks = [changed, a, b]
        XCTAssertEqual(ids(), ["a", "b", "c"])
        store.state.tasks = []
        XCTAssertEqual(ids(), [])
        store.state.tasks = [changed, b, a]
        XCTAssertEqual(ids(), ["a", "b", "c"])
        let d = task("d", 40, 40, "New", project: "A")
        let e = task("e", 50, 50, "New", project: "B")
        store.state.tasks = [e, d, changed, a, b]
        XCTAssertEqual(ids(), ["a", "b", "e", "c", "d"])
        store.state.tasks.removeAll { $0.id == "e" }
        XCTAssertEqual(ids(), ["a", "b", "c", "d"])
    }

    func testOnlyTheCurrentGestureCanSendAndALostReceiptCannotReplay() async throws {
        let first = task("a", 20, 20, "Draw")
        let moved = task("b", 10, 10, "Paint")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [first, moved])
        let model = MainWindowModel(defaults: nil)
        func snapshot() throws -> RexGridRefresh.Request {
            let grid = try XCTUnwrap(model.rexGrid(store, rows: model.arrangement(store), features: features))
            return .init(generation: 1, revision: store.marks.revision, grid: grid)
        }
        let before = try snapshot()
        model.drop(moved, on: first, store: store)
        let after = try snapshot()
        let id = moved.hostIdentity
        var attempts = 0
        let reconnected = RexGridRefresh.Request(generation: 2, revision: after.revision, grid: after.grid)
        for stale in [nil, before, reconnected] {
            await RexGridRefresh.send(id, from: before, to: after, current: { stale }) { _ in attempts += 1 }
        }
        await RexGridRefresh.send(id, from: before, to: reconnected, current: { reconnected }) { _ in attempts += 1 }
        await RexGridRefresh.send(id, from: after, to: after, current: { after }) { _ in attempts += 1 }
        XCTAssertEqual(attempts, 0)
        await RexGridRefresh.send(id, from: before, to: after, current: { after }) { move in
            XCTAssertEqual(move, after.grid.movement(of: id, from: before.grid))
            attempts += 1
            throw TestFailure.unavailable
        }
        XCTAssertEqual(attempts, 1)
    }

    private enum TestFailure: Error { case unavailable }
}
