// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionTableTests: XCTestCase {
    private let now: UInt64 = 1_765_000_000

    private func session(_ id: String, host: String? = nil, name: String = "", project: String = "",
                         state: TaskState = .working) -> TaskRecord {
        TaskRecord(id: id, prompt: "private prompt fixture", title: name, provider: .codex,
                   cwd: "/private/path-fixture", project: project, rexSession: "private terminal",
                   accountId: "private account", state: state, headline: "private summary",
                   createdAtSecs: now - 60, updatedAtSecs: now, hostId: host)
    }

    private func host(_ id: String, online: Bool = true) -> HostSummary {
        HostSummary(hostId: id, name: id, online: online, lastSeenSecs: now, projectCount: 1, activeTasks: 1)
    }

    func testLiveUpdatesAndRemovalUseOnlyTableFields() throws {
        let original = session("Agent:17/a")
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [original])
        let model = MainWindowModel(defaults: nil)
        let id = SessionTableRow.ID(host: nil, session: original.id)
        XCTAssertEqual(SessionTableRow.visible(in: store, model: model),
                       [.init(id: id, name: "Untitled session", status: "Working", project: "")])

        let update = session(original.id, name: " Review interface ", project: "Vapor", state: .idle)
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(update), nowSecs: now)
        XCTAssertEqual(SessionTableRow.visible(in: store, model: model),
                       [.init(id: id, name: "Review interface", status: "Ready", project: "Vapor")])
        _ = PoolReducer.reduce(state: &store.state, event: .taskRemoved(taskId: original.id), nowSecs: now)
        XCTAssertEqual(SessionTableRow.visible(in: store, model: model), [])
    }

    func testRelayRequiresCurrentListSignInSubscriptionAndOnlineNamedHost() throws {
        let hosts = ["north", "south"]
        var sessions = hosts.map { session("same:id", host: $0, name: $0) }
        sessions.append(contentsOf: [session("unscoped"), session("unknown", host: "unknown"), session("offline", host: "offline")])
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: sessions,
            mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"))
        let model = MainWindowModel(defaults: nil)
        func rows() -> [SessionTableRow]? { SessionTableRow.visible(in: store, model: model) }
        store.cloudToken = "fixture"
        store.state.hosts = hosts.map { host($0) } + [host("offline", online: false)]
        XCTAssertEqual(Set(try XCTUnwrap(rows()).map(\.id)), Set(hosts.map { SessionTableRow.ID(host: $0, session: "same:id") }))
        store.state.selectedHostId = "south"
        XCTAssertEqual(rows()?.map(\.name), ["south"])
        store.state.hosts = [host("north")]
        XCTAssertNil(rows())
        store.state.selectedHostId = "north"
        XCTAssertEqual(rows()?.map(\.name), ["north"])
        store.state.subscriptionRequired = true
        XCTAssertNil(rows())
        store.state.subscriptionRequired = false
        store.cloudToken = nil
        XCTAssertNil(rows())
        store.cloudToken = "fixture"
        store.sessionsLoaded = false
        XCTAssertNil(rows())
        store.sessionsLoaded = true
        store.state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
        XCTAssertNil(rows())
    }

    func testADeviceTitleFromADifferentHostCannotNameALocalSession() {
        let local = session("same:id", name: "Local title")
        let remote = session("same:id", host: "other")
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [local])
        let model = MainWindowModel(defaults: nil)
        store.marks.setTitle(remote, to: "Other host title")
        XCTAssertEqual(SessionTableRow.visible(in: store, model: model)?.map(\.name), ["Local title"])
        store.marks.localHostId = "other"
        XCTAssertEqual(SessionTableRow.visible(in: store, model: model)?.map(\.name), ["Other host title"])
    }

    // spec[verify session.archive.list]
    func testTableFollowsGridFilterArchiveAndPersonalNames() {
        let open = session("open", name: "Open issue")
        let archived = session("closed", name: "Closed issue")
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [open, archived])
        let model = MainWindowModel(defaults: nil)
        store.marks.archive(archived)
        store.marks.setTitle(open, to: "Release checklist")
        model.filter = "checklist"
        XCTAssertEqual(SessionTableRow.visible(in: store, model: model)?.map(\.name), ["Release checklist"])
        model.filter = ""
        model.toggleArchive()
        XCTAssertEqual(SessionTableRow.visible(in: store, model: model)?.map(\.id.session), [archived.id])
    }

    func testSidebarOpensAndClosesTableInOffscreenWindow() throws {
        VaporFonts.register()
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool,
            tasks: SnapshotRenderer.gridTasks(count: 8, nowSecs: now))
        var windowModel: MainWindowModel?
        let root = SnapshotRenderer.makeMainWindow(store: store) { model, _ in windowModel = model }
        let model = try XCTUnwrap(windowModel)
        let size = CGSize(width: 700, height: 540)
        let frame = NSRect(origin: .zero, size: size)
        let hosting = NSHostingView(rootView: root.environment(\.accessibilityEnabled, true))
        hosting.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()
        }
        func element(_ item: Any, _ id: String) -> AnyObject? {
            let node = item as AnyObject
            if node.accessibilityIdentifier?() == id { return node }
            for child in node.accessibilityChildrenInNavigationOrder?() ?? node.accessibilityChildren?() ?? [] {
                if let found = element(child, id) { return found }
            }
            return nil
        }
        func press(_ id: String) throws {
            let target = try XCTUnwrap(element(hosting, id), id)
            XCTAssertEqual(target.accessibilityPerformPress?(), true, id)
            settle()
        }
        func capture(_ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] else { return }
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        }

        settle()
        try capture("session-table-entry")
        try press("vapor.main.sessionTable")
        XCTAssertTrue(model.showsSessionTable)
        try capture("session-table")
        try press("vapor.sessionTable.columns")
        try capture("session-table-columns")
        try press("vapor.sessionTable.back")
        XCTAssertFalse(model.showsSessionTable)
    }

    func testRestartRestoresOnlyColumnEditsAndResetRemovesThem() throws {
        let suite = "vapor.session-table-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = MainWindowModel(defaults: defaults)
        var layout = model.sessionTableLayout
        layout.name = "  Conversation "
        layout.project = "Repository"
        layout.showsProject = false
        model.saveSessionTableLayout(layout)
        let restarted = MainWindowModel(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(restarted.sessionTableLayout, .init(name: "Conversation", project: "Repository", showsProject: false))
        let saved = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertEqual(saved.count, 1)
        let fields = try XCTUnwrap(saved.values.first as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["batch", "hiddenProjectHeading"])
        XCTAssertEqual(fields["hiddenProjectHeading"] as? String, "Repository")
        let batch = try XCTUnwrap(fields["batch"] as? [String: Any])
        XCTAssertEqual(batch["viewId"] as? String, "sessions")
        XCTAssertEqual(batch["baseRevision"] as? Int, 1)
        XCTAssertEqual(batch["edits"] as? [[String: String]], [
            ["op": "renameColumn", "id": "session-name", "label": "Conversation"],
            ["op": "hideColumn", "id": "session-project"]
        ])
        if let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("session-table-edits.json")
            try JSONSerialization.data(withJSONObject: batch, options: [.sortedKeys, .prettyPrinted]).write(to: url)
        }

        for invalid in [" ", "hide\nheading", "wrong\u{202E}order", String(repeating: "x", count: 97)] {
            layout.status = invalid
            restarted.saveSessionTableLayout(layout)
            XCTAssertEqual(restarted.sessionTableLayout, .init(name: "Conversation", project: "Repository", showsProject: false))
        }
        var shown = restarted.sessionTableLayout
        shown.showsProject = true
        restarted.saveSessionTableLayout(shown)
        let visible = MainWindowModel(defaults: defaults).sessionTableLayout
        XCTAssertEqual(visible, .init(name: "Conversation", project: "Repository"))
        let visibleBatch = try XCTUnwrap(visible.savedPreference?["batch"] as? [String: Any])
        XCTAssertEqual(visibleBatch["edits"] as? [[String: String]], [
            ["op": "renameColumn", "id": "session-name", "label": "Conversation"],
            ["op": "renameColumn", "id": "session-project", "label": "Repository"]
        ])
        restarted.saveSessionTableLayout(.init())
        XCTAssertEqual(MainWindowModel(defaults: defaults).sessionTableLayout, .init())
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
    }
    func testNewerRevisionSurvivesRestartAndAnOlderOpenEditor() throws {
        let suite = "vapor.session-table-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let openEditor = MainWindowModel(defaults: defaults)
        let key = "vapor.sessions.table.columns"
        let future = ["batch": ["viewId": "sessions", "baseRevision": 2, "edits": []] as [String: Any]]
        defaults.set(future, forKey: key)
        let reopened = MainWindowModel(defaults: defaults)
        XCTAssertFalse(reopened.canEditSessionTable)
        XCTAssertEqual(reopened.sessionTableLayout, .init())
        for model in [openEditor, reopened] {
            model.saveSessionTableLayout(.init(name: "Local edit"))
            XCTAssertFalse(model.canEditSessionTable)
            let saved = try XCTUnwrap(defaults.dictionary(forKey: key)?["batch"] as? [String: Any])
            XCTAssertEqual(saved["baseRevision"] as? Int, 2)
        }
    }

    func testDisplayLabelsUseThePortableUTF16Limit() {
        let full = String(repeating: "🍒", count: 48)
        XCTAssertEqual(SessionTableLayout(name: full).validated?.name, full)
        XCTAssertNil(SessionTableLayout(name: full + "x").validated)
        for invalid in ["", " \u{FEFF} ", "a\u{061C}b", "a\u{2066}b", "a\u{007F}b"] {
            XCTAssertNil(SessionTableLayout(name: invalid).validated)
        }
    }

}
