// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import SwiftUI
@testable import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

func missionPage(_ host: String, id: String, next: String? = nil) throws -> MissionPage {
    try missionPage(host, ids: [id], next: next)
}

func missionPage(_ host: String, ids: [String], next: String? = nil, running: Bool = false,
                 result: String? = nil, status: MissionStatus = .active, runID: String? = nil,
                 summary: String? = nil, title: String? = nil, project: String = "fixture") throws -> MissionPage {
    let rows: [[String: Any]] = ids.map { id in [
        "id": id, "host": host, "revision": 1, "status": status.rawValue, "balance_microfuel": 12,
        "last_result": result as Any, "last_summary": summary as Any,
        "active_run_id": (running ? (runID ?? id) : nil) as Any,
        "pending_wake": false, "goals": [], "brief": [
            "title": title ?? ("Review " + id), "project": project, "cwd": "/fixture", "instructions": "Review",
            "work_class": "routine", "daily_microfuel": 20, "capacity_microfuel": 30,
            "estimate_microfuel": 1, "wake": ["kind": "manual"]
        ]
    ] }
    return try MissionWire.decode(MissionPage.self, from: JSONSerialization.data(withJSONObject: [
        "host": host, "missions": rows, "next_cursor": next as Any
    ]), localSummaries: summary != nil)
}

private actor DeferredMissionPage {
    private var waiting: CheckedContinuation<MissionPage, Never>?
    private var reader: CheckedContinuation<Void, Never>?

    func read() async -> MissionPage {
        await withCheckedContinuation { reply in
            waiting = reply
            reader?.resume()
            reader = nil
        }
    }

    func waitForRead() async {
        if waiting != nil { return }
        await withCheckedContinuation { reader = $0 }
    }

    func deliver(_ page: MissionPage) {
        waiting?.resume(returning: page)
        waiting = nil
    }
}

