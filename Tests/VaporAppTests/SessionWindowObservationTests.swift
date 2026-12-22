// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Observation
import SwiftUI
import XCTest
@testable import VaporApp
@testable import VaporMacCore
@testable import VaporUI

@MainActor
final class SessionWindowObservationTests: XCTestCase {
    private func task(_ id: String) -> TaskRecord {
        TaskRecord(id: id, prompt: "Read the proof", title: "Field guide", provider: .codex,
                   cwd: "/books", project: "books", rexSession: "", state: .working,
                   headline: "Reading", createdAtSecs: 1, updatedAtSecs: 2, hostId: "desk")
    }

    // spec[verify session.grid.scale] spec[verify session.panel.open]
    func testSelectingAnotherSessionKeepsWindowMembershipStable() {
        let rows = (0..<100).map { task("proof-\($0)") }
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: rows)
        let model = MainWindowModel(defaults: nil)
        let window = MainWindowView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator(),
                                    canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
        // Read only the outer body. The geometry closure owns the split,
        // the panel and its selection, and runs when SwiftUI lays them out.
        nonisolated(unsafe) var invalidated = false
        withObservationTracking { _ = window.body } onChange: { invalidated = true }
        for row in rows.prefix(2) {
            model.selection = row.hostIdentity
            model.openPanelNow()
            XCTAssertEqual(model.panelSelection, row.hostIdentity)
            XCTAssertFalse(invalidated)
        }
        model.filter = "other"
        XCTAssertTrue(invalidated)
    }

    // spec[verify session.panel.open] spec[verify field.forum.discussions]
    func testOpeningCardsLeavesTheExitPromptQuietUntilThereIsADraft() {
        let rows = [task("first"), task("second")]
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: rows)
        let model = MainWindowModel(defaults: nil)
        nonisolated(unsafe) var changed = false
        func watchPrompt() {
            changed = false
            withObservationTracking { _ = model.pendingNavigation } onChange: { changed = true }
        }
        for row in rows {
            watchPrompt()
            model.request(.row(.session(row), fromMenu: false, reveal: false), store: store)
            XCTAssertEqual(model.panelSelection, row.hostIdentity)
            XCTAssertFalse(changed)
        }

        model.fieldDrafts = [UUID()]
        watchPrompt()
        model.request(.row(.session(rows[0]), fromMenu: false, reveal: false), store: store)
        XCTAssertTrue(changed)
        XCTAssertNotNil(model.pendingNavigation)
        XCTAssertEqual(model.panelSelection, rows[1].hostIdentity)
        watchPrompt()
        XCTAssertTrue(model.handleEscape(store: store))
        XCTAssertTrue(changed)
        XCTAssertNil(model.pendingNavigation)
        XCTAssertEqual(model.panelSelection, rows[1].hostIdentity)
    }

    // spec[verify field.forum.discussions]
    func testEmptyDiscardStaysQuietButARealQuoteStillRetires() throws {
        let recovery = FieldQuoteRecovery()
        nonisolated(unsafe) var changes = 0
        func observe() {
            withObservationTracking { _ = recovery.markers } onChange: { changes += 1 }
        }
        observe()
        recovery.discard()
        XCTAssertEqual(changes, 0)

        let subject = FieldSubject(kind: .session, id: "proof", host: "desk", project: "books")
        let post = ForumPost(id: "p", threadId: "t", project: "books", authorLabel: "Reader",
                             bodyMd: "Cover proof", createdAt: 1)
        let source = try XCTUnwrap(FieldQuoteSource(post: post, subject: subject))
        let access = FieldQuoteAccess(host: "desk", interrupted: { true }) { _, _ in
            XCTFail("Discarding a quote must not contact the host")
            throw URLError(.notConnectedToInternet)
        }
        var draft = FieldQuoteDraft()
        draft.comment = "Check the cover"
        let record = FieldQuoteRecord.session(task("proof"))
        recovery.hold(draft, source: source, revision: String(repeating: "1", count: 32),
                      subject: subject, record: record, access: access)
        let visit = try XCTUnwrap(recovery.begin(subject, record: record, access: access))
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(recovery.has(visit, post: post))
        observe()
        recovery.discard()
        XCTAssertEqual(changes, 2)
        XCTAssertTrue(recovery.markers.isEmpty)
        XCTAssertFalse(recovery.has(visit, post: post))
    }
}
