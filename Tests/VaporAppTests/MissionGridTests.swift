// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

private func missionPage(_ host: String, id: String, next: String? = nil) throws -> MissionPage {
    try missionPage(host, ids: [id], next: next)
}

private func missionPage(_ host: String, ids: [String], next: String? = nil) throws -> MissionPage {
    let rows: [[String: Any]] = ids.map { id in [
        "id": id, "host": host, "revision": 1, "status": "active", "balance_microfuel": 12,
        "pending_wake": false, "goals": [], "brief": [
            "title": "Review " + id, "project": "fixture", "cwd": "/fixture", "instructions": "Review",
            "work_class": "routine", "daily_microfuel": 20, "capacity_microfuel": 30,
            "estimate_microfuel": 1, "wake": ["kind": "manual"]
        ]
    ] }
    return try MissionWire.decode(MissionPage.self, from: JSONSerialization.data(withJSONObject: [
        "host": host, "missions": rows, "next_cursor": next as Any
    ]))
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

    func testGridMissionNavigationWaitsForConsentAcrossBothWidths() throws {
        let s = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, page: .pool, tasks: [])
        let start = try XCTUnwrap(missionPage("desk", id: "edit").missions.first).gridKey
        let other = try XCTUnwrap(missionPage("desk", id: "other").missions.first).gridKey
        let destinations: [MainWindowModel.Navigation.Destination] = [
            .list(clearSelection: false), .list(clearSelection: true), .archive, .table, .history, .missions,
            .pane(.pool), .pane(.forum), .pane(.settings), .pane(.newSession), .pane(.mission(other)),
            .filter, .settings(.extensions), .settings(.accounts), .closeMissions,
        ]
        for compact in [true, false] {
            let window = MainWindowModel(defaults: nil)
            window.compactLayout = compact
            window.selectMission(start)
            window.hasMissionInput = true
            window.request(.pane(.mission(start)), store: s)
            XCTAssertNil(window.pendingNavigation)
            for destination in destinations {
                window.request(destination, store: s)
                XCTAssertNotNil(window.pendingNavigation)
                XCTAssertFalse(window.showsSessionTable || window.showsSessionHistory || window.showsMissions || window.showsArchive)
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
        let s = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, page: .pool, tasks: [])
        let window = MainWindowModel(defaults: nil)
        window.showsSessionHistory = true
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
        XCTAssertTrue(window.handleEscape(store: SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, page: .pool, tasks: [])))
        XCTAssertEqual(window.pane, .sessions)
        XCTAssertFalse(window.compactShowsDetail)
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
        XCTAssertEqual(grid.more, ["a": "first"])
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
