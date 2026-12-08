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

    // spec[verify session.panel.open]
    func testAClickOpensThePanelAtOnceAndArrowsAfterTheyRest() async throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let first = try XCTUnwrap(model.drawn(s).first)
        model.select(first.hostIdentity, store: s)
        XCTAssertEqual(model.panelSelection, first.hostIdentity)

        model.moveSelection(by: 1, store: s, across: true)
        let second = try XCTUnwrap(model.selection)
        XCTAssertNotEqual(second, first.hostIdentity)
        XCTAssertEqual(model.panelSelection, first.hostIdentity, "the panel waits while the arrows move")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.panelSelection, second)

        model.selection = nil
        XCTAssertNil(model.panelSelection)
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
