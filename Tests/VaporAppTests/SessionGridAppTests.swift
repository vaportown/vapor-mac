// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionGridAppTests: XCTestCase {
    private func store(_ count: Int = 6) -> PoolStore {
        let now: UInt64 = 1_765_000_000
        return SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: SnapshotRenderer.gridTasks(count: count, nowSecs: now))
    }

    // spec[verify session.grid.context-menu] spec[verify session.archive.list]
    func testTheCellMenuAndTheArchiveMenu() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-0" })
        let titles = GridMenu.items(task: task, store: s, model: model, section: .sessions).map(\.title)
        for wanted in ["Rename…", "Open in Rex", "Pin", "Archive"] { XCTAssertTrue(titles.contains(wanted), wanted) }
        XCTAssertFalse(titles.contains { $0.localizedCaseInsensitiveContains("dismiss") })

        model.archive(task, store: s)
        XCTAssertTrue(s.state.tasks.contains { $0.id == "grid-0" }, "archive keeps the session")
        model.toggleArchive()
        XCTAssertEqual(model.layout(s).archived.map(\.id), ["grid-0"])
        XCTAssertEqual(GridMenu.items(task: task, store: s, model: model, section: .archived).map(\.title), ["Unarchive"])
    }

    func testAClickOpensThePanelAtOnceAndArrowsAfterTheyRest() async throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        var resume: (() -> Void)?
        model.panelWait = { await withCheckedContinuation { continuation in resume = { continuation.resume() } } }
        let first = try XCTUnwrap(model.drawn(s).first)
        model.select(first.hostIdentity, store: s)
        XCTAssertEqual(model.panelSelection, first.hostIdentity)

        model.moveSelection(by: 1, store: s, across: true)
        let second = try XCTUnwrap(model.selection)
        XCTAssertNotEqual(second, first.hostIdentity)
        XCTAssertEqual(model.panelSelection, first.hostIdentity, "the panel waits while the arrows move")
        for _ in 0..<50 where resume == nil { await Task.yield() }
        let rest = try XCTUnwrap(resume)
        resume = nil
        rest()
        for _ in 0..<50 where model.panelSelection != second { await Task.yield() }
        XCTAssertEqual(model.panelSelection, second)

        // Command-R right after an arrow shows the field in the panel at once.
        model.moveSelection(by: 1, store: s, across: true)
        let third = try XCTUnwrap(model.selectedTask(s))
        model.beginRename(third, store: s)
        XCTAssertEqual(model.panelSelection, third.hostIdentity)

        model.selection = nil
        XCTAssertNil(model.panelSelection)
        for _ in 0..<50 where resume == nil { await Task.yield() }
        resume?()
    }

    func testArrowKeysWalkQueuedAndFailedPromptsWhereTheyAreDrawn() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        model.panelWait = {}
        model.gridColumns = 3
        var ledger = PendingDispatchLedger()
        for id in ["dispatch-a", "dispatch-b"] {
            ledger.enqueue(PendingDispatch(id: id, prompt: "prompt \(id)", composerText: "prompt \(id)", project: nil,
                                           provider: .claude, hostId: nil, createdAtSecs: 1_765_000_000))
        }
        ledger.fail("dispatch-a", message: "rex refused")
        s.pendingDispatches = ledger

        let sessions = model.layout(s).sessions.map(\.hostIdentity)
        let walk = model.walkOrder(s)
        XCTAssertEqual(Array(walk.prefix(2 + sessions.count)), ["dispatch-b", "dispatch-a"] + sessions,
                       "the prompts lead the Sessions section, as drawn")

        // Right from nothing lands on the first cell, a queued prompt, and opens its panel.
        model.moveSelection(by: 1, store: s, across: true)
        XCTAssertEqual(model.pendingSelection, "dispatch-b")
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.panelPending(s)?.id, "dispatch-b")
        XCTAssertTrue(model.revealsSelection, "the grid scrolls the cell into view")

        // Down moves one row of three cells: the session under it, in the same column.
        model.moveSelection(by: 1, store: s)
        XCTAssertEqual(model.selection, sessions[1], "two prompts and one session fill the first row")
        XCTAssertNil(model.pendingSelection)

        // Up returns to the prompt, and left and right pass through the failed one.
        model.moveSelection(by: -1, store: s)
        XCTAssertEqual(model.pendingSelection, "dispatch-b")
        model.moveSelection(by: 1, store: s, across: true)
        XCTAssertEqual(model.pendingSelection, "dispatch-a")
        model.moveSelection(by: 1, store: s, across: true)
        XCTAssertEqual(model.selection, sessions[0])

        // The filter hides a prompt from the walk as it hides its cell.
        model.filter = "dispatch-a"
        XCTAssertEqual(model.walkOrder(s).filter { $0.hasPrefix("dispatch-") }, ["dispatch-a"])
    }

    func testTheDividerWidthIsStoredWhenTheDragEnds() throws {
        let suite = "vapor-divider-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = MainWindowModel(defaults: defaults)
        model.chosenGridWidth = 412
        model.chosenGridWidth = 430
        XCTAssertNil(defaults.object(forKey: "vapor.main.gridWidth"), "a drag writes nothing while it moves")
        model.keepGridWidth()
        XCTAssertEqual(defaults.double(forKey: "vapor.main.gridWidth"), 430)
        XCTAssertEqual(MainWindowModel(defaults: defaults).chosenGridWidth, 430)
        model.chosenGridWidth = nil
        model.keepGridWidth()
        XCTAssertNil(defaults.object(forKey: "vapor.main.gridWidth"))
    }

    func testUnpinReturnsTheCellToTheEndOfSessions() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let last = try XCTUnwrap(model.layout(s).sessions.last)
        model.togglePin(last, store: s)
        XCTAssertEqual(model.layout(s).pinned.map(\.id), [last.id])
        model.togglePin(last, store: s)
        XCTAssertTrue(model.layout(s).pinned.isEmpty)
        XCTAssertEqual(model.layout(s).sessions.last?.id, last.id)
    }
}
