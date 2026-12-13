// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionSlotActionTests: XCTestCase {
    private func row(host: String? = "studio", id: String = "café", prompt: String = "café",
                     provider: ProviderKind = .codex, project: String = "app", account: String = "café",
                     session: String = "café", pid: UInt32 = 1, created: UInt64 = 1,
                     native: String? = "café", headline: String = "Reading files") -> TaskRecord {
        var task = TaskRecord(id: id, prompt: prompt, title: "Review", provider: provider, cwd: "/work",
                              project: project, rexSession: "app", accountId: account, sessionId: session, pid: pid,
                              state: .working, headline: headline, createdAtSecs: created, updatedAtSecs: 3, hostId: host)
        if let native {
            task.facets["vapor.native_session"] = .object(["provider": .string("codex"), "id": .string(native)])
        }
        return task
    }

    /// Exercise the same retained menu items for a click or Return, without opening a window or using the clipboard.
    private func activate(_ id: String, for task: TaskRecord, store: PoolStore,
                          after change: () -> Void) -> [String] {
        var effects: [String] = []
        store.onOpenMainWindow = { _, key in effects.append("open " + (key ?? "")) }
        defer { store.onOpenMainWindow = nil }
        let handler = SessionActions.slotHandler(for: task, store: store, copyPrompt: { effects.append("copy " + $0) })
        let menu = VaporOverlayCoordinator()
        let items = VaporSessionMenu.items(node: .actionButton(id: id, label: "Choose"), defaults: [],
                                           hasPrompt: !task.prompt.isEmpty, onAction: handler)
        menu.open(id: task.hostIdentity, anchorRect: .zero, items: items)
        XCTAssertTrue(menu.isMenuOpen)
        change()
        XCTAssertTrue(menu.commitHighlighted())
        XCTAssertFalse(menu.isMenuOpen)
        return effects
    }

    // spec[verify session.grid.context-menu+2] spec[verify sync.compat.released-apps+2]
    func testAnOpenMenuCannotFollowAReplacedSessionOrAnAmbiguousRow() {
        let task = row()
        let store = SnapshotRenderer.makeStore(nowSecs: 100, page: .pool, tasks: [task])
        let other = "cafe\u{301}"
        let replacements: [[TaskRecord]] = [
            [], [row(host: "another")], [row(id: other)], [task, task], [task, row(id: other)],
            [row(session: other)], [row(account: other)], [row(native: other)], [row(native: nil)],
            [row(provider: .claude)], [row(project: "tools")], [row(pid: 2)], [row(created: 2)]
        ]
        for id in ["session.open", "session.copy_prompt"] {
            for (index, rows) in replacements.enumerated() {
                store.state.tasks = [task]
                let effects = activate(id, for: task, store: store) { store.state.tasks = rows }
                XCTAssertTrue(effects.isEmpty, "Accepted \(id) after replacement \(index)")
            }
        }
    }

    func testTheSameTaskIDOnAnotherMacDoesNotRedirectTheMenu() {
        let task = row(host: "café")
        let second = row(host: "cafe\u{301}")
        let store = SnapshotRenderer.makeStore(nowSecs: 100, page: .pool, tasks: [task, second], mode: .local(.defaultLocal))
        XCTAssertEqual(activate("session.open", for: task, store: store) {
            store.state.tasks = [second, self.row(host: "café", headline: "Working")]
        }, ["open " + task.hostIdentity])
        for id in ["session.open", "session.copy_prompt"] {
            store.state.selectedHostId = nil
            XCTAssertTrue(activate(id, for: task, store: store) { store.state.selectedHostId = second.hostId }.isEmpty)
            store.state.selectedHostId = nil
            store.connectionModeOverride = .local(.defaultLocal)
            XCTAssertTrue(activate(id, for: task, store: store) {
                store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture")
            }.isEmpty)
        }
    }

    func testCopyRequiresTheBytesOriginallyOfferedByTheMenu() {
        let task = row()
        let store = SnapshotRenderer.makeStore(nowSecs: 100, page: .pool, tasks: [task])
        XCTAssertEqual(activate("session.copy_prompt", for: task, store: store) {
            store.state.tasks = [self.row(headline: "Working")]
        }, ["copy " + task.prompt])
        for replacement in ["cafe\u{301}", "", "A different request"] {
            store.state.tasks = [task]
            XCTAssertTrue(activate("session.copy_prompt", for: task, store: store) {
                store.state.tasks = [self.row(prompt: replacement)]
            }.isEmpty)
        }
    }

    func testAnUnrelatedHeadlineDoesNotInvalidateEveryLocalAction() {
        let task = row(host: nil)
        let store = SnapshotRenderer.makeStore(nowSecs: 100, page: .pool, tasks: [task], mode: .local(.defaultLocal))
        let handler = withObservationTracking {
            SessionActions.slotHandler(for: task, store: store, copyPrompt: { _ in })
        } onChange: {
            XCTFail("Building an accessibility action subscribed the cell to the entire pool")
        }
        store.state.tasks = [task, row(id: "another", headline: "Working")]
        withExtendedLifetime(handler) {}
    }

    func testAWithdrawnListCannotActOnItsCachedRows() {
        let task = row()
        let store = SnapshotRenderer.makeStore(nowSecs: 100, page: .pool, tasks: [task])
        XCTAssertTrue(activate("session.open", for: task, store: store) { store.sessionsLoaded = false }.isEmpty)
    }

    func testUnqualifiedLocalMenusRequireOneStableMac() {
        func host(_ id: String) -> HostSummary {
            .init(hostId: id, name: id, online: true, lastSeenSecs: 90, projectCount: 1, activeTasks: 1)
        }
        let task = row(host: nil)
        let store = SnapshotRenderer.makeStore(nowSecs: 100, page: .pool, tasks: [task], mode: .local(.defaultLocal))
        XCTAssertEqual(activate("session.open", for: task, store: store) {}, ["open " + task.hostIdentity])
        store.state.hosts = [host("café")]
        XCTAssertEqual(activate("session.copy_prompt", for: task, store: store) {}, ["copy " + task.prompt])
        XCTAssertTrue(activate("session.open", for: task, store: store) { store.state.hosts = [host("cafe\u{301}")] }.isEmpty)
        store.state.hosts = [host("one"), host("two")]
        XCTAssertTrue(activate("session.copy_prompt", for: task, store: store) {}.isEmpty)
    }
}
