// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore
import XCTest
@testable import VaporApp

@MainActor
final class RexGridRefreshTests: XCTestCase {
    private let features = DaemonFeatures(version: nil, features: ["rex-session-grid-v1"], host: "demo")

    private func task(_ id: String, _ created: UInt64, _ updated: UInt64, _ title: String,
                      _ block: String? = nil) -> TaskRecord {
        TaskRecord(id: id, prompt: "", title: title, provider: .codex, cwd: "", project: "park",
                   rexSession: "", rexBlock: block ?? "block:\(id)", sessionId: "wrapper-\(id)",
                   pid: UInt32(created), state: .working, headline: "", createdAtSecs: created,
                   updatedAtSecs: updated, hostId: "demo")
    }

    // spec[verify session.grid.pin] spec[verify session.grid.semantic] spec[verify session.grid.recent]
    func testRexFollowsTheKeyboardThroughMapPinsAndLatestButNeverSearchOrArchive() throws {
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
        model.chooseOrder(.latest)
        assertOrder([c, b, a])
        model.filter = "bridges"
        XCTAssertNil(grid())
        model.filter = ""
        model.showsArchive = true
        XCTAssertNil(grid())
        model.showsArchive = false
        assertOrder([c, b, a])
        // Renders and offline journeys can exercise the projection but cannot send it.
        XCTAssertNil(RexGridRefresh(store: store, model: model, rows: model.gridDocument(store)).request)
    }

    func testPaneReattachmentChangesTheRequestWithoutChangingTheOrder() throws {
        let first = task("one", 10, 30, "Test")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, tasks: [first])
        let model = MainWindowModel(defaults: nil)
        let rows = model.gridDocument(store)
        let revision = rows.rexRevision
        let before = try XCTUnwrap(model.rexGrid(store, rows: rows, features: features))
        store.state.tasks = [task("one", 10, 40, "Test", "block:other")]
        let after = model.gridDocument(store)
        XCTAssertTrue(rows !== after || after.rexRevision != revision)
        XCTAssertNotEqual(before, model.rexGrid(store, rows: after, features: features))
    }

    func testRetryRechecksTheConnectionAndNeverAppliesAnOldOrder() async throws {
        let grid = try XCTUnwrap(RexSessionGrid(features: features, ordered: [task("a", 10, 20, "Draw")]))
        let selected = RexGridRefresh.Request(generation: 1, grid: grid)
        var current = selected
        var attempts = 0
        await RexGridRefresh.send(selected, current: { current }, wait: { _ in }) { _ in
            attempts += 1
            current = .init(generation: 2, grid: grid)
            throw TestFailure.unavailable
        }
        XCTAssertEqual(attempts, 1)
        let next = current
        await RexGridRefresh.send(next, current: { current }, wait: { _ in }) { _ in
            attempts += 1
            if attempts == 2 { throw TestFailure.unavailable }
        }
        XCTAssertEqual(attempts, 3)
    }

    private enum TestFailure: Error { case unavailable }
}
