// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporUI
@testable import VaporApp

@MainActor
final class FieldNavigationTests: XCTestCase {
    // spec[verify field.forum.discussions]
    func testOnlyActivePassageEditsContributeToTheExitChoice() throws {
        var first = FieldQuoteDraft()
        XCTAssertTrue(first.markers.isEmpty)
        first.comment = "caf\u{e9}"
        let previous = try XCTUnwrap(first.markers.first)
        first.comment = "cafe\u{301}"
        XCTAssertFalse(first.markers.contains(previous))
        let retry = first.markers
        first.comment = "cafe\u{301}"
        XCTAssertEqual(retry, first.markers)
        var second = FieldQuoteDraft()
        second.selected = NSRange(location: 12, length: 4)
        var visible = first.markers
        VaporFieldDrafts.reduce(value: &visible) { second.markers }
        XCTAssertEqual(visible.count, 2)
        second.selected = NSRange(location: 12, length: 0)
        XCTAssertTrue(second.markers.isEmpty)
        first.comment = ""
        XCTAssertTrue(first.markers.isEmpty)
    }

    func testSessionFieldExitCoversBackArrowsAndAChangedDraft() throws {
        let now: UInt64 = 1_765_000_000
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: SnapshotRenderer.gridTasks(count: 4, nowSecs: now))
        let window = MainWindowModel(defaults: nil)
        let first = try XCTUnwrap(window.drawn(store).first)
        let next = try XCTUnwrap(window.drawn(store).dropFirst().first)
        window.select(first.hostIdentity, store: store)
        window.fieldDrafts = [UUID()]
        XCTAssertTrue(window.keepsDetailAtCompactWidth)
        window.compactLayout = true
        XCTAssertTrue(window.keepsDetailAtCompactWidth)
        XCTAssertTrue(window.compactShowsDetail)
        window.request(.row(.session(first), fromMenu: false, reveal: false), store: store)
        XCTAssertNil(window.pendingNavigation)
        window.moveSelection(by: 1, store: store, across: true)
        let arrow = try XCTUnwrap(window.pendingNavigation)
        XCTAssertEqual(window.selection, first.hostIdentity)
        window.fieldDrafts = [UUID()]
        window.leaveMission(arrow, store: store)
        XCTAssertEqual(window.selection, first.hostIdentity)
        XCTAssertTrue(window.handleEscape(store: store))
        XCTAssertNotNil(window.pendingNavigation)
        XCTAssertTrue(window.handleEscape(store: store))
        XCTAssertNil(window.pendingNavigation)
        XCTAssertEqual(window.selection, first.hostIdentity)
        window.request(.row(.session(next), fromMenu: false, reveal: false), store: store)
        window.leaveMission(try XCTUnwrap(window.pendingNavigation), store: store)
        XCTAssertEqual(window.selection, next.hostIdentity)
    }

    func testFieldAlonePausesMissionRefreshAndExpiresAnEarlierChoice() throws {
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: URLSession.shared), host: "desk")
        model.edit(nil, seed: nil, project: nil)
        model.fieldDrafts = [UUID()]
        XCTAssertFalse(model.hasUnsentInput)
        XCTAssertFalse(model.canRefresh)
        let back = try XCTUnwrap(model.requestDeparture(.cancel))
        model.fieldDrafts = []
        model.discardAndLeave(back)
        XCTAssertEqual(model.screen, .editor)
        XCTAssertTrue(model.canRefresh)
    }

    func testMissionAndPassageShareOneExitChoice() throws {
        let now: UInt64 = 1_765_000_000
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [])
        let window = MainWindowModel(defaults: nil)
        window.showsMissions = true
        window.hasMissionInput = true
        window.fieldDrafts = [UUID()]
        window.request(.closeMissions, store: store)
        let close = try XCTUnwrap(window.pendingNavigation)
        window.request(.settings(.browser), store: store)
        XCTAssertEqual(window.pendingNavigation?.id, close.id)
        window.leaveMission(close, store: store)
        XCTAssertFalse(window.showsMissions)
        XCTAssertNil(window.pendingNavigation)
        XCTAssertEqual(window.pane, .sessions)
    }
}
