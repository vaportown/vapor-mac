// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import os
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionMapNavigationTests: XCTestCase {
    private let now: UInt64 = 1_765_000_600

    private func row(_ id: String, _ start: UInt64, _ update: UInt64, _ project: String,
                     state: TaskState = .working, wrapper: String? = nil, title: String? = nil) -> TaskRecord {
        let question = state == .waiting ? TaskAttention(kind: .question, message: "Which edition?", sinceSecs: update) : nil
        return TaskRecord(id: id, prompt: "OK", title: title ?? "Check \(project) \(id)", provider: .codex, cwd: "",
                          project: project, rexSession: "", sessionId: wrapper, state: state, headline: "",
                          createdAtSecs: start, updatedAtSecs: update, attention: question)
    }

    // spec[verify session.grid.stable-order] spec[verify session.grid.activity]
    func testReducerChangesOneCardAndFallsBackForSectionMovesAndSearch() {
        let a = row("a", 50, 60, "park")
        let b = row("b", 40, 50, "park")
        let c = row("c", 30, 40, "park")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [a, b, c])
        let model = MainWindowModel(defaults: nil)
        func event(_ next: TaskRecord) {
            _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(next), nowSecs: now)
        }
        // The first event establishes the reducer's ordering.
        event(row("b", 40, 51, "park"))
        model.chooseOrder(.latest)
        let grid = model.gridDocument(store)
        XCTAssertEqual(model.walkOrder(store), ["a", "b", "c"])
        XCTAssertEqual(grid["c"], c)
        let waiting = row("c", 30, 70, "park", state: .waiting, wrapper: "second")
        event(waiting)
        XCTAssertTrue(grid === model.gridDocument(store))
        XCTAssertEqual(grid["c"], waiting)
        XCTAssertEqual(grid["a"], a)
        XCTAssertEqual(grid.bindingRevision, 1)
        XCTAssertTrue(grid.requests.contains("c"))
        XCTAssertEqual(model.walkOrder(store), ["c", "a", "b"])

        model.filter = "park"
        XCTAssertEqual(model.walkOrder(store), ["c", "a", "b"])
        event(row("c", 30, 71, "station", wrapper: "second"))
        XCTAssertEqual(model.walkOrder(store), ["a", "b"])
        model.filter = ""
        let beforeExit = model.gridDocument(store)
        let exited = row("b", 40, 72, "park", state: .exited)
        event(exited)
        XCTAssertFalse(beforeExit === model.gridDocument(store))
        XCTAssertEqual(model.layout(store).recent, [exited])
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["c", "a"])
    }

    // spec[verify session.grid.scale] spec[verify session.grid.stable-order]
    func testActivityKeepsTheMixedGridThroughItsLimitAndFallsBackAboveIt() {
        // The display replay combines 100 sessions with 16 manager rows.
        // Also exercise both sides of the retention bound without a display.
        let tracked = PoolState.maxTrackedTasks
        for count in [tracked + 16, 2 * tracked, 2 * tracked + 1] {
            let tasks = (0..<count).map { row("row-\($0)", UInt64($0), 300, "park") }
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
            let model = MainWindowModel(defaults: nil)
            let grid = model.gridDocument(store)
            let last = count - 1
            XCTAssertEqual(grid[tasks[last].id], tasks[last])
            let waiting = row(tasks[last].id, UInt64(last), 301, "park", state: .waiting)
            store.state.tasks[last] = waiting
            let current = model.gridDocument(store)
            XCTAssertEqual(grid === current, count <= 2 * tracked, "\(count) rows")
            XCTAssertEqual(current[waiting.id], waiting)
            XCTAssertTrue(current.requests.contains(waiting.id))
            XCTAssertEqual(current[tasks[0].id], tasks[0])
        }
    }

    func testMapTracksReplacedTitlesAndBindingsWithoutReorderingForStateAlone() throws {
        let first = try XCTUnwrap(SessionMapController.Member(row("one", 1, 50, "park"), host: "desk"))
        XCTAssertEqual(first, SessionMapController.Member(row("one", 1, 60, "park", state: .idle), host: "desk"))
        XCTAssertNotEqual(first, SessionMapController.Member(row("one", 1, 60, "park", title: "Read trails"), host: "desk"))
        XCTAssertNotEqual(first, SessionMapController.Member(row("one", 1, 60, "park", wrapper: "next"), host: "desk"))
    }

    // spec[verify session.grid.recent] spec[verify session.grid.fallback]
    func testLatestKeepsLiveTitlesWhileProjectsStaysPutAndSearchRechecksMembership() throws {
        let a = row("a", 50, 60, "park", title: "Bridges")
        let b = row("b", 40, 50, "park", title: "Trails")
        let c = row("c", 30, 40, "park", title: "Gardens")
        let renamed = row("c", 30, 90, "park", title: "Bridges again")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [a, b, c])
        let model = MainWindowModel(defaults: nil)
        XCTAssertEqual(model.walkOrder(store), ["a", "b", "c"])
        model.chooseOrder(.latest)
        let rows = model.gridDocument(store)
        let scroll = SessionScrollActivity()
        XCTAssertEqual(model.walkOrder(store), ["a", "b", "c"])
        scroll.begin(grid: rows)
        store.state.tasks[2] = renamed
        XCTAssertEqual(model.walkOrder(store), ["a", "b", "c"])
        XCTAssertTrue(rows === model.gridDocument(store))
        XCTAssertEqual(rows["c"]?.title, renamed.title)
        scroll.finish()
        XCTAssertEqual(model.walkOrder(store), ["c", "a", "b"])
        model.chooseOrder(.map)
        XCTAssertEqual(model.walkOrder(store), ["a", "b", "c"])
        model.chooseOrder(.latest)
        model.filter = "bridges"
        XCTAssertEqual(model.walkOrder(store), ["c", "a"])
        store.state.tasks[2] = c
        XCTAssertEqual(model.walkOrder(store), ["a"])
        store.state.tasks[2] = renamed
        XCTAssertEqual(model.walkOrder(store), ["c", "a"])
    }

    // spec[verify session.grid.recent] spec[verify session.grid.stable-order]
    func testLatestKeepsManualSlotsWhenFilteringOutPartOfASubjectGroup() {
        let manual = row("m", 60, 70, "park", title: "Bridges manual")
        let a = row("a", 50, 60, "park", title: "Bridges")
        let b = row("b", 40, 50, "park", title: "Trails")
        let c = row("c", 30, 40, "park", title: "Bridges suspension")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [manual, a, b, c])
        let model = MainWindowModel(defaults: nil)
        XCTAssertEqual(model.walkOrder(store), ["m", "a", "c", "b"])
        model.step(manual, by: 2, store: store)
        XCTAssertEqual(model.walkOrder(store), ["a", "c", "m", "b"])
        model.filter = "bridges"
        XCTAssertEqual(model.walkOrder(store), ["a", "c", "m"])
        model.chooseOrder(.latest)
        XCTAssertEqual(model.walkOrder(store), ["a", "c", "m"])
        XCTAssertFalse(SessionGrid.canStep("m", by: 1, layout: model.layout(store)))
        store.state.tasks[2] = row("b", 40, 50, "park", title: "Trails suspension")
        // A hidden session must not move a manual slot when its topic changes.
        XCTAssertEqual(model.walkOrder(store), ["a", "c", "m"])
        model.chooseOrder(.map)
        XCTAssertEqual(model.walkOrder(store), ["a", "c", "m"])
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

    // spec[verify session.marks.order-converges+2] spec[verify session.grid.reorder]
    func testTwoManualMovesLeaveUntouchedNeighborsFreeInBothViewsAndAfterReload() throws {
        let a = row("a", 50, 51, "park"), b = row("b", 40, 90, "desk")
        let c = row("c", 30, 70, "park"), d = row("d", 20, 80, "desk"), e = row("e", 10, 99, "park")
        let items = [a, b, c, d, e]
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: items)
        let model = MainWindowModel(defaults: nil)
        XCTAssertEqual(model.walkOrder(store), ["a", "c", "e", "b", "d"])
        model.select("c", store: store)
        model.drop(b, on: c, store: store)
        XCTAssertEqual(model.walkOrder(store), ["a", "b", "c", "e", "d"])
        XCTAssertEqual(model.arrangement(store).unplaced, ["a", "c", "d", "e"])
        // The on-disk slots contain the canonical order for untouched cells.
        XCTAssertEqual(SessionGrid.personOrder(items, marks: store.marks.marks).map(\.id), ["a", "b", "c", "d", "e"])
        model.chooseOrder(.latest)
        XCTAssertEqual(model.walkOrder(store), ["e", "b", "d", "c", "a"])
        model.step(d, by: 2, store: store)
        XCTAssertEqual(model.walkOrder(store), ["e", "b", "c", "a", "d"])
        XCTAssertEqual(model.arrangement(store).unplaced, ["a", "c", "e"])
        XCTAssertEqual(model.selectedTask(store)?.id, c.id)
        let data = try JSONEncoder().encode(store.marks.marks)
        let saved = try JSONDecoder().decode(SessionMarks.self, from: data)
        let next = SnapshotRenderer.makeStore(nowSecs: now, tasks: items)
        next.marks.replaceForJourney(saved, now: Date(timeIntervalSince1970: TimeInterval(now)))
        let reopened = MainWindowModel(defaults: nil)
        XCTAssertEqual(reopened.walkOrder(next), ["a", "b", "c", "e", "d"])
        reopened.chooseOrder(.latest)
        XCTAssertEqual(reopened.walkOrder(next), ["e", "b", "c", "a", "d"])
        XCTAssertEqual(next.marks.marks, saved)
    }

    // spec[verify ui.focus.navigation] spec[verify session.grid.recent]
    func testVerticalArrowsFollowTheSelectedColumnAfterReordering() {
        let tasks = (1...8).map { (i: Int) -> TaskRecord in
            let update: UInt64 = i == 3 ? 100 : UInt64(50 + i)
            return row("r\(i)", UInt64(i), update, "park")
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        model.gridColumns = 3
        model.select("r6", store: store)
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, "r3")
        model.chooseOrder(.latest)
        XCTAssertEqual(model.navigationRows(store).first?.first, "r3")
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, "r6")

        // Down from column three to the end of a short row. A new update
        // takes that session to column one without changing the window width.
        model.select("r4", store: store)
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, "r1")
        store.state.tasks[0] = row("r1", 1, 101, "park")
        XCTAssertEqual(model.navigationRows(store).first?.first, "r1")
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, "r7")
    }

    // spec[verify session.grid.recent] spec[verify ui.focus.navigation]
    func testColumnSurvivesTwoShortRecentRowsAcrossThePageBoundaryInEitherOrder() {
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        let morning = store.startOfTodaySecs
        let page = 24
        let prior = morning - 86_400
        let open = [row("a", 1, now, "park"), row("b", 2, now - 2, "desk"), row("c", 3, now - 1, "park")]
        let ended = (0..<(page + 2)).map { i -> TaskRecord in
            let time = (i < page ? morning : morning - 60) + UInt64(page + 2 - i)
            return row("ended-\(i)", prior, time, "park", state: .exited)
        }
        store.state.tasks = open + ended
        for order in SessionMap.Order.allCases {
            let model = MainWindowModel(defaults: nil)
            model.panelWait = {}
            model.recentShown = page
            model.gridColumns = 5
            model.chooseOrder(order)
            let initial = model.walkOrder(store)
            XCTAssertEqual(initial.count, open.count + page)
            // The last full row ends in column five. Today has four cells left
            // on the first page. Yesterday has two on the next page.
            model.select("ended-19", store: store)
            for (direction, index) in [(1, 23), (1, 25), (-1, 23), (-1, 19)] {
                model.moveSelection(by: direction, store: store)
                XCTAssertEqual(model.selection, "ended-\(index)")
                XCTAssertTrue(model.walkOrder(store).contains("ended-\(index)"))
            }
            XCTAssertEqual(model.walkOrder(store), initial + ["ended-24", "ended-25"])
        }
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
        XCTAssertEqual(model.zoomDensity, .list)
        model.zoom(1)
        XCTAssertEqual(model.chosenDensity, .compact)
        model.compactLayout = false
        XCTAssertEqual(model.zoomDensity, .compact)
        model.compactLayout = true
        model.zoom(-1)
        XCTAssertEqual(model.chosenDensity, .tile)
        model.zoom(1)
        XCTAssertEqual(model.chosenDensity, .list)
        model.chooseDensity(nil)
        XCTAssertNil(model.chosenDensity)
    }

    // spec[verify session.grid.zoom]
    func testZoomRespectsAvailableCardWidthWithoutChangingTheSavedChoiceOnResize() {
        let model = MainWindowModel(defaults: nil)
        model.chooseDensity(.large)
        model.gridZoomLimit = .largestCard(width: 352)
        XCTAssertEqual(model.zoomDensity, .standard)
        XCTAssertEqual(model.zoomTarget(1), .standard)
        model.zoom(1)
        XCTAssertEqual(model.chosenDensity, .large)
        model.gridZoomLimit = .largestCard(width: 272)
        XCTAssertEqual(model.zoomDensity, .list)
        model.zoom(-1)
        model.zoom(1)
        XCTAssertEqual(model.chosenDensity, .large)
        model.gridZoomLimit = .largestCard(width: 360)
        XCTAssertEqual(model.zoomDensity, .large)
        model.gridZoomLimit = .largestCard(width: 352)
        model.zoom(-1)
        XCTAssertEqual(model.chosenDensity, .compact)
        model.zoom(1)
        model.zoom(1)
        XCTAssertEqual(model.chosenDensity, .standard)
    }

    // spec[verify session.grid.zoom]
    func testPinchIgnoresSmallChangesAndStopsAtTheOverview() {
        let model = MainWindowModel(defaults: nil)
        model.fittedDensity = .tile
        XCTAssertEqual(SessionGridZoom.step(1.05, from: 1), 0)
        XCTAssertEqual(SessionGridZoom.step(.nan, from: 1), 0)
        model.zoom(SessionGridZoom.step(0.79, from: 1))
        XCTAssertEqual(model.chosenDensity, .overview)
        model.zoom(-1)
        XCTAssertEqual(model.chosenDensity, .overview)
        XCTAssertEqual(SessionGridZoom.step(0.84, from: 0.79), 0)
        model.zoom(SessionGridZoom.step(1, from: 0.79))
        XCTAssertEqual(model.chosenDensity, .tile)
    }

    // spec[verify session.grid.stable-order] spec[verify session.grid.basis]
    func testProjectsKeepsSurvivorsAndNewcomersInPlaceWithTwoCards() {
        let first = row("a", 30, 31, "park")
        let middle = row("b", 20, 21, "map")
        let last = row("c", 10, 11, "park")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, middle, last])
        let model = MainWindowModel(defaults: nil)
        XCTAssertEqual(model.walkOrder(store), ["a", "c", "b"])
        store.state.tasks = [middle, last]
        XCTAssertEqual(model.walkOrder(store), ["c", "b"])
        store.state.tasks = [middle]
        XCTAssertEqual(model.walkOrder(store), ["b"])
        store.state.tasks = [first, middle]
        XCTAssertEqual(model.walkOrder(store), ["b", "a"])
        XCTAssertEqual(SessionMapLegend(.local, map: nil, count: 2).label, "Projects")
    }

    // spec[verify session.grid.basis]
    func testOnlyAnAdmittedProjectionCanClaimTopicGrouping() throws {
        let x = [Float(1)] + [Float](repeating: 0, count: 255)
        let map = try XCTUnwrap(SessionMap.semanticOrder(["a", "b", "c"], vectors: ["a": x, "b": x, "c": x]))
        let label = SessionMapLegend(.learned, map: map, count: 4)
        XCTAssertTrue(label.label.contains("Topics"))
        XCTAssertTrue(label.hint.contains("EmbeddingGemma 2"))
        XCTAssertTrue(label.hint.contains("3 sessions"))
        for basis in [SessionMapController.Basis.local, .busy, .unavailable, .loading, .learned] {
            let fallback = SessionMapLegend(basis, map: nil, count: 4)
            XCTAssertTrue(fallback.label.contains("Projects"))
            XCTAssertFalse(fallback.hint.contains("EmbeddingGemma 2"))
        }
        XCTAssertEqual(SessionMapLegend(.local, map: nil, count: 2).label, "Projects")
        XCTAssertTrue(SessionMapLegend(.local, map: nil, count: 8, relay: true).hint.contains("Local Daemon"))
        XCTAssertTrue(SessionMapLegend(.unavailable, map: nil, count: 5).hint.contains("retry"))
        XCTAssertEqual(SessionMapLegend(.latest, map: map, count: 4).label, "Latest")
    }

    #if DEBUG
    /// Count fits above the controls so a single question can't make the
    /// surrounding scroll document measure its other sections again.
    private struct MeasuredHeader: Layout {
        let fits: OSAllocatedUnfairLock<Int>

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            fits.withLock { $0 += 1 }
            return subviews[0].sizeThatFits(proposal)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
        }
    }

    // spec[verify session.grid.compare] spec[verify session.grid.basis]
    func testFirstAndLastRequestKeepTheSessionHeaderMeasured() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        for (width, control): (CGFloat, String) in [(364, "size"), (520, "order.map")] {
            let tasks = (0..<100).map { row("window-\($0)", UInt64($0), UInt64(100 - $0), "park") }
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
            let model = MainWindowModel(defaults: nil)
            model.chooseDensity(.list)
            let rows = model.gridDocument(store)
            let fits = OSAllocatedUnfairLock(initialState: 0)
            let view = MeasuredHeader(fits: fits) {
                VaporSectionHeader("Sessions · 100") {
                    SessionMapControls(store: store, model: model, overlay: VaporOverlayCoordinator(), width: width,
                                       movable: tasks.count, rows: rows, sessions: tasks, map: nil)
                }
            }
            .environment(\.accessibilityEnabled, true)
            try SnapshotRenderer.renderPNG(view: view, to: temporarySnapshotURL(),
                                           size: CGSize(width: width, height: 80)) { host in
                @MainActor func frame(_ name: String, without: String? = nil) throws -> NSRect {
                    let element = try SnapshotRenderer.element(in: host, id: "vapor.grid." + name,
                                                               enabled: true, excluding: without)
                    return try XCTUnwrap(element.accessibilityFrame?())
                }
                let button = "vapor.grid.next-request"
                let initialFrame = try frame(control, without: button)
                let initial = fits.withLock { $0 }
                XCTAssertGreaterThan(initial, 0)
                for count in [1, 10, 100, 0] {
                    store.state.tasks = tasks.enumerated().map { i, task in
                        i < count ? self.row(task.id, task.createdAtSecs, task.updatedAtSecs, "park", state: .waiting) : task
                    }
                    XCTAssertTrue(rows === model.gridDocument(store))
                    host.layoutSubtreeIfNeeded()
                    if count > 0 {
                        let label = count == 1 ? "1 needs you" : "\(count) need you"
                        let target = try SnapshotRenderer.element(in: host, id: button, text: label, enabled: true)
                        let rect = try XCTUnwrap(target.accessibilityFrame?())
                        XCTAssertGreaterThan(rect.width, 16)
                        XCTAssertLessThanOrEqual(rect.maxX, initialFrame.minX)
                    }
                    XCTAssertEqual(try frame(control, without: count == 0 ? button : nil), initialFrame)
                    XCTAssertEqual(fits.withLock { $0 }, initial, "Width \(width), \(count) requests")
                }
                XCTAssertFalse(host.window?.isVisible ?? true)
            }
        }
    }

    // spec[verify session.grid.compare] spec[verify session.grid.recent]
    func testRequestsUpdateTheVisibleCountWithoutRebuildingZoomAndOrder() throws {
        _ = NSApplication.shared
        let tasks = (0..<16).map { row("window-\($0)", UInt64($0), UInt64(100 - $0), "park") }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        let rows = model.gridDocument(store)
        // The last session has a Mission card of its own.
        let visible = Array(tasks.dropLast())
        let controls = SessionMapControls(store: store, model: model, overlay: VaporOverlayCoordinator(), width: 600,
                                          movable: visible.count, rows: rows, sessions: visible, map: nil)
        let previous = SessionGridMeasurement.active
        let measurement = SessionGridMeasurement()
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
        let view = HStack { controls }.environment(\.accessibilityEnabled, true)
        try SnapshotRenderer.renderPNG(view: view, to: temporarySnapshotURL(),
                                       size: CGSize(width: 600, height: 80)) { host in
            let initial = measurement.mapControlsBodies
            XCTAssertGreaterThan(initial, 0)
            for (index, count) in [(15, 0), (1, 1), (2, 2), (15, 2), (1, 1), (2, 0)] {
                let task = tasks[index]
                let waiting = store.state.tasks[index].needsYou
                store.state.tasks[index] = waiting ? task : self.row(
                    task.id, task.createdAtSecs, task.updatedAtSecs, "park", state: .waiting
                )
                XCTAssertTrue(rows === model.gridDocument(store))
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.layoutSubtreeIfNeeded()
                let id = "vapor.grid.next-request"
                if count == 0 {
                    XCTAssertNil(try? SnapshotRenderer.element(in: host, id: id, timeout: .milliseconds(100)))
                } else {
                    let label = count == 1 ? "1 needs you" : "2 need you"
                    _ = try SnapshotRenderer.element(in: host, id: id, text: label, enabled: true)
                }
                XCTAssertEqual(measurement.mapControlsBodies, initial)
            }
        }
    }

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
            try press("zoom.out")
            XCTAssertEqual(model.chosenDensity, .overview)
            XCTAssertEqual(model.gridColumns, 10)
            try press("zoom.in")
            XCTAssertEqual(model.chosenDensity, .tile)
            try press("size")
            try press("size.standard")
            XCTAssertEqual(model.chosenDensity, .standard)
            try press("size")
            try press("size.fit")
            XCTAssertNil(model.chosenDensity)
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

    // spec[verify session.grid.identity] spec[verify session.grid.zoom]
    func testNarrowMapKeepsItsScaleWhenAPromptNeedsRecovery() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let items = (1...40).map { row("r\($0)", UInt64($0), 60, "park") }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: items)
        let failed = PendingDispatch(id: "draft", prompt: "Check this map", composerText: "Check this map", project: nil,
                                     provider: nil, hostId: nil, connection: store.connectionMode.connectionKey,
                                     createdAtSecs: now, phase: .failed("The Mac was busy.", .refused))
        var model: MainWindowModel!
        let view = SnapshotRenderer.makeMainWindow(store: store) { current, _ in model = current }
        try SnapshotRenderer.renderPNG(view: view.environment(\.accessibilityEnabled, true), to: temporarySnapshotURL(),
                                       size: CGSize(width: 390, height: 780)) { host in
            let order = model.walkOrder(store)
            let first = try XCTUnwrap(order.first)
            XCTAssertEqual(model.gridColumns, 4)
            store.pendingDispatches.enqueue(failed)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(model.density, .overview)
            XCTAssertEqual(model.gridColumns, 4)
            XCTAssertEqual(model.walkOrder(store), [failed.id] + order)
            model.select(first, store: store)
            model.moveSelection(by: -1, store: store, across: true)
            XCTAssertEqual(model.pendingSelection, failed.id)
            model.moveSelection(by: 1, store: store, across: true)
            XCTAssertEqual(model.selection, first)
            XCTAssertFalse(host.window?.isVisible ?? true)
            XCTAssertFalse(store.allowConnections)
        }
    }
    #endif
}
