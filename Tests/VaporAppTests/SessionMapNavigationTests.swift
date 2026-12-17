// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionMapNavigationTests: XCTestCase {
    private let now: UInt64 = 1_765_000_600

    private func row(_ id: String, _ start: UInt64, _ update: UInt64, _ project: String,
                     state: TaskState = .working, wrapper: String? = nil) -> TaskRecord {
        let question = state == .waiting ? TaskAttention(kind: .question, message: "Which edition?", sinceSecs: update) : nil
        return TaskRecord(id: id, prompt: "OK", title: "Check \(project) \(id)", provider: .codex, cwd: "",
                          project: project, rexSession: "", sessionId: wrapper, state: state, headline: "",
                          createdAtSecs: start, updatedAtSecs: update, attention: question)
    }

    // spec[verify session.grid.recent] spec[verify session.grid.identity] spec[verify session.grid.keep-finished]
    func testReturnToTheSameSessionPreservesSavedOrderAndKeepsFinishedTurnsOpen() throws {
        let a = row("one", 50, 60, "park"), b = row("two", 40, 80, "desk"), c = row("three", 30, 70, "park")
        let pin = row("pin", 55, 90, "park")
        let m = row("m", 10, 99, "desk"), n = row("n", 20, 100, "desk")
        let ended = row("old", 1, 110, "desk", state: .exited)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [a, b, c, m, n, pin, ended])
        var marks = SessionMarks()
        marks.update(pin, nowMs: 5) { $0.pinned = true }
        marks.update(m, nowMs: 5) { $0.gridKey = "B" }
        marks.update(n, nowMs: 5) { $0.gridKey = "D" }
        store.marks.replaceForJourney(marks, now: Date(timeIntervalSince1970: TimeInterval(now)))
        let model = MainWindowModel(defaults: nil)
        let initial = model.walkOrder(store)
        XCTAssertEqual(initial, ["pin", "one", "three", "two", "m", "n", "old"])
        let frozen = store.marks.revision
        model.select("three", store: store)
        model.chooseOrder(.latest)
        XCTAssertEqual(model.walkOrder(store), ["pin", "two", "three", "one", "m", "n", "old"])
        XCTAssertEqual(model.panelTask(store), c)
        model.moveSelection(by: 1, store: store, across: true)
        XCTAssertEqual(model.selectedTask(store), a)
        let finished = row("one", 50, 111, "park", state: .idle)
        store.state.tasks[0] = finished
        XCTAssertEqual(model.walkOrder(store), ["pin", "one", "two", "three", "m", "n", "old"])
        model.chooseOrder(.map)
        XCTAssertEqual(model.walkOrder(store), initial)
        XCTAssertEqual(model.selectedTask(store), finished)
        XCTAssertEqual(model.layout(store).recent, [ended])
        XCTAssertEqual(store.marks.revision, frozen)
        store.state.tasks[0] = row("one", 50, 112, "park", state: .failed)
        XCTAssertEqual(model.layout(store).recent.map(\.id), ["one", "old"])
        XCTAssertFalse(store.marks.isArchived(finished))
    }

    // spec[verify session.grid.fallback] spec[verify session.grid.semantic]
    func testSearchNarrowsTheSameMapAndAReboundWrapperCannotUseOldContext() {
        let items = (1...45).map { i in
            row("r\(i)", UInt64(i), 60, i.isMultiple(of: 2) ? "park" : "train")
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: items)
        let model = MainWindowModel(defaults: nil)
        let rows = model.arrangement(store)
        XCTAssertNil(SessionMapController.Request(store, sessions: items, rows: rows))
        let full = model.layout(store).sessions
        XCTAssertEqual(rows.openCount, 45)
        store.state.tasks[2] = row("r3", 3, 70, "train", wrapper: "other")
        XCTAssertEqual(rows.bindingRevision, 1)
        XCTAssertEqual(model.layout(store).sessions.map(\.id), full.map(\.id))
        model.filter = "park"
        XCTAssertEqual(model.layout(store).sessions, full.filter { $0.project == "park" })
        XCTAssertEqual(model.arrangement(store).openCount, 45)
        model.filter = "not-in-the-window"
        XCTAssertTrue(model.walkOrder(store).isEmpty)
        model.filter = ""
        XCTAssertEqual(model.walkOrder(store), full.map(\.id))
        model.chooseDensity(.standard)
        model.zoom(-1)
        XCTAssertEqual(model.chosenDensity, .compact)
        model.compactLayout = true
        model.zoom(-1)
        XCTAssertEqual(model.chosenDensity, .tile)
        model.zoom(1)
        XCTAssertEqual(model.chosenDensity, .list)
        model.chooseDensity(nil)
        XCTAssertNil(model.chosenDensity)
    }

    #if DEBUG
    // spec[verify session.grid.compare] spec[verify session.grid.recent]
    func testMapControlsReachAWaitingSessionWithoutAFilter() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        var tasks: [TaskRecord] = []
        for i in 0..<32 {
            let status: TaskState = [28, 29].contains(i) ? .waiting : .working
            tasks.append(row("window-\(i)", UInt64(i), UInt64(100 - i), "park", state: status))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        var model: MainWindowModel!
        let view = SnapshotRenderer.makeMainWindow(store: store) { current, _ in model = current }
        try SnapshotRenderer.renderPNG(view: view.environment(\.accessibilityEnabled, true), to: temporarySnapshotURL(),
                                       size: CGSize(width: 1180, height: 780)) { host in
            @MainActor func press(_ name: String) throws {
                let control = try SnapshotRenderer.element(in: host, id: "vapor.grid." + name, enabled: true)
                XCTAssertEqual(control.accessibilityPerformPress?(), true)
                RunLoop.main.run(until: Date().addingTimeInterval(0.12))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(model.density, .tile)
            try press("order.latest")
            XCTAssertEqual(model.sessionMap.order, .latest)
            try press("order.map")
            XCTAssertEqual(model.sessionMap.order, .map)
            try press("next-request")
            XCTAssertEqual(model.selectedTask(store)?.id, "window-29")
            model.openNextRequest(store)
            XCTAssertEqual(model.selectedTask(store)?.id, "window-28")
            XCTAssertEqual(model.filter, "")
            XCTAssertEqual(model.walkOrder(store).count, 32)
            XCTAssertFalse(host.window?.isVisible ?? true)
        }
    }
    #endif
}
