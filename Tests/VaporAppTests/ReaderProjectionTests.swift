// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import VaporMacCore
import XCTest
@testable import VaporApp

@MainActor
final class ReaderProjectionTests: XCTestCase {
    private func task(_ id: String, host: String = "a", _ headline: String = "Reading files") -> TaskRecord {
        TaskRecord(id: id, prompt: "Build the app", title: "Build \(id)", provider: .codex,
                   cwd: "/fixture", project: "app", rexSession: "fixture", sessionId: "pane-\(id)",
                   state: .working, headline: headline, createdAtSecs: 1, updatedAtSecs: 60, hostId: host)
    }

    private func showing(_ task: TaskRecord, in store: PoolStore) -> MainWindowModel {
        let model = MainWindowModel(defaults: nil)
        model.select(task.hostIdentity)
        model.openPanelNow()
        _ = model.gridDocument(store)
        return model
    }

    // spec[ref session.grid.scale] spec[ref session.live.freshness]
    func testOnlyAnEditToTheOpenSessionWakesItsReader() {
        let first = task("build")
        let store = SnapshotRenderer.makeStore(nowSecs: 120, tasks: [first, task("check"), task("build", host: "b")])
        let model = showing(first, in: store)
        nonisolated(unsafe) var changes = 0
        withObservationTracking { XCTAssertEqual(model.panelTask(store), first) } onChange: { changes += 1 }
        store.state.tasks[1] = task("check", "Editing files")
        store.state.tasks[2] = task("build", host: "b", "Editing files")
        XCTAssertEqual(changes, 0)
        store.state.tasks[0] = task("build", "Running tests")
        XCTAssertEqual(changes, 1)
        withObservationTracking {
            XCTAssertEqual(model.panelTask(store)?.headline, "Running tests")
        } onChange: { changes += 1 }
        // The card can still be waiting for its next paint.
        store.state.tasks[0] = task("build", "Editing files")
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(model.panelTask(store)?.headline, "Editing files")
    }

    func testAcceptedEventsAndListRefreshesKeepTheCurrentBinding() {
        let first = task("build")
        let second = task("check")
        let store = SnapshotRenderer.makeStore(nowSecs: 120, tasks: [])
        PoolReducer.setTasks(state: &store.state, tasks: [first, second])
        let model = showing(first, in: store)
        nonisolated(unsafe) var changed = false
        withObservationTracking { _ = model.panelTask(store) } onChange: { changed = true }
        func deliver(_ item: TaskRecord) {
            let revision = store.state.sessionListRevision
            _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(item), nowSecs: 120)
            XCTAssertEqual(store.state.changedSession(since: revision)?.hostIdentity, item.hostIdentity)
        }
        deliver(task("check", "Editing files"))
        deliver(task("check", "Running tests"))
        XCTAssertFalse(changed)
        let edited = task("build", "Editing files")
        deliver(edited)
        XCTAssertTrue(changed)
        XCTAssertEqual(model.panelTask(store), edited)
        changed = false
        withObservationTracking { _ = model.panelTask(store) } onChange: { changed = true }
        PoolReducer.setTasks(state: &store.state, tasks: [first, second])
        XCTAssertTrue(changed)
        XCTAssertEqual(model.panelTask(store), first)
    }

    func testTheReaderSeesTheCurrentSpellingAndSurvivesAReplacementGrid() {
        let first = task("build", "Café")
        let store = SnapshotRenderer.makeStore(nowSecs: 120, tasks: [first, task("check")])
        let model = showing(first, in: store)
        nonisolated(unsafe) var changed = false
        withObservationTracking { _ = model.panelTask(store) } onChange: { changed = true }
        model.filter = "check"
        _ = model.gridDocument(store)
        let spelling = "Cafe\u{301}"
        store.state.tasks[0] = task("build", spelling)
        XCTAssertTrue(changed)
        XCTAssertEqual(model.panelTask(store).map { Data($0.headline.utf8) }, Data(spelling.utf8))
    }

    func testChangingHostsRemovingTheSessionAndRevokingAccessWakeTheReader() {
        let first = task("build")
        let other = task("build", host: "b")
        let store = SnapshotRenderer.makeStore(nowSecs: 120, tasks: [first, other])
        let model = showing(first, in: store)
        nonisolated(unsafe) var changes = 0
        func watch() {
            withObservationTracking { _ = model.panelTask(store) } onChange: { changes += 1 }
        }
        watch()
        store.state.selectedHostId = "b"
        XCTAssertNil(model.panelTask(store))
        XCTAssertEqual(changes, 1)
        watch()
        store.state.selectedHostId = nil
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(model.panelTask(store), first)
        watch()
        store.state.tasks = [other]
        XCTAssertEqual(changes, 3)
        XCTAssertNil(model.panelTask(store))
        watch()
        store.state.tasks = [first, other]
        XCTAssertEqual(changes, 4)
        XCTAssertEqual(model.panelTask(store), first)
        watch()
        store.state.subscriptionRequired = true
        XCTAssertEqual(changes, 5)
    }

    func testTwoWindowsReadingDifferentSessionsKeepBothBindingsCurrent() {
        let first = task("build")
        let second = task("check")
        let store = SnapshotRenderer.makeStore(nowSecs: 120, tasks: [first, second])
        let a = showing(first, in: store)
        let b = showing(second, in: store)
        nonisolated(unsafe) var changed = Set<String>()
        withObservationTracking { _ = a.panelTask(store) } onChange: { changed.insert("a") }
        withObservationTracking { _ = b.panelTask(store) } onChange: { changed.insert("b") }
        store.state.tasks = [task("build", "Editing files"), task("check", "Running tests")]
        XCTAssertEqual(changed, ["a", "b"])
        XCTAssertEqual(a.panelTask(store)?.headline, "Editing files")
        XCTAssertEqual(b.panelTask(store)?.headline, "Running tests")
        a.select(second.hostIdentity)
        a.openPanelNow()
        XCTAssertEqual(a.panelTask(store), b.panelTask(store))
    }
}
