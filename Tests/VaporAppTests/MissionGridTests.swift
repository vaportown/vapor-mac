// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

private func missionPage(_ host: String, id: String, next: String? = nil) throws -> MissionPage {
    let row: [String: Any] = [
        "id": id, "host": host, "revision": 1, "status": "active", "balance_microfuel": 12,
        "pending_wake": false, "goals": [], "brief": [
            "title": "Review " + id, "project": "fixture", "cwd": "/fixture", "instructions": "Review",
            "work_class": "routine", "daily_microfuel": 20, "capacity_microfuel": 30,
            "estimate_microfuel": 1, "wake": ["kind": "manual"]
        ]
    ]
    return try MissionWire.decode(MissionPage.self, from: JSONSerialization.data(withJSONObject: [
        "host": host, "missions": [row], "next_cursor": next as Any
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
        XCTAssertTrue(window.handleEscape())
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