@MainActor final class MissionGridTests: XCTestCase {
    private func scope(token: String = "fixture", host: String? = nil, online: Bool = true, live: [String] = ["a", "b"]) -> MissionGridScope {
        let hosts = ["a", "b", "offline"].map {
            HostSummary(hostId: $0, name: $0, online: live.contains($0), lastSeenSecs: 0, projectCount: 0, activeTasks: 0)
        }
        return MissionGridScope(mode: .cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: token),
                                host: host, hosts: hosts, online: online)
    }

    private func session(_ id: String, host: String? = nil, state: TaskState = .working,
                         needsYou: Bool = false) -> TaskRecord {
        TaskRecord(id: id, prompt: "Compile build", title: "Mission: Review run", provider: .codex,
                   cwd: "/work/app", project: "app", rexSession: "rex", state: state,
                   headline: "Reading files", createdAtSecs: id == "run" ? 1 : 2, updatedAtSecs: 3, hostId: host,
                   attention: needsYou ? TaskAttention(kind: .question, message: "Which build?", sinceSecs: 3) : nil)
    }

    private func missionStore(_ tasks: [TaskRecord], hosts: [String] = ["desk"], relay: Bool = false) -> PoolStore {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: tasks, mode: relay ? scope().mode : nil)
        store.state.hosts = hosts.map {
            HostSummary(hostId: $0, name: $0, online: true, lastSeenSecs: 3, projectCount: 1, activeTasks: tasks.count)
        }
        return store
    }

    // spec[verify mission.grid.section] spec[verify session.grid.activity]
    func testMissionResultKeepsSessionPlacementUntilItsRunChanges() async throws {
        let store = missionStore([session("run"), session("other")])
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid
        let source = MissionGridScope(store)
        await grid.load(source) { _, _ in try missionPage("desk", ids: ["run"], running: true) }
        nonisolated(unsafe) var changes = 0
        let first = withObservationTracking {
            model.layout(store).sessions.map(\.id)
        } onChange: { changes += 1 }
        XCTAssertEqual(first, ["other"])
        await grid.refresh(source) { _, _ in try missionPage("desk", ids: ["run"], running: true, result: "Tests passed") }
        XCTAssertEqual(grid.rows.first?.lastResult, "Tests passed")
        XCTAssertEqual(changes, 0)
        await grid.refresh(source) { _, _ in try missionPage("desk", ids: ["run"], running: true, runID: "other") }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["run"])
    }

    // spec[verify mission.grid.section] spec[verify session.grid.activity]
    func testRenamingAMissionUpdatesTheCardAndSearchWithoutRebuildingTheGrid() async throws {
        let store = missionStore([session("other")])
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid
        let scope = MissionGridScope(store)
        func cards(_ query: String) -> [MissionGridItem] {
            grid.sections(store, layout: SessionGridLayout(), archived: false, filter: query).missions
        }
        await grid.load(scope) { _, _ in try missionPage("desk", id: "notes") }
        nonisolated(unsafe) var layoutChanges = 0, titleChanges = 0, projectChanges = 0
        let initial = withObservationTracking { cards("") } onChange: { layoutChanges += 1 }
        let card = try XCTUnwrap(initial.first)
        let titles = withObservationTracking { cards("Notes") } onChange: { titleChanges += 1 }
        XCTAssertTrue(titles.first === card)
        await grid.refresh(scope) { _, _ in try missionPage("desk", ids: ["notes"], title: "Compile") }
        XCTAssertEqual(titleChanges, 1)
        XCTAssertEqual(card.mission.brief.title, "Compile")
        XCTAssertTrue(cards("Notes").isEmpty)
        XCTAssertTrue(cards("compile").first === card)
        let projects = withObservationTracking { cards("vapor") } onChange: { projectChanges += 1 }
        XCTAssertTrue(projects.isEmpty)
        await grid.refresh(scope) { _, _ in
            try missionPage("desk", ids: ["notes"], title: "Compile", project: "Vapor")
        }
        XCTAssertEqual(projectChanges, 1)
        XCTAssertEqual(card.mission.brief.project, "Vapor")
        XCTAssertTrue(cards("vapor").first === card)
        XCTAssertTrue(cards("fixture").isEmpty)
        XCTAssertEqual(layoutChanges, 0)
        await grid.refresh(scope) { _, _ in
            try missionPage("desk", ids: ["notes"], status: .ended, title: "Compile", project: "Vapor")
        }
        XCTAssertEqual(layoutChanges, 1)
        XCTAssertTrue(cards("").isEmpty)
    }

    // spec[verify mission.grid.section] spec[verify session.grid.activity]
    func testMissionSearchTracksTheExactSpellingButIgnoresResultChanges() async throws {
        let store = missionStore([])
        let grid = MissionGrid()
        let scope = MissionGridScope(store)
        func cards(_ query: String) -> [MissionGridItem] {
            grid.sections(store, layout: SessionGridLayout(), archived: false, filter: query).missions
        }
        let first = "caf\u{e9}", second = "cafe\u{301}"
        await grid.load(scope) { _, _ in try missionPage("desk", ids: ["notes"], title: first) }
        let item = try XCTUnwrap(cards("").first)
        nonisolated(unsafe) var changes = 0, redraws = 0
        let initial = withObservationTracking { cards("caf") } onChange: { changes += 1 }
        XCTAssertTrue(initial.first === item)
        await grid.refresh(scope) { _, _ in
            try missionPage("desk", ids: ["notes"], result: "Done", title: first)
        }
        XCTAssertEqual(changes, 0)
        let previous = withObservationTracking { item.mission } onChange: { redraws += 1 }
        XCTAssertEqual(previous.lastResult, "Done")
        await grid.refresh(scope) { _, _ in
            try missionPage("desk", ids: ["notes"], result: "Done", title: second)
        }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(redraws, 1)
        XCTAssertTrue(cards("").first === item)
        XCTAssertTrue(item.mission.brief.title.utf8.elementsEqual(second.utf8))
        XCTAssertEqual(!cards("\u{301}").isEmpty, second.localizedCaseInsensitiveContains("\u{301}"))
    }

    #if DEBUG
    // spec[verify mission.grid.section] spec[verify session.grid.activity]
    func testRefreshingAPagedMissionUpdatesItsCardWithoutRebuildingSessions() async throws {
        _ = NSApplication.shared
        let store = missionStore((0..<24).map { session("session-\($0)") })
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid
        let source = MissionGridScope(store)
        await grid.load(source) { _, _ in try missionPage("desk", ids: ["work"], next: "two", result: "First pass") }
        let overlay = VaporOverlayCoordinator()
        let root = SessionGridView(store: store, model: model, overlayCoordinator: overlay)
            .environment(overlay)
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: root)
        let frame = NSRect(x: 0, y: 0, width: 890, height: 739)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
        host.sizingOptions = []
        host.frame = frame
        window.contentView = host
        let id = "vapor.grid.mission.desk.work"
        func label(moreEnabled: Bool) async throws -> String {
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            let more = try SnapshotRenderer.element(in: host, text: "Show more Missions", inScroll: true)
            XCTAssertEqual(more.isAccessibilityEnabled?(), moreEnabled)
            let card = try SnapshotRenderer.element(in: host, id: id, inScroll: true)
            return card.accessibilityLabel?() ?? ""
        }
        let first = try await label(moreEnabled: true)
        XCTAssertTrue(first.contains("First pass"))
        XCTAssertGreaterThan(measurement.cellBodies, 0)
        let count = measurement.cellBodies
        let delayed = DeferredMissionPage()
        let reading = Task { await grid.refresh(source) { _, _ in await delayed.read() } }
        await delayed.waitForRead()
        XCTAssertTrue(grid.busy)
        let waiting = try await label(moreEnabled: false)
        XCTAssertEqual(waiting, first)
        XCTAssertEqual(measurement.cellBodies, count)
        await delayed.deliver(try missionPage("desk", ids: ["work"], next: "two", result: "Tests passed"))
        await reading.value
        let updated = try await label(moreEnabled: true)
        XCTAssertTrue(updated.contains("Tests passed"))
        XCTAssertFalse(grid.busy)
        XCTAssertEqual(measurement.cellBodies, count)
        await grid.refresh(source) { _, _ in
            try missionPage("desk", ids: ["work"], next: "two", title: "Review changes")
        }
        let renamed = try await label(moreEnabled: true)
        XCTAssertTrue(renamed.contains("Review changes"))
        XCTAssertFalse(renamed.contains("Review work"))
        XCTAssertEqual(measurement.cellBodies, count)
    }
    #endif

    // spec[verify mission.grid.section]
    func testOnlyAVisibleMissionGroupsItsLiveSession() async throws {
        let run = session("run"), other = session("other")
        let store = missionStore([run, other])
        let model = MainWindowModel(defaults: nil)
        let source = MissionGridScope(store)
        await model.missionGrid.load(source) { _, _ in try missionPage("desk", ids: ["run"], running: true) }
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["other"])
        XCTAssertEqual(model.selectionMembership(store), ["run", "other"])
        XCTAssertEqual(model.walkOrder(store), ["run", "other"])
        model.moveSelection(by: 1, store: store, across: true)
        XCTAssertEqual(model.selection, run.hostIdentity)
        model.moveSelection(by: 1, store: store, across: true)
        XCTAssertEqual(model.selection, other.hostIdentity)
        model.filter = "Compile build"
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["other", "run"])
        model.filter = "fixture"
        XCTAssertTrue(model.layout(store).sessions.isEmpty)
        GridMenu.open(run, store: store, model: model)
        model.syncSelection(store)
        XCTAssertEqual(model.panelTask(store)?.id, run.id)
        model.filter = ""
        store.state.awaitingHosts = true
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["other", "run"])
        store.state.awaitingHosts = false
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["other"])
        await model.missionGrid.load(source) { _, _ in throw URLError(.cannotConnectToHost) }
        XCTAssertTrue(model.missionGrid.failed)
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["other", "run"])
    }

    // spec[verify mission.grid.section]
    func testFilterCannotResolveAnAmbiguousRun() async throws {
        let store = missionStore([session("run")])
        let model = MainWindowModel(defaults: nil)
        await model.missionGrid.load(MissionGridScope(store)) { _, _ in
            try missionPage("desk", ids: ["first", "second"], running: true, runID: "run")
        }
        func sections() -> MissionGridSections { model.gridSections(store, rows: model.arrangement(store)) }
        for filter in ["", "first", "second"] {
            model.filter = filter
            XCTAssertTrue(sections().managers.isEmpty, filter)
        }
        store.state.tasks[0].facets["vapor.mission"] = .object(["mission_id": .string("first"), "run_id": .string("run")])
        XCTAssertTrue(sections().managers.isEmpty)
        model.filter = "first"
        XCTAssertEqual(sections().orderedManagers.map(\.id), ["run"])
    }

    // spec[verify mission.grid.section] spec[verify list.one] spec[verify ui.focus.navigation]
    func testMissionHighlightFollowsOnlyTheTwoCardsThatChanged() async throws {
        for running in [false, true] {
            let tasks = running ? ["one", "two", "three"].map { session($0) } : [session("mission/one@desk")]
            let store = missionStore(tasks)
            let model = MainWindowModel(defaults: nil)
            await model.missionGrid.load(MissionGridScope(store)) { _, _ in
                try missionPage("desk", ids: ["one", "two", "three"], running: running,
                                status: running ? .active : .paused)
            }
            let sections = model.gridSections(store, rows: model.arrangement(store))
            let keys = sections.missions.map(\.gridKey)
            guard keys.count == 3 else { return XCTFail("Expected three Mission cards") }
            XCTAssertEqual(sections.managers.count, running ? 3 : 0)
            func selected(_ key: MissionGridKey) -> Bool {
                model.highlightsMission(key, manager: sections.managers[key], store: store)
            }
            func check(_ indices: [Int], after move: () -> Void, selectedIndex: Int?, line: UInt = #line) {
                nonisolated(unsafe) var changed = Set<MissionGridKey>()
                for key in keys {
                    withObservationTracking { _ = selected(key) } onChange: { changed.insert(key) }
                }
                move()
                XCTAssertEqual(changed, Set(indices.map { keys[$0] }), line: line)
                XCTAssertEqual(keys.filter(selected), selectedIndex.map { [keys[$0]] } ?? [], line: line)
            }

            check([0], after: { model.moveToBoundary(last: false, store: store) }, selectedIndex: 0)
            check([0, 1], after: { model.moveSelection(by: 1, store: store) }, selectedIndex: 1)
            check([1, 2], after: { model.moveSelection(by: 1, store: store) }, selectedIndex: 2)
            if running {
                check([], after: { model.moveToBoundary(last: true, store: store) }, selectedIndex: 2)
                check([2], after: { model.selection = nil }, selectedIndex: nil)
            } else {
                // The session has the first Mission's exact placement string.
                check([2], after: { model.moveSelection(by: 1, store: store) }, selectedIndex: nil)
                XCTAssertEqual(model.selection, keys[0].subject)
                check([0], after: { model.moveToBoundary(last: false, store: store) }, selectedIndex: 0)
                check([0], after: { model.filter = "unmatched" }, selectedIndex: nil)
            }
        }
    }

    // spec[verify mission.grid.section] spec[verify list.one] spec[verify ui.focus.navigation]
    func testStandaloneMissionsUseTheirActualPositionsAndReturnOpensTheSameHost() async throws {
        let store = missionStore([session("one"), session("two"), session("three")])
        let model = MainWindowModel(defaults: nil)
        model.missionColumns = 2
        model.gridColumns = 3
        await model.missionGrid.load(MissionGridScope(store)) { _, _ in
            try missionPage("desk", ids: ["a", "b", "c"], status: .paused)
        }
        let keys = model.missionGrid.rows.map(\.gridKey)
        let sessions = model.drawn(store).map(\.hostIdentity)
        XCTAssertEqual(model.walkOrder(store), keys.map(\.subject) + sessions)
        model.moveToBoundary(last: false, store: store)
        XCTAssertEqual(model.focusedMission(store), keys[0])
        XCTAssertNil(model.selectedTask(store))
        XCTAssertNil(model.panelTask(store))
        model.moveSelection(by: 1, store: store, across: true)
        XCTAssertEqual(model.focusedMission(store), keys[1])
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.focusedMission(store), keys[2])
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, sessions[1])
        XCTAssertNil(model.focusedMission(store))
        model.moveSelection(by: -1, store: store)
        model.moveSelection(by: -1, store: store)
        XCTAssertEqual(model.focusedMission(store), keys[1])
        model.focusGridPanel(store)
        XCTAssertEqual(model.pane, .mission(keys[1]))
        XCTAssertNil(model.missionCursor)
        XCTAssertNil(model.selectedTask(store))
    }

    // spec[verify list.one] spec[verify session.live.revocation]
    func testMissionSelectionDoesNotTransferToASessionOrReturnAfterWithdrawal() async throws {
        let store = missionStore([session("mission/review@desk")])
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        let source = MissionGridScope(store)
        await model.missionGrid.load(source) { _, _ in try missionPage("desk", id: "review") }
        let key = try XCTUnwrap(model.missionGrid.rows.first?.gridKey)
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.focusedMission(store), key)
        XCTAssertNil(model.selection)
        XCTAssertFalse(model.compactShowsDetail)
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, key.subject)
        XCTAssertNil(model.focusedMission(store))
        model.moveSelection(by: -1, store: store)
        XCTAssertEqual(model.focusedMission(store), key)
        model.filter = "not present"
        model.filter = ""
        XCTAssertNil(model.missionCursor)
        model.moveSelection(by: 1, store: store)
        await model.missionGrid.refresh(source) { _, _ in try missionPage("desk", ids: []) }
        model.focusGridPanel(store)
        XCTAssertEqual(model.pane, .sessions)
        XCTAssertNil(model.panelFocusRequest)
        model.syncSelection(store)
        await model.missionGrid.refresh(source) { _, _ in try missionPage("desk", id: "review") }
        XCTAssertNil(model.focusedMission(store))
        model.moveToBoundary(last: false, store: store)
        model.focusGridPanel(store)
        XCTAssertEqual(model.pane, .mission(key))
        XCTAssertTrue(model.compactShowsDetail)
    }

    func testUnsentFieldTextProtectsNavigationIntoAStandaloneMission() async throws {
        let store = missionStore([session("current")])
        let model = MainWindowModel(defaults: nil)
        let source = MissionGridScope(store)
        await model.missionGrid.load(source) { _, _ in try missionPage("desk", id: "review") }
        model.select("current", store: store)
        model.fieldDrafts = [UUID()]
        model.moveSelection(by: -1, store: store)
        let request = try XCTUnwrap(model.pendingNavigation)
        XCTAssertEqual(model.panelSelection, "current")
        XCTAssertNil(model.missionCursor)
        await model.missionGrid.refresh(source) { _, _ in try missionPage("desk", ids: []) }
        model.leaveMission(request, store: store)
        XCTAssertEqual(model.panelSelection, "current")
        XCTAssertEqual(model.fieldDrafts.count, 1)
    }

    // spec[verify mission.grid.section]
    func testArrowsUseMissionWidthsAboveDenserSessionTiles() async throws {
        let store = missionStore(["a", "b", "c", "one", "two", "three", "four"].map { session($0) })
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        model.missionColumns = 1
        model.gridColumns = 3
        await model.missionGrid.load(MissionGridScope(store)) { _, _ in
            try missionPage("desk", ids: ["a", "b", "c"], running: true)
        }
        let order = model.walkOrder(store)
        XCTAssertEqual(order.count, 7)
        model.select(try XCTUnwrap(order.first), store: store)
        for i in [1, 2, 3, 6] {
            model.moveSelection(by: 1, store: store)
            XCTAssertEqual(model.selection, order[i])
        }
        for i in [3, 2, 1, 0] {
            model.moveSelection(by: -1, store: store)
            XCTAssertEqual(model.selection, order[i])
        }

        // The rightmost tile borrows the one Mission column for a step.
        // Reversing the step returns to that tile until either grid resizes.
        model.select(order[5], store: store)
        model.moveSelection(by: -1, store: store)
        XCTAssertEqual(model.selection, order[2])
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, order[5])
        model.moveSelection(by: -1, store: store)
        model.missionColumns = 2
        XCTAssertEqual(model.navigationRows(store), [[order[0], order[1]], [order[2]],
                                                     [order[3], order[4], order[5]], [order[6]]])
        model.moveSelection(by: 1, store: store)
        XCTAssertEqual(model.selection, order[3])
    }

    // spec[verify mission.grid.section]
    func testKeyboardArrangesTheCellThatContainsTheSelectionAtBothWidths() async throws {
        for compact in [true, false] {
            let run = session("run")
            let store = missionStore([run, session("other")])
            let model = MainWindowModel(defaults: nil)
            model.compactLayout = compact
            let grid = model.missionGrid
            await grid.load(MissionGridScope(store)) { _, _ in
                try missionPage("desk", ids: ["run", "zeta"], running: true)
            }
            let key = try XCTUnwrap(grid.rows.first?.gridKey)
            XCTAssertEqual(key.id, "run")
            model.moveSelection(by: 1, store: store, across: true)
            let task = try XCTUnwrap(model.selectedTask(store))
            XCTAssertEqual(task.hostIdentity, run.hostIdentity)
            XCTAssertEqual(model.cellMenuID(task, store: store), key.subject)
            XCTAssertFalse(model.canStep(task, by: -1, store: store))
            XCTAssertTrue(model.canStep(task, by: 1, store: store))
            model.step(task, by: 1, store: store)
            XCTAssertEqual(grid.rows.map(\.id), ["zeta", "run"])
            model.togglePin(task, store: store)
            XCTAssertTrue(grid.isPinned(key))
            XCTAssertFalse(store.marks.isPinned(task))
            XCTAssertFalse(model.canStep(task, by: 1, store: store))
            model.filter = "Compile build"
            XCTAssertEqual(model.cellMenuID(task, store: store), "main.session.\(task.hostIdentity)")
            model.togglePin(task, store: store)
            XCTAssertTrue(grid.isPinned(key))
            XCTAssertTrue(store.marks.isPinned(task))
        }
    }

    // spec[verify mission.grid.section] spec[verify session.grid.context-menu+2] spec[verify ui.grid.assistive]
    func testGroupedMenuActionsRemainBoundToTheOriginalMissionAndSession() async throws {
        let run = session("run")
        let store = missionStore([run])
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid
        let source = MissionGridScope(store)
        await grid.load(source) { _, _ in try missionPage("desk", ids: ["run"], running: true) }
        let key = try XCTUnwrap(grid.rows.first?.gridKey)
        let link = GridMenu.MissionBinding(key: key, scope: grid.dragScope)
        let items = GridMenu.sessionActions(task: run, store: store, model: model, mission: link)
        XCTAssertEqual(items.map(\.title), ["Open in Rex", "Archive session"])
        XCTAssertEqual(items.first?.shortcut, VaporShortcut.openInRex)
        let archive = try XCTUnwrap(items.last)
        XCTAssertEqual(archive.shortcut, VaporShortcut.archive)
        XCTAssertTrue(GridMenu.isCurrent(run, store: store, model: model, mission: link))
        XCTAssertFalse(GridMenu.isCurrent(run, store: store, model: model, mission: .init(key: key, scope: UUID())))
        archive.action()
        XCTAssertEqual(store.notice?.message, "Stop this session before archiving it.")
        store.notice = nil
        // The run itself is current after relinking. Its old Mission is not.
        await grid.load(source) { _, _ in try missionPage("desk", ids: ["replacement"], running: true, runID: "run") }
        XCTAssertTrue(GridMenu.isCurrent(run, store: store, model: model))
        XCTAssertFalse(GridMenu.isCurrent(run, store: store, model: model, mission: link))
        archive.action()
        XCTAssertNil(store.notice)
        XCTAssertFalse(store.marks.isArchived(run))
    }

    // spec[verify mission.grid.section]
    func testHostAndRunMustAgreeEvenWithTheSameTitle() async throws {
        let run = session("run", host: "a"), peer = session("run", host: "b")
        let store = missionStore([run, peer], hosts: ["a", "b"], relay: true)
        let model = MainWindowModel(defaults: nil)
        let source = MissionGridScope(store)
        await model.missionGrid.load(source) { host, _ in
            try missionPage(XCTUnwrap(host), ids: ["run"], running: host == "a")
        }
        func sections() -> MissionGridSections { model.gridSections(store, rows: model.arrangement(store)) }
        XCTAssertEqual(sections().orderedManagers.map(\.hostIdentity), [run.hostIdentity])
        XCTAssertEqual(sections().layout.sessions.map(\.hostIdentity), [peer.hostIdentity])
        store.state.tasks[0].facets["vapor.mission"] = .object(["mission_id": .string("elsewhere"), "run_id": .string("run")])
        XCTAssertTrue(sections().managers.isEmpty)
        XCTAssertEqual(sections().layout.sessions.count, 2)
        store.state.tasks[0] = session("run", host: "a", state: .exited)
        XCTAssertTrue(sections().managers.isEmpty)
        XCTAssertEqual(sections().layout.recent.map(\.hostIdentity), [run.hostIdentity])
        store.state.tasks[0] = run
        store.connectionModeOverride = scope(token: "different").mode
        XCTAssertFalse(sections().showsMissions)
        XCTAssertEqual(sections().layout.sessions.count, 2)
    }

    // spec[verify mission.grid.section]
    func testEndedMissionsShareTheArchiveAndLeaveLiveSessionsReachable() async throws {
        let store = missionStore([session("run")])
        let model = MainWindowModel(defaults: nil)
        let scope = MissionGridScope(store)
        func sections() -> MissionGridSections { model.gridSections(store, rows: model.arrangement(store)) }
        await model.missionGrid.load(scope) { _, _ in
            try missionPage("desk", ids: ["run"], running: true, status: .paused)
        }
        XCTAssertEqual(sections().missions.map(\.status), [.paused])
        XCTAssertEqual(sections().orderedManagers.map(\.id), ["run"])
        await model.missionGrid.refresh(scope) { _, _ in
            try missionPage("desk", ids: ["run"], running: true, status: .ended)
        }
        XCTAssertFalse(sections().showsMissions)
        XCTAssertEqual(sections().layout.sessions.map(\.id), ["run"])
        model.showsArchive = true
        XCTAssertTrue(sections().showsMissions)
        XCTAssertEqual(sections().missions.map(\.status), [.ended])
        XCTAssertTrue(sections().managers.isEmpty)
        let ended = try XCTUnwrap(sections().missions.first?.gridKey)
        XCTAssertEqual(model.walkOrder(store), [ended.subject])
        model.moveToBoundary(last: true, store: store)
        XCTAssertEqual(model.focusedMission(store), ended)
        model.filter = "unrelated"
        XCTAssertNil(model.missionCursor)
        XCTAssertFalse(sections().showsMissions)
        model.filter = "review"
        XCTAssertTrue(sections().showsMissions)
    }

    func testRefreshFollowsNewCursorsWithoutHidingLoadedRowsOrStartingASecondRead() async throws {
        let grid = MissionGrid(), source = scope()
        let read: MissionGrid.Read = { host, cursor in
            if host == "b" { return try missionPage("b", id: "other") }
            return try missionPage("a", id: cursor == nil ? "b" : "c", next: cursor == nil ? "b" : nil)
        }
        await grid.load(source, read: read)
        await grid.load(source, nextPage: true, read: read)
        XCTAssertEqual(grid.rows.map(\.id), ["b", "other", "c"])
        let delayed = DeferredMissionPage()
        let refreshing = Task {
            await grid.refresh(source) { host, cursor in
                if host == "b" {
                    XCTAssertNil(cursor)
                    return try missionPage("b", id: "other", next: "other")
                }
                if cursor == nil { return await delayed.read() }
                XCTAssertEqual(cursor, "a")
                return try missionPage("a", id: "b", next: "b")
            }
        }
        await delayed.waitForRead()
        XCTAssertTrue(grid.busy)
        XCTAssertEqual(grid.rows.map(\.id), ["b", "other", "c"])
        await grid.refresh(source) { _, _ in XCTFail("Already refreshing"); throw URLError(.cancelled) }
        await delayed.deliver(try missionPage("a", id: "a", next: "a"))
        await refreshing.value
        XCTAssertEqual(grid.rows.map(\.id), ["a", "b", "other"])
        XCTAssertEqual(grid.more, [Data("a".utf8): "b", Data("b".utf8): "other"])
        await grid.refresh(scope(host: "a")) { _, _ in XCTFail("Wrong scope"); throw URLError(.cancelled) }
        XCTAssertFalse(grid.failed)
    }

    // spec[verify mission.grid.section]
    func testMissionAndSessionButtonsOpenDistinctDetailsAtBothWidths() async throws {
        _ = NSApplication.shared
        for size in [MainWindowMetrics.compactPreviewSize, CGSize(width: 1_378, height: 934)] {
            let run = session("run", state: .waiting, needsYou: true)
            let store = missionStore([run, session("other")])
            let model = MainWindowModel(defaults: nil)
            model.compactLayout = size.width < 620
            let source = MissionGridScope(store)
            await model.missionGrid.load(source) { _, _ in try missionPage("desk", ids: ["run"], running: true) }
            let key = try XCTUnwrap(model.missionGrid.rows.first?.gridKey)
            let overlay = VaporOverlayCoordinator()
            let root = SessionGridView(store: store, model: model, overlayCoordinator: overlay)
                .environment(overlay)
                .environment(\.accessibilityEnabled, true)
            let host = NSHostingView(rootView: root)
            let rect = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            host.sizingOptions = []
            host.frame = rect
            window.contentView = host
            let card = try SnapshotRenderer.element(in: host, id: "vapor.grid.mission.desk.run", inScroll: true)
            let label = try XCTUnwrap(card.accessibilityLabel?())
            XCTAssertTrue(label.contains("Needs you"))
            XCTAssertFalse(label.contains("Pass admitted"))
            XCTAssertEqual(card.accessibilityPerformPress?(), true)
            XCTAssertEqual(model.pane, .mission(key))
            let button = try SnapshotRenderer.element(in: host, id: "vapor.grid.mission.session.desk.run", inScroll: true)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            XCTAssertEqual(model.pane, .sessions)
            XCTAssertEqual(model.panelTask(store)?.hostIdentity, run.hostIdentity)
            XCTAssertEqual(model.walkOrder(store), ["run", "other"])
            store.state.tasks[0] = session("run")
            var updated = ""
            for _ in 0..<12 {
                await Task.yield()
                let current = try SnapshotRenderer.element(in: host, id: "vapor.grid.mission.desk.run")
                updated = current.accessibilityLabel?() ?? ""
                if updated.contains("Reading files") { break }
            }
            XCTAssertTrue(updated.contains("Reading files"))
            XCTAssertFalse(updated.contains("Needs you"))

            await model.missionGrid.refresh(source) { _, _ in throw URLError(.cannotConnectToHost) }
            let read = model.missionGridRead(on: source)
            let retry = try SnapshotRenderer.element(in: host, id: "vapor.grid.missions.retry", enabled: true)
            XCTAssertEqual(retry.accessibilityPerformPress?(), true)
            XCTAssertNotEqual(model.missionGridRead(on: source), read)
        }
    }

    // spec[verify markdown.rich.shared] spec[verify mission.grid.section]
    func testGridReadsTheFormattedMissionResultAndUpdatesTheSameCell() throws {
        func cell(_ result: String, summary: String? = nil) throws -> some View {
            let mission = try XCTUnwrap(missionPage("desk", ids: ["run"], result: result, summary: summary).missions.first)
            return VaporMissionCell(mission, host: nil, density: .standard, selected: false, needsYou: false) {}
                .environment(\.accessibilityEnabled, true)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 290, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: try cell("Review tests"))
        host.sizingOptions = []
        host.frame = window.contentLayoutRect
        window.contentView = host
        defer { window.contentView = nil }
        let id = "vapor.grid.mission.desk.run"
        let row = try SnapshotRenderer.element(in: host, id: id)
        let reference = try XCTUnwrap(row.accessibilityLabel?())
        XCTAssertTrue(reference.contains("Review tests"))
        let result = "## Result\n\n- Review **tests**"
        host.rootView = try cell(result)
        let expected = reference.replacingOccurrences(of: "Review tests", with: "Excerpt · Result • Review tests")
        _ = try SnapshotRenderer.element(in: host, id: id, text: expected)
        host.rootView = try cell(result, summary: "Check tests")
        let summarized = reference.replacingOccurrences(of: "Review tests", with: "Summary. Check tests")
        _ = try SnapshotRenderer.element(in: host, id: id, text: summarized)
        host.rootView = try cell(result)
        _ = try SnapshotRenderer.element(in: host, id: id, text: expected)
    }

    // spec[verify mission.grid.section] spec[verify markdown.rich.shared]
    func testMissionManagerPreservesCommandsAndFormatsQuestions() throws {
        _ = NSApplication.shared
        let message = "echo **value** `command`"
        func run(_ kind: AttentionKind) -> TaskRecord {
            TaskRecord(id: "run", prompt: "Review", title: "Review", provider: .codex,
                       cwd: "/fixture", project: "fixture", rexSession: "rex", state: .waiting,
                       headline: "", createdAtSecs: 1, updatedAtSecs: 2,
                       attention: TaskAttention(kind: kind, message: message, sinceSecs: 2))
        }
        let mission = try XCTUnwrap(missionPage("desk", ids: ["run"], running: true).missions.first)
        func cell(_ kind: AttentionKind) -> some View {
            let task = run(kind)
            return VaporMissionCell(mission, host: nil, density: .standard, selected: false, needsYou: true,
                                    manager: (task, SessionDisplay(task))) {}
                .environment(\.accessibilityEnabled, true)
        }
        let host = NSHostingView(rootView: cell(.question))
        let rect = NSRect(x: 0, y: 0, width: 380, height: 180)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        host.sizingOptions = []
        host.frame = rect
        window.contentView = host
        let id = "vapor.grid.mission.desk.run"
        let card = try SnapshotRenderer.element(in: host, id: id)
        let label = try XCTUnwrap(card.accessibilityLabel?()).replacingOccurrences(of: message, with: "echo value command")
        XCTAssertTrue(label.contains("Question: echo value command"))
        _ = try SnapshotRenderer.element(in: host, id: id, text: label)
        host.rootView = cell(.permission)
        let command = label.replacingOccurrences(of: "Question: echo value command", with: "Permission: " + message)
        _ = try SnapshotRenderer.element(in: host, id: id, text: command)
    }

    // spec[verify mission.grid.section] spec[verify session.grid.activity]
    func testMissionObservesItsManagerAcrossActivityAndAmbiguity() async throws {
        let mission = try XCTUnwrap(missionPage("desk", ids: ["run"], running: true).missions.first)
        func task(_ id: String, _ model: String, host: String? = nil, waiting: Bool = false) -> TaskRecord {
            TaskRecord(id: id, prompt: "Review", title: "Review", provider: .codex, cwd: "/fixture", project: "fixture",
                       rexSession: id, state: waiting ? .waiting : .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2,
                       hostId: host, model: model,
                       attention: waiting ? TaskAttention(kind: .question, message: "Which build?", sinceSecs: 2) : nil)
        }
        let store = missionStore([task("run", "First"), task("other", "Other")])
        let model = MainWindowModel(defaults: nil)
        await model.missionGrid.load(MissionGridScope(store)) { _, _ in try missionPage("desk", ids: ["run"], running: true) }
        let rows = model.arrangement(store)
        let sections = model.gridSections(store, rows: rows)
        XCTAssertEqual(rows.layout.sessions.count, 2)
        nonisolated(unsafe) var changes = 0
        let first = withObservationTracking {
            sections.manager(for: mission.gridKey, rows: rows)
        } onChange: { changes += 1 }
        XCTAssertEqual(first?.model, "First")
        store.state.tasks[1] = task("other", "Changed", waiting: true)
        XCTAssertEqual(changes, 0)
        store.state.tasks[0] = task("run", "Second", waiting: true)
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(rows === model.arrangement(store))
        let waiting = try XCTUnwrap(sections.manager(for: mission.gridKey, rows: rows))
        XCTAssertEqual(waiting.model, "Second")
        XCTAssertTrue(waiting.needsYou)
        XCTAssertNil(MissionGrid.manager(mission.activeRunId, on: mission.host, in: store.state.tasks, local: false))

        // A named run and a local run can share an ID. Neither can stand in for both.
        let named = task("run", "Named", host: "desk")
        store.state.tasks[1] = named
        let rebound = model.arrangement(store)
        XCTAssertFalse(rows === rebound)
        XCTAssertNil(model.gridSections(store, rows: rebound).manager(for: mission.gridKey, rows: rebound))
        XCTAssertEqual(MissionGrid.manager(mission.activeRunId, on: mission.host, in: store.state.tasks, local: false), named)
        store.state.tasks[0] = task("unrelated", "Other")
        var marks = SessionMarks()
        marks.update(named, nowMs: 3) { $0.pinned = true }
        store.marks.replaceForJourney(marks, now: Date(timeIntervalSince1970: 3))
        let partial = model.arrangement(store)
        XCTAssertEqual(partial.layout.sessions.count, 1)
        let grouped = model.gridSections(store, rows: partial)
        XCTAssertEqual(grouped.manager(for: mission.gridKey, rows: partial), named)
        XCTAssertTrue(grouped.layout.pinned.isEmpty)
        XCTAssertTrue(store.marks.isPinned(named))
    }

    func testGridMissionNavigationWaitsForConsentAcrossBothWidths() throws {
        let s = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])
        let start = try XCTUnwrap(missionPage("desk", id: "edit").missions.first).gridKey
        let other = try XCTUnwrap(missionPage("desk", id: "other").missions.first).gridKey
        let destinations: [MainWindowModel.Navigation.Destination] = [
            .list(clearSelection: false), .list(clearSelection: true), .archive, .newMission,
            .pane(.pool), .pane(.forum), .pane(.settings), .pane(.mission(other)),
            .filter, .settings(.tools), .settings(.accounts), .closeMissions,
        ]
        for compact in [true, false] {
            let window = MainWindowModel(defaults: nil)
            window.compactLayout = compact
            window.selectMission(start)
            window.hasMissionInput = true
            window.request(.pane(.mission(start)), store: s)
            XCTAssertNil(window.pendingNavigation)
            if !compact {
                window.request(.pane(.newSession), store: s)
                XCTAssertNil(window.pendingNavigation)
                XCTAssertTrue(window.hasMissionInput)
                XCTAssertEqual(window.pane, .mission(start))
            }
            for destination in destinations + (compact ? [.pane(.newSession)] : []) {
                window.request(destination, store: s)
                XCTAssertNotNil(window.pendingNavigation)
                XCTAssertFalse(window.showsMissions || window.showsArchive)
                XCTAssertTrue(window.hasMissionInput)
                XCTAssertEqual(window.pane, .mission(start))
                XCTAssertNil(window.filterFocusRequest)
                XCTAssertTrue(window.handleEscape(store: s))
                XCTAssertNil(window.pendingNavigation)
            }
            window.request(.pane(.mission(other)), store: s)
            window.leaveMission(try XCTUnwrap(window.pendingNavigation), store: s)
            XCTAssertEqual(window.pane, .mission(start), "The next Mission is unavailable")
            XCTAssertTrue(window.hasMissionInput)
            XCTAssertTrue(window.handleEscape(store: s))
            let request = try XCTUnwrap(window.pendingNavigation)
            XCTAssertTrue(window.hasMissionInput)
            window.leaveMission(request, store: s)
            XCTAssertEqual(window.pane, .sessions)
            XCTAssertFalse(window.compactShowsDetail || window.hasMissionInput)
        }
    }

    func testFilterFocusWaitsForTheNewSidebarAndCanBeTakenOnlyOnce() throws {
        let s = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])
        let window = MainWindowModel(defaults: nil)
        window.showsMissions = true
        window.request(.filter, store: s)
        let first = try XCTUnwrap(window.filterFocusRequest)
        window.request(.filter, store: s)
        let second = try XCTUnwrap(window.filterFocusRequest)
        XCTAssertFalse(window.consumeFilterFocus(first))
        XCTAssertTrue(window.consumeFilterFocus(second))
        XCTAssertFalse(window.consumeFilterFocus(second))
        window.request(.filter, store: s)
        let cancelled = try XCTUnwrap(window.filterFocusRequest)
        window.request(.pane(.settings), store: s)
        XCTAssertFalse(window.consumeFilterFocus(cancelled))
        XCTAssertNil(window.filterFocusRequest)
    }

    /// spec[test mission.grid.section]
    func testSameIDOnTwoHostsOpensTheSelectedMissionThenReturnsToTheGrid() async throws {
        let window = MainWindowModel(defaults: nil)
        let grid = window.missionGrid
        await grid.load(scope()) { host, _ in try missionPage(XCTUnwrap(host), id: "shared") }
        XCTAssertEqual(grid.rows.map(\.host), ["a", "b"])
        let mission = try XCTUnwrap(grid.rows.last)
        window.selectMission(mission.gridKey)
        XCTAssertEqual(window.pane, .mission(mission.gridKey))
        XCTAssertTrue(window.canShowMission(mission.gridKey, on: scope()))
        XCTAssertNil(window.selection)
        XCTAssertTrue(window.compactShowsDetail)
        let renderer = ImageRenderer(content: VaporMissionCell(mission, host: "Host B", density: .standard,
                                                               selected: true, needsYou: true, open: {}).frame(width: 220))
        XCTAssertNotNil(renderer.cgImage)
        XCTAssertTrue(window.handleEscape(store: SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])))
        XCTAssertEqual(window.pane, .sessions)
        XCTAssertFalse(window.compactShowsDetail)
    }

    private func wakeStore(_ mode: RelayConnectionMode, id: String = "desk") -> PoolStore {
        let store = PoolStore(environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString,
                                           "VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: false, connectionModeOverride: mode)
        store.start()
        let host = HostSummary(hostId: id, name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [host],
                                selectedHostId: mode.isCloudRelay ? id : nil)
        store.sessionsLoaded = true
        return store
    }

    private func wakeFrame(_ data: [String: Any]) throws -> SurfaceFrame {
        try JSONDecoder().decode(SurfaceFrame.self, from: JSONSerialization.data(withJSONObject: data))
    }

    private func wakeResult(_ resource: String, _ value: some Encodable, _ sequence: Int, started: Int = 2) throws -> SurfaceFrame {
        try wakeFrame(["kind": "http", "resource": resource, "status": 200, "sequence": sequence,
                       "started_sequence": started, "body": try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))])
    }

    // spec[verify mission.grid.section] spec[verify ui.action.primary]
    func testWakeKeepsTheEditorButRetiresActionsThroughTheNewHostList() async throws {
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture")
        let store = wakeStore(mode)
        let window = MainWindowModel(defaults: nil)
        await window.missionGrid.load(MissionGridScope(store)) { host, _ in try missionPage(XCTUnwrap(host), id: "shared") }
        let key = try XCTUnwrap(window.missionGrid.rows.first).gridKey
        window.selectMission(key)
        window.hasMissionInput = true
        window.request(.closeMissions, store: store)
        let leave = try XCTUnwrap(window.pendingNavigation)
        let visit = store.missionVisit
        let action = store.harnessReplyCheck(nil)
        let hosts = store.state.hosts
        store.retryTransport(preservingNotice: true)
        XCTAssertFalse(action())
        XCTAssertEqual(visit, store.missionVisit)
        XCTAssertFalse(store.sessionsCurrent)
        XCTAssertNil(store.state.uniqueHost(key.host))
        XCTAssertEqual(store.missionHosts, hosts)
        let paused = MissionGridScope(store)
        XCTAssertTrue(paused.targets.isEmpty)
        window.reconcileMission(on: paused)
        XCTAssertEqual(window.pane, .mission(key))

        store.receive(try wakeFrame(["kind": "connecting", "sequence": 1]))
        store.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
        store.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
        store.receive(try wakeResult("hosts", hosts, 4, started: 1))
        XCTAssertFalse(store.canReadMissions)
        XCTAssertTrue(MissionGridScope(store).keepsVisit(key.host))
        store.receive(try wakeResult("hosts", hosts, 5))
        XCTAssertTrue(store.canReadMissions)
        XCTAssertEqual(visit, store.missionVisit)
        XCTAssertFalse(action())
        window.leaveMission(leave, store: store)
        XCTAssertEqual(window.pane, .mission(key))
        XCTAssertTrue(window.hasMissionInput)
    }

    func testWakeDisarmsTheLocalReaderUntilItsHostAndSessionReturn() throws {
        let store = wakeStore(.local(.defaultLocal))
        let task = try XCTUnwrap(SnapshotRenderer.gridTasks(count: 1, nowSecs: 1_765_000_000).first)
        store.state.tasks = [task]
        let window = MainWindowModel(defaults: nil)
        window.select(task.hostIdentity, store: store)
        window.fieldDrafts = [UUID()]
        let visit = store.missionVisit
        let hosts = store.state.hosts
        store.retryTransport(preservingNotice: true)
        window.syncSelection(store)
        XCTAssertEqual(window.panelSelection, task.hostIdentity)
        XCTAssertEqual(store.missionVisit, visit)
        XCTAssertTrue(store.workspaceInterrupted)
        store.receive(try wakeFrame(["kind": "connecting", "sequence": 1]))
        store.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
        XCTAssertFalse(store.canReadMissions)
        store.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
        XCTAssertFalse(store.canReadMissions)
        store.receive(try wakeResult("hosts", hosts, 4))
        XCTAssertTrue(store.canReadMissions)
        window.syncSelection(store)
        XCTAssertEqual(window.panelSelection, task.hostIdentity)
        store.receive(try wakeResult("tasks", [task], 5))
        window.syncSelection(store)
        XCTAssertFalse(store.workspaceInterrupted)
        XCTAssertEqual(window.panelTask(store)?.hostIdentity, task.hostIdentity)
        XCTAssertEqual(store.missionVisit, visit)
    }

    // spec[verify field.forum.discussions]
    func testWakeKeepsAFieldCommentHiddenUntilAConfirmedProjectList() throws {
        let subject = FieldSubject(kind: .session, id: "reading", host: "desk", project: "books")
        let row = ProjectInfo(name: "books", path: "/books", activeRexSession: true)
        for projects in [[row], []] {
            let store = wakeStore(.local(.defaultLocal))
            let window = MainWindowModel(defaults: nil)
            let hosts = store.state.hosts
            store.state.projects = [row]
            store.retryTransport(preservingNotice: true)
            store.receive(try wakeResult("projects", [row], 1, started: 0))
            store.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
            store.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
            store.receive(try wakeResult("hosts", hosts, 4))
            store.receive(try wakeResult("tasks", [TaskRecord](), 5))
            XCTAssertTrue(store.sessionsCurrent)
            XCTAssertTrue(store.canReadMissions)
            XCTAssertNil(window.workspaceWait(store, restoringField: false))
            XCTAssertEqual(window.workspaceWait(store, restoringField: true), .projects)
            store.receive(try wakeResult("projects", [ProjectInfo](), 6, started: 1))
            store.receive(try wakeFrame(["kind": "http", "sequence": 7, "status": 503, "resource": "projects"]))
            XCTAssertEqual(window.workspaceWait(store, restoringField: true), .projects)
            store.receive(try wakeResult("projects", projects, 8))
            XCTAssertNil(window.workspaceWait(store, restoringField: true))
            XCTAssertEqual(subject.permits(store.connectionMode, projects: store.state.projects), !projects.isEmpty)
        }
    }

    // spec[verify mission.grid.section] spec[verify field.forum.discussions]
    func testWakeRetryPreservesAnEditorWhenTasksOrHostsAreLate() throws {
        for waitingOn in ["tasks", "hosts"] {
            let store = wakeStore(.local(.defaultLocal))
            let host = store.state.hosts
            let visit = store.missionVisit
            let window = MainWindowModel(defaults: nil)
            window.fieldDrafts = [UUID()]
            store.retryTransport(preservingNotice: true)
            store.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
            store.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
            store.receive(try wakeResult("projects", [ProjectInfo](), 4))
            if waitingOn == "tasks" { store.receive(try wakeResult("hosts", host, 5)) }
            else { store.receive(try wakeResult("tasks", [TaskRecord](), 5)) }
            store.receive(try wakeFrame(["kind": "http", "sequence": 6, "status": 503, "resource": waitingOn]))
            XCTAssertTrue(store.isConnected)
            let wait = try XCTUnwrap(window.workspaceWait(store, restoringField: true))
            XCTAssertEqual(wait, waitingOn == "tasks" ? .sessions : .hosts)
            let connection = store.connectionGeneration
            var requests = 0
            func retry() {
                store.retryWorkspace(wait, connection: connection) { requests += 1; return 7 }
            }
            retry()
            retry()
            XCTAssertEqual(requests, 1)
            XCTAssertTrue(store.refreshingWorkspace)
            XCTAssertEqual(visit, store.missionVisit)
            XCTAssertTrue(store.isConnected)
            store.receive(try wakeFrame(["kind": "http", "sequence": 7, "status": 503, "resource": waitingOn, "refresh_generation": 6]))
            XCTAssertTrue(store.refreshingWorkspace)
            store.receive(try wakeFrame(["kind": "http", "sequence": 8, "status": 503, "resource": waitingOn, "refresh_generation": 7]))
            XCTAssertFalse(store.refreshingWorkspace)
            retry()
            XCTAssertEqual(requests, 2)
            store.retryTransport()
            XCTAssertFalse(store.refreshingWorkspace)
            XCTAssertEqual(visit, store.missionVisit)
            store.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
            store.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
            store.receive(try wakeResult("projects", [ProjectInfo](), 4))
            store.receive(try wakeResult("hosts", host, 5))
            store.receive(try wakeResult("tasks", [TaskRecord](), 6))
            XCTAssertNil(window.workspaceWait(store, restoringField: true))
            retry()
            XCTAssertEqual(requests, 2)
        }
    }

    func testAMalformedMacListLetsThePersonRetryWithoutGrantingAccess() {
        let store = wakeStore(.local(.defaultLocal))
        store.state.hosts = []
        store.retryWorkspace(.hosts, connection: store.connectionGeneration) { 1 }
        XCTAssertTrue(store.refreshingWorkspace)
        XCTAssertThrowsError(try wakeFrame(["kind": "http", "sequence": 3, "resource": "hosts",
                                            "refresh_generation": 1, "status": 200, "body": [["missing": "id"]]])) {
            store.receiveMalformedFrame($0)
        }
        XCTAssertFalse(store.refreshingWorkspace)
        XCTAssertFalse(store.canReadMissions)
    }

    func testColdDirectMissionWaitsForOneCurrentOnlineHost() throws {
        let store = wakeStore(.local(.defaultLocal))
        let hosts = store.state.hosts
        store.state.hosts = []
        store.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
        store.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
        let initial = store.missionVisit
        let window = MainWindowModel(defaults: nil)
        window.showsMissions = true
        XCTAssertEqual(window.workspaceWait(store, restoringField: false), .hosts)
        XCTAssertFalse(store.canReadMissions)
        XCTAssertTrue(MissionGridScope(store).targets.isEmpty)
        store.receive(try wakeResult("hosts", hosts, 4, started: 1))
        XCTAssertFalse(store.canReadMissions)
        let offline = HostSummary(hostId: "desk", name: "Studio", online: false, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        for (offset, rows) in [[], hosts + hosts, [offline]].enumerated() {
            store.receive(try wakeResult("hosts", rows, 5 + offset))
            XCTAssertFalse(store.canReadMissions)
            XCTAssertTrue(MissionGridScope(store).targets.isEmpty)
        }
        store.receive(try wakeResult("hosts", hosts, 8))
        XCTAssertTrue(store.canReadMissions)
        XCTAssertEqual(MissionGridScope(store).targets, ["desk"])
        XCTAssertTrue(store.bindsFirstMissionHost(after: initial))
        XCTAssertNil(window.workspaceWait(store, restoringField: false))
    }

    func testACompleteWakeBetweenTwoFramesInterruptsTheStoppedReaderOnce() throws {
        let store = wakeStore(.local(.defaultLocal))
        let window = MainWindowModel(defaults: nil)
        window.didDisplayConnection(store)
        window.showsMissions = true
        window.hasMissionInput = true
        window.request(.closeMissions, store: store)
        XCTAssertNotNil(window.pendingNavigation)
        let visit = store.missionVisit
        let hosts = store.state.hosts
        store.retryTransport(preservingNotice: true)
        store.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
        store.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
        store.receive(try wakeResult("hosts", hosts, 4))
        store.receive(try wakeResult("tasks", [TaskRecord](), 5))
        XCTAssertTrue(store.sessionsCurrent)
        XCTAssertFalse(window.workspaceConnected(store))
        window.didDisplayConnection(store)
        XCTAssertTrue(window.workspaceConnected(store))
        XCTAssertEqual(visit, store.missionVisit)
        XCTAssertNil(window.pendingNavigation)
        XCTAssertTrue(window.showsMissions && window.hasMissionInput)
    }

    func testWakeExpiresTheVisitForAnotherDirectHostAndAnAccessRejection() throws {
        let local = wakeStore(.local(.defaultLocal), id: "é")
        let initial = local.missionVisit
        local.retryTransport(preservingNotice: true)
        local.retryTransport(preservingNotice: true)
        XCTAssertEqual(initial, local.missionVisit)
        XCTAssertTrue(MissionGridScope(local).keepsVisit("é"))
        local.receive(try wakeFrame(["kind": "connected", "sequence": 2]))
        local.receive(try wakeResult("snapshot", PoolSnapshot(generatedAtSecs: 3, accounts: []), 3))
        let peer = HostSummary(hostId: "e\u{301}", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        local.receive(try wakeResult("hosts", [peer], 4))
        XCTAssertNotEqual(initial, local.missionVisit)
        XCTAssertFalse(local.bindsFirstMissionHost(after: initial))
        XCTAssertFalse(MissionGridScope(local).keepsVisit("é"))

        for status in [401, 402, 403] {
            let relay = wakeStore(.cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture"))
            let visit = relay.missionVisit
            relay.retryTransport(preservingNotice: true)
            relay.receive(try wakeFrame(["kind": "http", "sequence": 1, "status": status]))
            XCTAssertTrue(relay.missionHosts.isEmpty)
            XCTAssertFalse(relay.workspaceInterrupted)
            XCTAssertNotEqual(visit, relay.missionVisit)
        }
    }

    func testWakeNeverCarriesAnEditorAcrossPairingChangesOrRestoresDeniedAccess() {
        let url = URL(string: "https://relay.invalid")!
        let mode = RelayConnectionMode.cloudRelay(baseURL: url, token: "fixture")
        let store = wakeStore(mode)
        let original = store.missionVisit
        store.connectionModeOverride = .cloudRelay(baseURL: url, token: "other")
        store.retryTransport(preservingNotice: true)
        XCTAssertTrue(store.missionHosts.isEmpty)
        store.connectionModeOverride = mode
        XCTAssertNotEqual(store.missionVisit, original)

        let retry = wakeStore(mode)
        let previous = retry.missionVisit
        retry.reconnect()
        XCTAssertNotEqual(retry.missionVisit, previous)
        XCTAssertTrue(retry.missionHosts.isEmpty)

        let denied = wakeStore(mode)
        PoolReducer.markSubscriptionRequired(state: &denied.state)
        denied.retryTransport(preservingNotice: true)
        XCTAssertTrue(denied.state.subscriptionRequired)
        XCTAssertTrue(denied.missionHosts.isEmpty)
        XCTAssertFalse(denied.canReadMissions)
    }

    func testSocketRetryKeepsTheMissionVisitWithoutOfferingOfflineHosts() async throws {
        let window = MainWindowModel(defaults: nil)
        await window.missionGrid.load(scope()) { host, _ in try missionPage(XCTUnwrap(host), id: "shared") }
        let key = try XCTUnwrap(window.missionGrid.rows.last).gridKey
        window.selectMission(key)
        let paused = scope(online: false)
        XCTAssertTrue(paused.targets.isEmpty)
        XCTAssertFalse(paused.includes(key.host))
        window.reconcileMission(on: paused)
        XCTAssertEqual(window.pane, .mission(key))
        window.reconcileMission(on: scope())
        XCTAssertEqual(window.pane, .mission(key))
        window.reconcileMission(on: scope(host: "a", online: false))
        XCTAssertEqual(window.pane, .sessions)
        window.selectMission(key)
        window.reconcileMission(on: scope(token: "other", online: false))
        XCTAssertEqual(window.pane, .sessions)
    }

    func testSleepingMacKeepsOnlyItsOwnMissionEditorWithoutOfferingReads() async throws {
        let window = MainWindowModel(defaults: nil)
        await window.missionGrid.load(scope()) { host, _ in try missionPage(XCTUnwrap(host), id: "shared") }
        let key = try XCTUnwrap(window.missionGrid.rows.last).gridKey
        window.selectMission(key)
        window.hasMissionInput = true
        let sleeping = scope(live: ["a"])
        XCTAssertFalse(sleeping.includes(key.host))
        window.reconcileMission(on: sleeping)
        XCTAssertEqual(window.pane, .mission(key))
        window.reconcileMission(on: scope(online: false, live: ["a"]))
        XCTAssertEqual(window.pane, .mission(key))
        window.reconcileMission(on: scope())
        XCTAssertEqual(window.pane, .mission(key))
        let offline = HostSummary(hostId: key.host, name: "Studio", online: false, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
        for retired in [
            scope(token: "new", live: []), scope(host: "a", live: []),
            MissionGridScope(mode: sleeping.mode, host: nil, hosts: [], online: true),
            MissionGridScope(mode: sleeping.mode, host: nil, hosts: [offline, offline], online: false),
        ] {
            window.selectMission(key)
            window.reconcileMission(on: retired)
            XCTAssertEqual(window.pane, .sessions)
        }
    }

    func testUnrelatedPeerChurnPreservesPanelWhileAccountAndSelectedHostChangesCloseIt() async throws {
        let window = MainWindowModel(defaults: nil)
        await window.missionGrid.load(scope()) { host, _ in try missionPage(XCTUnwrap(host), id: "shared") }
        let key = try XCTUnwrap(window.missionGrid.rows.last).gridKey
        window.selectMission(key)
        window.reconcileMission(on: scope(live: ["b"]))
        XCTAssertEqual(window.pane, .mission(key))
        window.reconcileMission(on: scope())
        XCTAssertEqual(window.pane, .mission(key))
        window.reconcileMission(on: scope(host: "a"))
        XCTAssertEqual(window.pane, .sessions)
        window.selectMission(key)
        window.reconcileMission(on: scope(token: "different"))
        XCTAssertEqual(window.pane, .sessions)
        window.selectMission(key)
        window.reconcileMission(on: scope(live: ["a"]))
        XCTAssertEqual(window.pane, .sessions)
    }

    func testReturningFromWorkspaceAndRefreshingAnEmptyGridReadTheSameHostAgain() async throws {
        let window = MainWindowModel(defaults: nil)
        let source = scope(host: "a")
        let first = window.missionGridRead(on: source)
        await window.readMissionGrid(first, allowed: true) { _, _ in
            try MissionWire.decode(MissionPage.self, from: Data(#"{"host":"a","missions":[]}"#.utf8))
        }
        XCTAssertTrue(window.missionGrid.rows.isEmpty)
        window.showsMissions = true
        let creating = window.missionGridRead(on: source)
        await window.readMissionGrid(creating, allowed: true) { _, _ in XCTFail("workspace already owns its reads"); throw URLError(.badURL) }
        window.showsMissions = false
        let returned = window.missionGridRead(on: source)
        XCTAssertNotEqual(creating, returned)
        await window.readMissionGrid(returned, allowed: true) { host, _ in try missionPage(XCTUnwrap(host), id: "created") }
        XCTAssertEqual(window.missionGrid.rows.map(\.id), ["created"])
        window.refreshMissions()
        XCTAssertNotEqual(returned, window.missionGridRead(on: source))
    }

    // spec[verify mission.grid.section]
    func testRetryAndBackKeepEarlierPagesThroughRepeatedInterruptionsOnlyForTheSameMac() async throws {
        let window = MainWindowModel(defaults: nil)
        let grid = window.missionGrid, source = scope(host: "a")
        let read: MissionGrid.Read = { host, after in
            let id = after == nil ? "first" : "second"
            return try missionPage(XCTUnwrap(host), id: id, next: id)
        }
        await window.readMissionGrid(window.missionGridRead(on: source), allowed: true, read: read)
        await grid.load(source, nextPage: true, read: read)
        await grid.refresh(source) { _, _ in throw URLError(.timedOut) }
        XCTAssertTrue(grid.failed)

        window.refreshMissions()
        await window.readMissionGrid(window.missionGridRead(on: source), allowed: true) { _, after in
            if after == nil { return try missionPage("a", id: "added", next: "added") }
            XCTAssertEqual(after, "added")
            throw URLError(.networkConnectionLost)
        }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first", "second"])
        XCTAssertEqual(grid.more, [Data("a".utf8): "second"])

        window.showsMissions = true
        await window.readMissionGrid(window.missionGridRead(on: source), allowed: true) { _, _ in
            XCTFail("The workspace owns this read")
            throw URLError(.cancelled)
        }
        window.showsMissions = false
        await window.readMissionGrid(window.missionGridRead(on: source), allowed: true) { _, _ in throw URLError(.timedOut) }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first", "second"])
        XCTAssertEqual(grid.more, [Data("a".utf8): "second"])

        window.refreshMissions()
        await window.readMissionGrid(window.missionGridRead(on: source), allowed: true, read: read)
        XCTAssertFalse(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first", "second"])
        await window.readMissionGrid(window.missionGridRead(on: scope(host: "b")), allowed: true) { _, _ in
            throw URLError(.timedOut)
        }
        XCTAssertTrue(grid.failed)
        XCTAssertTrue(grid.rows.isEmpty)
        XCTAssertTrue(grid.more.isEmpty)
    }

    // spec[verify mission.grid.section]
    func testDelayedMissionDropCannotClaimTheNextDrag() async throws {
        let grid = MissionGrid()
        let source = scope(host: "a")
        await grid.load(source) { _, _ in try missionPage("a", ids: ["grid-0", "grid-1", "grid-2", "grid-3"]) }
        let keys = grid.rows.map(\.gridKey)
        guard keys.map(\.id) == ["grid-0", "grid-1", "grid-2", "grid-3"] else {
            return XCTFail("Expected the four Missions in order.")
        }
        let session = MissionDropSession()
        let old = MissionGridDrag(window: grid.dragScope, subject: keys[3].subject)
        let fresh = MissionGridDrag(window: grid.dragScope, subject: keys[2].subject)
        session.enter()
        let delayed = try XCTUnwrap(session.release(on: keys[0], in: grid))
        await grid.load(source) { _, _ in try missionPage("a", ids: ["grid-1", "grid-2", "grid-3"]) }
        session.invalidate()
        session.enter()
        XCTAssertFalse(delayed(old))
        let deliver = try XCTUnwrap(session.release(on: keys[1], in: grid))
        XCTAssertNil(session.release(on: keys[1], in: grid))
        XCTAssertFalse(delayed(old))
        XCTAssertTrue(deliver(fresh))
        XCTAssertFalse(deliver(fresh))
        XCTAssertEqual(grid.rows.map(\.id), ["grid-2", "grid-1", "grid-3"])

        session.enter()
        session.exit()
        XCTAssertNil(session.release(on: keys[2], in: grid))
        session.enter()
        let hidden = try XCTUnwrap(session.release(on: keys[2], in: grid))
        session.invalidate()
        session.enter()
        XCTAssertFalse(hidden(old))
        XCTAssertEqual(grid.rows.map(\.id), ["grid-2", "grid-1", "grid-3"])
        let valid = try XCTUnwrap(session.release(on: keys[2], in: grid))
        session.enter()
        let foreign = try XCTUnwrap(session.release(on: keys[2], in: grid))
        XCTAssertFalse(foreign(MissionGridDrag(window: UUID(), subject: old.subject)))
        XCTAssertFalse(foreign(old))
        session.enter()
        let selfDrop = try XCTUnwrap(session.release(on: keys[2], in: grid))
        XCTAssertFalse(selfDrop(fresh))
        session.enter()
        // The last provider fails to decode and never delivers a payload.
        XCTAssertNotNil(session.release(on: keys[1], in: grid))
        XCTAssertTrue(valid(old))
        XCTAssertFalse(valid(old))
        XCTAssertEqual(grid.rows.map(\.id), ["grid-3", "grid-2", "grid-1"])
    }

    func testMissionPinsAndMovesSurviveRelaunchAndStayOnTheirAccountAndHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = scope()
        let read: MissionGrid.Read = { host, _ in try missionPage(XCTUnwrap(host), id: "shared") }
        let grid = MissionGrid(marksDirectory: root)
        await grid.load(source, read: read)
        let a = grid.rows[0].gridKey, b = grid.rows[1].gridKey
        XCTAssertEqual(a.subject, "mission/shared@a")
        XCTAssertEqual(b.subject, "mission/shared@b")
        grid.step(b, by: -1, scope: grid.dragScope)
        XCTAssertEqual(grid.rows.map(\.host), ["b", "a"])
        grid.togglePin(a, scope: grid.dragScope)
        XCTAssertTrue(grid.isPinned(a))
        XCTAssertFalse(grid.isPinned(b))
        XCTAssertEqual(grid.rows.map(\.host), ["a", "b"])
        let drag = MissionGridDrag(window: grid.dragScope, subject: a.subject)
        XCTAssertFalse(grid.drop(drag, on: b))
        grid.togglePin(b, scope: grid.dragScope)
        XCTAssertTrue(grid.drop(drag, on: b))
        XCTAssertEqual(grid.rows.map(\.host), ["b", "a"])
        let restarted = MissionGrid(marksDirectory: root)
        await restarted.load(source, read: read)
        XCTAssertTrue(restarted.isPinned(a) && restarted.isPinned(b))
        XCTAssertEqual(restarted.rows.map(\.host), ["b", "a"])
        XCTAssertFalse(restarted.drop(drag, on: b))
        // A peer window writes after this one's last read. The next edit merges the latest file.
        restarted.togglePin(a, scope: restarted.dragScope)
        grid.togglePin(b, scope: grid.dragScope)
        let after = MissionGrid(marksDirectory: root)
        await after.load(source, read: read)
        XCTAssertFalse(after.isPinned(a) || after.isPinned(b))
        await grid.load(scope(token: "another-fixture"), read: read)
        XCTAssertEqual(grid.rows.map(\.host), ["a", "b"])
        XCTAssertFalse(grid.drop(drag, on: b))
        grid.togglePin(b, scope: drag.window)
        grid.step(b, by: -1, scope: drag.window)
        XCTAssertFalse(grid.isPinned(b))
        XCTAssertEqual(grid.rows.map(\.host), ["a", "b"])
        let file = MissionGridMarks.file(in: root, mode: source.mode)
        let bytes = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture"))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testPlacementTiesFollowObservationOrderOnRefreshAndCurrentOrderOnMove() throws {
        let rows = try missionPage("café", id: "shared").missions
            + missionPage("cafe\u{301}", id: "shared").missions
            + missionPage("mac", ids: ["free-a", "free-b", "free-c", "placed-a", "placed-b"]).missions
        let keys = rows.map(\.gridKey)
        guard Set(keys).count == 7 else { return XCTFail("The two hosts must keep distinct placements") }
        let placements: [String: [String: Any]] = [
            keys[0].subject: ["pinned": true, "grid_key": "V"],
            keys[1].subject: ["pinned": true, "grid_key": "V"],
            keys[5].subject: ["pinned": false, "grid_key": "a"],
            keys[6].subject: ["pinned": false, "grid_key": "Z"]
        ]
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "marks": placements])
        let saved = try JSONDecoder().decode(MissionGridMarks.self, from: data)
        let observed = [keys[0]: 4, keys[1]: 3, keys[2]: 0, keys[4]: -1, keys[5]: -2, keys[6]: 5]
        XCTAssertEqual(saved.arrange(rows, observed: observed).map(\.gridKey), [1, 0, 4, 2, 3, 6, 5].map { keys[$0] })
        XCTAssertEqual(saved.arrange(rows).map(\.gridKey), [0, 1, 2, 3, 4, 6, 5].map { keys[$0] })
        XCTAssertEqual(MissionGridMarks().arrange(rows).map(\.gridKey), keys)
    }

    func testNewFirstPageRowsEnterBeforeUnpinnedWhileLaterPagesAndOtherAccountsKeepTheirPlace() async throws {
        let grid = MissionGrid()
        let source = scope(host: "a")
        await grid.load(source) { _, _ in try missionPage("a", id: "a") }
        await grid.load(source) { _, _ in try missionPage("a", ids: ["a", "z"], next: "z") }
        XCTAssertEqual(grid.rows.map(\.id), ["z", "a"])
        await grid.load(source, nextPage: true) { _, _ in try missionPage("a", id: "zz") }
        XCTAssertEqual(grid.rows.map(\.id), ["z", "a", "zz"])
        await grid.load(source) { _, _ in try missionPage("a", ids: ["a", "z", "zz"]) }
        XCTAssertEqual(grid.rows.map(\.id), ["z", "a", "zz"])
        let key = try XCTUnwrap(grid.rows.last).gridKey
        grid.togglePin(key, scope: grid.dragScope)
        await grid.load(source) { _, _ in try missionPage("a", ids: ["a", "new", "z", "zz"]) }
        XCTAssertEqual(grid.rows.map(\.id), ["zz", "new", "z", "a"])
        await grid.load(scope(token: "other", host: "a")) { _, _ in try missionPage("a", ids: ["a", "z", "zz"]) }
        XCTAssertEqual(grid.rows.map(\.id), ["a", "z", "zz"])
    }

    func testFutureMissionPlacementIsPreservedWhenThePersonTriesToPin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = scope(host: "a")
        let file = MissionGridMarks.file(in: root, mode: source.mode)
        let future = Data(#"{"version":2,"marks":{},"newer":"preserve"}"#.utf8)
        try SessionMarksFile.writePrivately(future, to: file)
        let grid = MissionGrid(marksDirectory: root)
        await grid.load(source) { _, _ in try missionPage("a", id: "first") }
        let key = try XCTUnwrap(grid.rows.first).gridKey
        grid.togglePin(key, scope: grid.dragScope)
        XCTAssertNotNil(grid.placementError)
        XCTAssertFalse(grid.isPinned(key))
        XCTAssertEqual(try Data(contentsOf: file), future)
    }

    func testPartialFailurePagingAndAccountChange() async throws {
        let grid = MissionGrid()
        let source = scope()
        await grid.load(source) { host, cursor in
            guard host == "a", cursor == nil else { throw URLError(.cannotConnectToHost) }
            return try missionPage("a", id: "first", next: "first")
        }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first"])
        XCTAssertEqual(grid.more, [Data("a".utf8): "first"])
        await grid.load(source, nextPage: true) { host, cursor in
            guard host == "a", cursor == "first" else { throw URLError(.badURL) }
            return try missionPage("a", id: "second")
        }
        XCTAssertEqual(grid.rows.map(\.id), ["first", "second"])
        XCTAssertTrue(grid.more.isEmpty)
        XCTAssertTrue(grid.failed)
        await grid.load(scope(token: "other", host: "offline")) { _, _ in XCTFail("unpaired host read"); throw URLError(.badURL) }
        XCTAssertTrue(grid.rows.isEmpty)
        XCTAssertEqual(scope(online: false).targets, [])
    }

    // spec[verify mission.grid.section]
    func testDeniedContinuationWithdrawsOnlyThatMacAndReleasesItsManager() async throws {
        let store = missionStore([session("run", host: "a")], hosts: ["a", "b"], relay: true)
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid, source = MissionGridScope(store)
        await grid.load(source) { host, _ in
            try missionPage(XCTUnwrap(host), ids: ["run"], next: "run", running: host == "a")
        }
        XCTAssertTrue(model.layout(store).sessions.isEmpty)
        await grid.load(source, nextPage: true) { host, after in
            XCTAssertEqual(after, "run")
            if host == "a" { throw VaporClientError.httpError(statusCode: 403, message: "Access ended") }
            return try missionPage(XCTUnwrap(host), id: "second", next: "second")
        }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.host), ["b", "b"])
        XCTAssertEqual(grid.more, [Data("b".utf8): "second"])
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["run"])
        await grid.load(source, nextPage: true) { host, after in
            XCTAssertEqual(host, "b")
            XCTAssertEqual(after, "second")
            return try missionPage("b", id: "third")
        }
        XCTAssertTrue(grid.failed, "Paging the other Mac cannot resolve the denial")
        XCTAssertTrue(grid.more.isEmpty)
    }

    // spec[verify mission.grid.section]
    func testDenialWithdrawsBeforeThePeerFinishesAndSurvivesCancellation() async throws {
        let store = missionStore([session("run", host: "a")], hosts: ["a", "b"], relay: true)
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid, source = MissionGridScope(store)
        await grid.load(source) { host, _ in
            try missionPage(XCTUnwrap(host), ids: ["run"], next: "run", running: host == "a")
        }
        let waiting = expectation(description: "Peer is reading")
        let withdrawn = expectation(description: "Access rejected")
        let peer = AsyncStream<Void>.makeStream()
        withObservationTracking { _ = grid.failed } onChange: { withdrawn.fulfill() }
        let loading = Task {
            await grid.load(source, nextPage: true) { host, _ in
                if host == "a" { throw VaporClientError.httpError(statusCode: 403, message: "Access ended") }
                waiting.fulfill()
                for await _ in peer.stream {}
                throw VaporClientError.unauthorized
            }
        }
        await fulfillment(of: [waiting, withdrawn], timeout: 2)
        XCTAssertTrue(grid.busy && grid.failed)
        XCTAssertEqual(grid.rows.map(\.host), ["b"])
        XCTAssertEqual(grid.more, [Data("b".utf8): "run"])
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["run"])
        loading.cancel()
        peer.continuation.finish()
        await loading.value
        XCTAssertFalse(grid.busy)
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.host), ["b"])
        XCTAssertEqual(grid.more, [Data("b".utf8): "run"])
    }

    // spec[verify mission.grid.section]
    func testLateDenialCannotWithdrawANewerReadOnTheSameMac() async throws {
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid, source = scope(host: "a")
        await grid.load(source) { _, _ in try missionPage("a", id: "old") }
        let reading = expectation(description: "Previous read began")
        let delayed = AsyncStream<Void>.makeStream()
        let obsolete = Task {
            await grid.refresh(source) { _, _ in
                reading.fulfill()
                for await _ in delayed.stream {}
                throw VaporClientError.unauthorized
            }
        }
        await fulfillment(of: [reading], timeout: 2)
        model.refreshMissions()
        await model.readMissionGrid(model.missionGridRead(on: source), allowed: true) { _, _ in
            try missionPage("a", id: "new", next: "new")
        }
        delayed.continuation.finish()
        await obsolete.value
        XCTAssertFalse(grid.busy || grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["new"])
        XCTAssertEqual(grid.more, [Data("a".utf8): "new"])
    }

    // spec[verify mission.grid.section]
    func testCancelledReadDoesNotWithdrawTheLastCompletePage() async throws {
        let grid = MissionGrid(), source = scope(host: "a")
        await grid.load(source) { _, _ in try missionPage("a", id: "first", next: "first") }
        await grid.load(source, nextPage: true) { _, _ in throw URLError(.cancelled) }
        await grid.refresh(source) { _, _ in throw CancellationError() }
        XCTAssertFalse(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first"])
        XCTAssertEqual(grid.more, [Data("a".utf8): "first"])
    }

    // spec[verify mission.grid.section]
    func testInterruptedRefreshKeepsTheCompleteHostSequenceAndRetriesTheSameCursor() async throws {
        let grid = MissionGrid(), source = scope()
        let read: MissionGrid.Read = { host, after in
            if host == "b" { return try missionPage("b", id: "peer") }
            let id = after == nil ? "first" : "second"
            return try missionPage("a", id: id, next: id)
        }
        await grid.load(source, read: read)
        await grid.load(source, nextPage: true, read: read)
        let prior = grid.rows.map(\.gridKey)
        await grid.refresh(source) { _, _ in throw URLError(.networkConnectionLost) }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.gridKey), prior)
        XCTAssertEqual(grid.more, [Data("a".utf8): "second"])
        await grid.refresh(source) { host, after in
            if host == "b" { return try missionPage("b", ids: ["peer"], result: "Updated") }
            if after == nil { return try missionPage("a", id: "added", next: "added") }
            XCTAssertEqual(after, "added")
            throw URLError(.timedOut)
        }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.gridKey), prior)
        XCTAssertEqual(grid.rows.first(where: { $0.host == "b" })?.lastResult, "Updated")
        XCTAssertEqual(grid.more, [Data("a".utf8): "second"])
        await grid.load(source, nextPage: true) { _, after in
            XCTAssertEqual(after, "second")
            throw VaporClientError.httpError(statusCode: 503, message: "Retry")
        }
        XCTAssertEqual(grid.rows.map(\.gridKey), prior)
        XCTAssertEqual(grid.more, [Data("a".utf8): "second"])
        await grid.load(source, nextPage: true) { host, after in
            XCTAssertEqual(host, "a")
            XCTAssertEqual(after, "second")
            return try missionPage("a", id: "third")
        }
        XCTAssertFalse(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first", "peer", "second", "third"])
        XCTAssertTrue(grid.more.isEmpty)
    }

    // spec[verify mission.grid.section]
    func testDirectRefreshTimeoutKeepsTheSoleMacUntilItsCursorSucceedsOrAccessEnds() async throws {
        let source = MissionGridScope(mode: .local(.defaultLocal), host: nil, hosts: [], online: true)
        let grid = MissionGrid()
        await grid.load(source) { _, _ in try missionPage("desk", id: "first", next: "first") }
        await grid.refresh(source) { host, _ in
            XCTAssertNil(host)
            throw URLError(.timedOut)
        }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first"])
        XCTAssertEqual(grid.more, [Data("desk".utf8): "first"])
        await grid.load(source, nextPage: true) { host, after in
            XCTAssertEqual(host, "desk")
            XCTAssertEqual(after, "first")
            return try missionPage("desk", id: "second", next: "second")
        }
        XCTAssertFalse(grid.failed)
        XCTAssertEqual(grid.rows.map(\.id), ["first", "second"])
        await grid.refresh(source) { _, _ in throw VaporClientError.unauthorized }
        XCTAssertTrue(grid.failed)
        XCTAssertTrue(grid.rows.isEmpty)
        XCTAssertTrue(grid.more.isEmpty)
    }

    // spec[verify mission.grid.section]
    func testLocalRefreshBindsItsFirstHostAndWithdrawsPartialPagesOnRejection() async throws {
        let source = MissionGridScope(mode: .local(.defaultLocal), host: nil, hosts: [], online: true)
        for mismatch in [true, false] {
            let grid = MissionGrid()
            await grid.load(source) { host, _ in
                XCTAssertNil(host)
                return try missionPage("desk", id: "first", next: "first")
            }
            await grid.load(source, nextPage: true) { _, _ in try missionPage("desk", id: "second") }
            await grid.refresh(source) { host, after in
                if after == nil { return try missionPage("desk", id: "added", next: "added") }
                XCTAssertEqual(host, "desk")
                if mismatch { return try missionPage("other", id: "second") }
                throw VaporClientError.httpError(statusCode: 404, message: "No list")
            }
            XCTAssertTrue(grid.failed)
            XCTAssertTrue(grid.rows.isEmpty)
            XCTAssertTrue(grid.more.isEmpty)
            await grid.refresh(source) { _, after in
                XCTAssertNil(after, "Do not replay a withdrawn page depth")
                return try missionPage("desk", id: "first", next: "first")
            }
            XCTAssertFalse(grid.failed)
            XCTAssertEqual(grid.rows.map(\.id), ["first"])
        }
    }

    // spec[verify mission.grid.section]
    func testExactMacScopesKeepBothCursorsAndRejectConflictingManagerRows() async throws {
        let a = "caf\u{e9}", b = "cafe\u{301}"
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture")
        let hosts = [a, b, "", "duplicate", "duplicate"].map {
            HostSummary(hostId: $0, name: $0, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        func source(_ host: String?) -> MissionGridScope {
            MissionGridScope(mode: mode, host: host, hosts: hosts, online: true)
        }
        XCTAssertNotEqual(source(a), source(b))
        XCTAssertTrue(source(a).includes(a))
        XCTAssertFalse(source(a).includes(b))
        XCTAssertTrue(source(b).includes(b))
        XCTAssertTrue(source("duplicate").targets.isEmpty)
        let both = source(nil)
        XCTAssertEqual(Set(both.targets.compactMap { $0.map { Data($0.utf8) } }), [Data(a.utf8), Data(b.utf8)])
        let grid = MissionGrid()
        await grid.load(both) { host, _ in try missionPage(XCTUnwrap(host), id: "first", next: "first") }
        let first = try XCTUnwrap(missionPage(a, id: "first").missions.first).gridKey
        let second = try XCTUnwrap(missionPage(b, id: "first").missions.first).gridKey
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(first.subject, second.subject)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let marks = ["mission/first@\(a)": ["pinned": true, "grid_key": "V"] as [String: Any]]
        try JSONSerialization.data(withJSONObject: ["version": 1, "marks": marks]).write(to: path)
        let saved = try MissionGridMarks.load(path)
        XCTAssertTrue(saved.pinned(first.subject))
        XCTAssertFalse(saved.pinned(second.subject))
        XCTAssertEqual(grid.more.count, 2)
        grid.togglePin(first, scope: grid.dragScope)
        XCTAssertTrue(grid.isPinned(first))
        XCTAssertFalse(grid.isPinned(second))
        await grid.load(both, nextPage: true) { host, cursor in
            guard cursor == "first" else { throw URLError(.badURL) }
            return try missionPage(XCTUnwrap(host), id: "second")
        }
        XCTAssertEqual(grid.rows.count, 4)
        XCTAssertEqual(Set(grid.rows.map(\.gridKey)).count, 4)
        XCTAssertTrue(grid.more.isEmpty)

        func task(_ host: String?, _ id: String) -> TaskRecord {
            TaskRecord(id: id, prompt: "Review", title: "Review", provider: .codex, cwd: "/fixture", project: "fixture",
                       rexSession: "fixture", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
        }
        let row = task(a, a)
        XCTAssertNil(MissionGrid.manager(a, on: a, in: [task(b, a), task(a, b), task(nil, a)], local: false))
        XCTAssertNil(MissionGrid.manager(a, on: a, in: [row, row], local: false))
        XCTAssertEqual(MissionGrid.manager(a, on: a, in: [task(b, a), row], local: false)?.hostIdentity, row.hostIdentity)
        XCTAssertNotNil(MissionGrid.manager(a, on: a, in: [task(nil, a)], local: true))
    }

    func testLateAliasReplyCannotReplaceTheCurrentMacAndReconnectKeepsTheDraft() async throws {
        let a = "caf\u{e9}", b = "cafe\u{301}"
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture")
        let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null", "VAPOR_MAC_STATE_PATH": "/dev/null"],
                              allowConnections: false, connectionModeOverride: mode)
        let hosts = [a, b].map { HostSummary(hostId: $0, name: $0, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0) }
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [hosts[0]], selectedHostId: a)
        let window = MainWindowModel(defaults: nil)
        let grid = window.missionGrid
        let old = MissionGridScope(store)
        let delayed = DeferredMissionPage()
        let waiting = Task { await grid.load(old) { _, _ in await delayed.read() } }
        await delayed.waitForRead()
        store.state.hosts = [hosts[1]]
        store.selectHost(b)
        let current = MissionGridScope(store)
        XCTAssertNotEqual(old, current)
        await grid.load(current) { host, _ in try missionPage(XCTUnwrap(host), id: "shared") }
        await delayed.deliver(try missionPage(a, id: "shared"))
        await waiting.value
        let key = try XCTUnwrap(grid.rows.first).gridKey
        XCTAssertTrue(SessionIdentity.same(key.host, b))
        window.selectMission(key)
        window.hasMissionInput = true
        store.state.awaitingHosts = true
        let paused = MissionGridScope(store)
        XCTAssertFalse(store.canReadMissions)
        XCTAssertTrue(SessionIdentity.same(store.missionHosts.first?.hostId, b))
        XCTAssertTrue(paused.targets.isEmpty)
        XCTAssertTrue(paused.keepsVisit(b))
        window.reconcileMission(on: paused)
        XCTAssertEqual(window.pane, .mission(key))
        XCTAssertTrue(window.hasMissionInput)
        store.state.awaitingHosts = false
        store.state.hosts = hosts
        window.request(.host(a), store: store)
        XCTAssertNotNil(window.pendingNavigation)
        XCTAssertTrue(SessionIdentity.same(store.state.selectedHostId, b))
        XCTAssertTrue(window.handleEscape(store: store))
        XCTAssertTrue(window.hasMissionInput)
        XCTAssertEqual(window.pane, .mission(key))
        store.connectionModeOverride = .local(.defaultLocal)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: false))
        XCTAssertFalse(store.canReadMissions)
        XCTAssertTrue(MissionGridScope(store).targets.isEmpty)
    }

    func testLatePageFromThePreviousAccountCannotReplaceTheCurrentGrid() async throws {
        let grid = MissionGrid()
        let delayed = DeferredMissionPage()
        let old = scope(host: "a")
        let oldRead = Task { await grid.load(old) { _, _ in await delayed.read() } }
        await delayed.waitForRead()
        let current = scope(token: "second-fixture", host: "a")
        await grid.load(current) { _, _ in try missionPage("a", id: "current") }
        await delayed.deliver(try missionPage("a", id: "old"))
        await oldRead.value
        XCTAssertEqual(grid.scope, current)
        XCTAssertEqual(grid.rows.map(\.id), ["current"])
    }
}
