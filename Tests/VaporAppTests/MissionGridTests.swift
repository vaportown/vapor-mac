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
    private func scope(token: String = "fixture", host: String? = nil, online: Bool = true) -> MissionGridScope {
        let hosts = ["a", "b", "offline"].map {
            HostSummary(hostId: $0, name: $0, online: $0 != "offline", lastSeenSecs: 0, projectCount: 0, activeTasks: 0)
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
        XCTAssertEqual(window.selectedMissionScope, scope())
        XCTAssertNil(window.selection)
        XCTAssertTrue(window.compactShowsDetail)
        let renderer = ImageRenderer(content: VaporMissionCell(mission, host: "Host B", density: .standard,
                                                               selected: true, needsYou: true, open: {}).frame(width: 220))
        XCTAssertNotNil(renderer.cgImage)
        XCTAssertTrue(window.handleEscape())
        XCTAssertEqual(window.pane, .sessions)
        XCTAssertFalse(window.compactShowsDetail)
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
