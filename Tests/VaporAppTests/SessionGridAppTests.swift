// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import Foundation
import Observation
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

// Synthetic host replies. Any request outside the fixture fails locally.
private final class ArchiveFixture: URLProtocol, @unchecked Sendable {
    // Mutate the view after the request is sent and before the fixture
    // responds. A missing request must fail an assertion instead of waiting
    // indefinitely for a stream element.
    @MainActor static var beforeArchiveReply: (() -> Void)?
    @MainActor static var beforeStopReply: (() -> Void)?

    static func session(_ wrapper: String = "first", stopped: Bool = false) -> TaskRecord {
        TaskRecord(id: "control", prompt: "Test", title: "", provider: .codex, cwd: "/fixture", project: "demo",
                   rexSession: "one", sessionId: wrapper, state: stopped ? .idle : .working, headline: "",
                   createdAtSecs: 1, updatedAtSecs: stopped ? 3 : 2)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private func body() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 256)
        while data.count < 4096 {
            let count = stream.read(&bytes, maxLength: bytes.count)
            if count < 0 { return nil }
            if count == 0 { return data }
            data.append(contentsOf: bytes.prefix(count))
        }
        return nil
    }

    override func startLoading() {
        let url = request.url!
        if request.httpMethod == "GET", url.path == "/v2/meta" {
            let requested = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? "fixture"
            let host = requested == "caf\u{e9}" ? "cafe\u{301}" : requested
            let features = host == "older" ? [] : [["name": "confirmed-session-archive"]]
            let data = try! JSONSerialization.data(withJSONObject: ["host": host, "features": features])
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if request.httpMethod == "POST", url.path == "/v1/tasks/control/stop" {
            let respond: @Sendable () -> Void = {
                self.client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
                    httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: try! JSONEncoder().encode(Self.session(stopped: true)))
                self.client?.urlProtocolDidFinishLoading(self)
            }
            Task { @MainActor in
                if let advance = Self.beforeStopReply { advance() }
                else { XCTFail("Unexpected Stop request") }
                respond()
            }
            return
        }
        var result = (400, "invalid")
        if request.httpMethod == "POST", let data = body(),
           let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           body["action"] as? String == "archive", body["prompt"] == nil, body["title"] == nil,
           body["created_at_secs"] != nil, body["updated_at_secs"] != nil,
           body["host_id"] as? String == "fixture" {
            switch (url.path, body["rex_block"] as? String) {
            case ("/v1/tasks/grid-2/archive", "blk-2"), ("/v1/tasks/grid-11/archive", "blk-11"):
                result = (200, "closed")
            case ("/v1/tasks/grid-5/archive", "blk-5"): result = (200, "working")
            default: result = (404, "missing")
            }
        }
        if result.0 == 400 { XCTFail("Unexpected synthetic archive request: \(url.path)") }
        if url.path == "/v1/tasks/grid-11/archive" {
            let reply = result
            let respond: @Sendable () -> Void = { self.respond(url, reply) }
            Task { @MainActor in
                if let advance = Self.beforeArchiveReply { advance() }
                else { XCTFail("Unexpected Archive request") }
                respond()
            }
            return
        }
        respond(url, result)
    }

    private func respond(_ url: URL, _ result: (Int, String)) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: result.0,
            httpVersion: nil, headerFields: ["Content-Type":"application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"outcome\":\"\(result.1)\"}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class SessionGridAppTests: XCTestCase {
    // spec[verify ui.chip.project-label]
    func testProjectLabelsKeepTheGridAndDetailInTheSameArchiveAndHostScope() {
        func task(_ side: String, _ host: String = "studio") -> TaskRecord {
            TaskRecord(id: side, prompt: "Build", title: "", provider: .codex, cwd: "/fixture",
                       project: "Client-\(side)-Workspace", rexSession: side, state: .working, headline: "Reading",
                       createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
        }
        let north = task("North"), south = task("South")
        let state = PoolState(tasks: [north, south, task("West", "other")], selectedHostId: "studio")
        var marks = SessionMarks()
        marks.update(south, nowMs: 3) { $0.archivedAtMs = 3 }
        let bridge = VaporAppCoreBridge.shared
        XCTAssertNotEqual(bridge.labels(for: [north], width: 480), bridge.labels(for: [north], width: 720))
        // The grid has 12 points of padding on each side. The divider occupies half a point.
        let layouts: [(window: CGFloat, grid: CGFloat, expected: Float)] = [
            (1_224.5, 504, 480), (1_224.5, 744, 480), (1_264, 644, 619.5), (1_264.5, 644, 620),
            (620, 620, 596), (644, 644, 620), (364, 364, 340), (364, 0, 364),
        ]
        for layout in layouts {
            for (row, archived) in [(north, false), (south, true)] {
                let labels = SessionGridView.projectLabels(state, marks: .init(marks), archived: archived,
                                                           window: layout.window, grid: layout.grid)
                XCTAssertEqual(Set(labels.keys), [row.project])
                XCTAssertEqual(labels, bridge.labels(for: [row], width: layout.expected), "\(layout)")
            }
        }
    }

    // spec[verify ui.chip.project-label]
    func testProjectLabelsFollowChangesAcrossResizesWithTheSameMarks() throws {
        func task(_ name: String, host: String) -> TaskRecord {
            TaskRecord(id: name, prompt: "Build", title: "", provider: .codex, cwd: "/fixture",
                       project: "Studio-\(name)-Workspace", rexSession: name, state: .working, headline: "Reading",
                       createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
        }
        let north = task("North", host: "\u{e9}")
        let south = task("South", host: "e\u{301}")
        let east = task("East", host: "\u{e9}")
        let west = task("West", host: String(repeating: "host", count: 80))
        var state = PoolState(tasks: [north, south, east, west], selectedHostId: north.hostId)
        var marks = SessionMarks()
        marks.update(north, nowMs: 3) { $0.archivedAtMs = 3 }
        let original = SessionMarks.Lookup(marks)
        var lookup = original
        func labels(_ archived: Bool = false, _ width: CGFloat = 500) -> [String: String] {
            SessionGridView.projectLabels(state, marks: lookup, archived: archived, window: width, grid: 0)
        }
        let bridge = VaporAppCoreBridge.shared
        let compact = bridge.labels(for: [east], width: 500)
        let regular = bridge.labels(for: [east], width: 700)
        XCTAssertEqual(Set(compact.keys), [east.project])
        for width in [500, 620, 650, 619, 501] {
            XCTAssertEqual(labels(false, CGFloat(width)), width < 620 ? compact : regular)
        }
        XCTAssertEqual(Set(labels(true).keys), [north.project])
        state.selectedHostId = south.hostId
        XCTAssertTrue(labels(true).isEmpty)
        XCTAssertEqual(Set(labels().keys), [south.project])
        state.selectedHostId = west.hostId
        XCTAssertEqual(Set(labels().keys), [west.project])
        state.selectedHostId = north.hostId
        XCTAssertEqual(labels(), compact)
        marks.update(east, nowMs: 4) { $0.archivedAtMs = 4 }
        lookup = SessionMarks.Lookup(marks)
        XCTAssertTrue(labels().isEmpty)
        XCTAssertEqual(Set(labels(true).keys), [north.project, east.project])
        lookup = original
        XCTAssertEqual(labels(), compact)

        let saved = state
        let index = try XCTUnwrap(state.tasks.firstIndex { $0.id == east.id })
        state.tasks[index].hostId = south.hostId
        XCTAssertTrue(labels().isEmpty)
        state = saved
        XCTAssertEqual(labels(), compact)
        state.tasks[index] = task("Lake", host: "\u{e9}")
        XCTAssertEqual(Set(labels().keys), ["Studio-Lake-Workspace"])
    }

    func testProjectedCopyActionRequiresPromptText() {
        let node = VaporViewNode.actionButton(id: "session.copy_prompt", label: "Copy")
        let empty = VaporSessionMenu.items(node: node, defaults: [], hasPrompt: false) { _ in }
        XCTAssertTrue(empty.isEmpty)
        var chosen: String?
        let available = VaporSessionMenu.items(node: node, defaults: [], hasPrompt: true) { chosen = $0 }
        XCTAssertEqual(available.map(\.title), ["Copy"])
        available.first?.action()
        XCTAssertEqual(chosen, "session.copy_prompt")
    }

    private func store(_ count: Int = 6) -> PoolStore {
        let now: UInt64 = 1_765_000_000
        return SnapshotRenderer.makeStore(nowSecs: now, tasks: SnapshotRenderer.gridTasks(count: count, nowSecs: now))
    }
    // spec[verify ui.button.effect]
    func testSessionMenuFitsTheNarrowSidebar() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let s = store(), model = MainWindowModel(defaults: nil)
        let coordinator = VaporOverlayCoordinator()
        let task = try XCTUnwrap(s.state.tasks.first)
        let items = GridMenu.items(task: task, store: s, model: model, section: .sessions)
        let name = "session"
        XCTAssertTrue(items.allSatisfy { $0.glyph != nil }, name)
        let size = CGSize(width: 256, height: 300)
        coordinator.open(id: name, anchorRect: CGRect(x: 6, y: 6, width: 28, height: 20),
                         minWidth: 180, items: items)
        let overlay = VaporMenuOverlayHost(coordinator: coordinator)
            .frame(width: size.width, height: size.height)
            .background(VaporTheme.panelBg)
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: overlay)
        let frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible)
        let ids = items.compactMap(\.accessibilityId)
        XCTAssertFalse(ids.isEmpty)
        for id in ids {
            let item = try SnapshotRenderer.element(in: host, id: id)
            let rect = try XCTUnwrap(item.accessibilityFrame?(), id)
            XCTAssertTrue(window.frame.contains(rect), id)
            XCTAssertGreaterThanOrEqual(rect.height, 24, id)
        }
        if let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name + "-menu.png")
            try SnapshotRenderer.writePNG(host, to: url, size: size)
        }
    }

    // spec[verify ui.button.effect]
    func testWorkspaceFooterSelectsTheRequestedCollectionFromEveryPane() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        for width: CGFloat in [296, 360, 815] {
            let s = store(), model = MainWindowModel(defaults: nil)
            let footer = WorkspaceFooter(store: s, model: model, status: nil)
                .environment(\.accessibilityEnabled, true)
            let rect = CGRect(x: 0, y: 0, width: width, height: 42)
            let host = NSHostingView(rootView: footer)
            host.sizingOptions = []
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.frame = rect
            func press(_ id: String) throws {
                host.layoutSubtreeIfNeeded()
                let button = try SnapshotRenderer.element(in: host, id: id)
                XCTAssertTrue(window.frame.contains(try XCTUnwrap(button.accessibilityFrame?())), id)
                XCTAssertTrue(button.accessibilityPerformPress?() == true, id)
            }
            model.filter = "Before"
            try press("vapor.grid.archive")
            XCTAssertEqual(model.workspaceTab, .archived)
            XCTAssertTrue(model.filter.isEmpty)
            try press("vapor.main.forum")
            XCTAssertEqual(model.workspaceTab, .forum)
            try press("vapor.main.sessions")
            XCTAssertEqual(model.workspaceTab, .sessions)
            XCTAssertFalse(model.showsArchive)
            try press("vapor.grid.archive")
            try press("vapor.main.settings")
            XCTAssertEqual(model.pane, .settings)
            try press("vapor.grid.archive")
            XCTAssertEqual(model.pane, .sessions)
            XCTAssertEqual(model.workspaceTab, .archived)
            try press("vapor.grid.archive")
            XCTAssertTrue(model.showsArchive)
            XCTAssertFalse(window.isVisible)
        }
    }

    func testCustomSessionActionsKeepRexAndStopWithoutDuplicates() throws {
        let s = store(), model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-0" })
        let menu = GridMenu.items(task: task, store: s, model: model, section: .sessions)
        XCTAssertEqual(GridMenu.withTerminalActions(menu, defaults: menu).map(\.id), menu.map(\.id))
        let custom = VaporMenuItem(id: "session.open", title: "View session") {}
        let actions = GridMenu.withTerminalActions([custom], defaults: menu)
        XCTAssertEqual(actions.map(\.title), ["View session", "Open in Rex", "Stop"])
    }


    // spec[verify session.grid.context-menu+2] spec[verify writing.send.draft-only]
    func testOpenDetailMenuKeepsItsOriginalSessionAndPrompt() throws {
        enum Change: CaseIterable {
            case activity, prompt, account, provider, native, folder, ambiguous, left, switchedBack, accessLost
        }
        func row(_ change: Change? = nil) -> TaskRecord {
            let original = "caf\u{e9}", equivalent = "cafe\u{301}"
            return TaskRecord(id: "one", prompt: change == .prompt ? equivalent : original, title: "",
                provider: change == .provider ? .claude : .codex,
                cwd: "/" + (change == .folder ? equivalent : original), project: "fixture", rexSession: "one",
                accountId: change == .account ? equivalent : original, sessionId: "wrapper", state: .working,
                headline: change == .activity ? "Editing files" : "Reading files", createdAtSecs: 1,
                updatedAtSecs: change == .activity ? 3 : 2, hostId: "desk",
                facets: ["vapor.native_session": .object(["id": .string(change == .native ? equivalent : original)])])
        }
        for change in Change.allCases {
            let s = store(0), model = MainWindowModel(defaults: nil), original = row()
            s.state.tasks = [original]
            s.dispatchPrompt = "Keep writing"
            model.select(original.hostIdentity, store: s)
            let menu = SessionActions.menuItems(task: original, store: s, model: model)
            switch change {
            case .ambiguous: s.state.tasks.append(row(.account))
            case .left: model.request(.list(clearSelection: true), store: s)
            case .switchedBack: s.selectHost("desk"); s.selectHost(nil)
            case .accessLost: s.state.subscriptionRequired = true
            default: s.state.tasks = [row(change)]
            }
            try XCTUnwrap(menu.first { $0.id == "pin.one" }).action()
            try XCTUnwrap(menu.first { $0.id == "again.one" }).action()
            let valid = change == .activity
            XCTAssertEqual(s.marks.isPinned(original), valid, "\(change)")
            XCTAssertEqual(s.dispatchPrompt, valid ? original.prompt : "Keep writing", "\(change)")
            XCTAssertEqual(model.pane, .sessions, "\(change)")
            if valid { XCTAssertEqual(model.panelSelection, original.hostIdentity) }
        }
    }

    // spec[verify session.grid.context-menu+2] spec[verify session.archive.list]
    func testTheCellMenuAndTheArchiveMenu() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-0" })
        let titles = GridMenu.items(task: task, store: s, model: model, section: .sessions).map(\.title)
        for wanted in ["Open in Rex", "Pin", "Archive"] { XCTAssertTrue(titles.contains(wanted), wanted) }
        XCTAssertFalse(titles.contains { $0.contains("Rename") })
        XCTAssertFalse(titles.contains { $0.localizedCaseInsensitiveContains("dismiss") })

        // The store models the confirmed host reply used by the menu's archive view.
        s.marks.archive(task)
        XCTAssertTrue(s.state.tasks.contains { $0.id == "grid-0" }, "archive keeps the session")
        model.request(.archive, store: s)
        XCTAssertEqual(model.layout(s).archived.map(\.id), ["grid-0"])
        XCTAssertEqual(GridMenu.items(task: task, store: s, model: model, section: .archived).map(\.title), ["Unarchive"])
    }

    // spec[verify ui.grid.assistive]
    func testVoiceOverOpensCompactDetailAndOffersOnlyAvailableActions() throws {
        let now: UInt64 = 1_765_000_000
        let task = TaskRecord(id: "solo", prompt: "", title: "", provider: .codex, cwd: "/example",
                              project: "demo", rexSession: "", state: .working, headline: "Reading files",
                              createdAtSecs: now - 1, updatedAtSecs: now)
        let s = SnapshotRenderer.makeStore(nowSecs: now, tasks: [task])
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        let active = GridMenu.assistiveItems(task: task, store: s, model: model, section: .sessions, edges: .init([task]))
        XCTAssertEqual(active.map(\.title), ["Open", "Pin", "Archive"])
        try XCTUnwrap(active.first).action()
        XCTAssertEqual(model.selection, task.hostIdentity)
        XCTAssertTrue(model.compactShowsDetail)
        s.marks.archive(task)
        model.request(.archive, store: s)
        XCTAssertFalse(model.compactShowsDetail)
        let archive = GridMenu.assistiveItems(task: task, store: s, model: model, section: .archived, edges: nil)
        XCTAssertEqual(archive.map(\.title), ["Open", "Unarchive"])
        try XCTUnwrap(archive.first).action()
        XCTAssertTrue(model.compactShowsDetail)
        model.compactLayout = false
        model.compactShowsDetail = false
        try XCTUnwrap(archive.first).action()
        XCTAssertFalse(model.compactShowsDetail)
    }

    func testAssistiveAndPointerMenusAgreeAtReorderBoundaries() {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let tasks = model.layout(s).sessions
        XCTAssertGreaterThan(tasks.count, 1)
        let bounds = GridMenu.Edges(tasks)
        let reversed = GridMenu.Edges(Array(tasks.reversed()))
        for task in tasks {
            let menu = GridMenu.items(task: task, store: s, model: model, section: .sessions)
            let edges = bounds.forSession(task.hostIdentity)
            let actions = GridMenu.assistiveItems(task: task, store: s, model: model, section: .sessions, edges: edges)
            XCTAssertEqual(actions.dropFirst().map(\.id), menu.map(\.id))
            let endpoint = task.hostIdentity == bounds.first || task.hostIdentity == bounds.last
            XCTAssertEqual(edges != reversed.forSession(task.hostIdentity), endpoint)
        }
    }

    // spec[verify ui.grid.assistive] spec[verify session.grid.context-menu+2]
    func testGridMenuNamesTheCurrentControlOnceAndKeepsItsShortcut() throws {
        let s = store(), model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-0" })
        XCTAssertEqual(TaskRowControl.control(for: task), .stop)
        let menu = GridMenu.items(task: task, store: s, model: model, section: .sessions)
        XCTAssertEqual(menu.filter(\.isDestructive).map(\.title), ["Stop"])
        XCTAssertEqual(menu.last?.title, "Stop")
        XCTAssertEqual(menu.first { $0.title == "Open in Rex" }?.shortcut, VaporShortcut.openInRex)
        XCTAssertEqual(menu.first { $0.title == "Archive" }?.shortcut, VaporShortcut.archive)
        let assisted = GridMenu.assistiveItems(task: task, store: s, model: model, section: .sessions, edges: nil)
        XCTAssertEqual(assisted.filter { $0.title == "Stop" }.count, 1)
    }

    func testArchiveLeavesAWorkingSessionVisibleAndOffersStop() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-0" })
        XCTAssertEqual(task.state, .working)
        model.archive(task, store: s)
        XCTAssertFalse(s.marks.isArchived(task))
        XCTAssertEqual(s.notice?.primaryAction?.label, "Stop")
    }

    private func controlStore() -> PoolStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArchiveFixture.self]
        let session = URLSession(configuration: config)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: root)
        }
        return PoolStore(session: session,
            environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:9", "VAPOR_MAC_LOG_PATH": "/dev/null"],
            allowConnections: true, marksURL: root.appendingPathComponent("marks.json"))
    }

    // spec[verify field.forum.discussions] spec[verify session.archive.reversible+2]
    func testArchiveAndUnarchiveKeepThePanelThatOwnsAnUnsentPassage() async throws {
        let s = controlStore()
        s.state.tasks = SnapshotRenderer.gridTasks(count: 12, nowSecs: 1_765_000_000)
        let task = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-11" })
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        model.select(task.hostIdentity, store: s, pushCompactDetail: true)
        let passage = UUID()
        // An edit can begin after the host receives the archive request.
        ArchiveFixture.beforeArchiveReply = { model.fieldDrafts = [passage] }
        defer { ArchiveFixture.beforeArchiveReply = nil }
        let archived = expectation(description: "Archive confirmed")
        withObservationTracking { _ = s.marks.isArchived(task) } onChange: { archived.fulfill() }
        model.archive(task, store: s)
        await fulfillment(of: [archived], timeout: 2)
        model.syncSelection(s)
        XCTAssertTrue(s.marks.isArchived(task))
        XCTAssertTrue(model.showsArchive)
        XCTAssertEqual(model.fieldDrafts, [passage])
        XCTAssertEqual(model.panelSelection, task.hostIdentity)
        XCTAssertTrue(model.compactShowsDetail)

        model.unarchive(task, store: s)
        model.syncSelection(s)
        XCTAssertFalse(s.marks.isArchived(task))
        XCTAssertFalse(model.showsArchive)
        XCTAssertEqual(model.panelSelection, task.hostIdentity)
        XCTAssertTrue(model.compactShowsDetail)
        XCTAssertTrue(model.handleEscape(store: s))
        XCTAssertNotNil(model.pendingNavigation)
    }

    func testUnarchiveWithoutADraftReturnsToTheCompactList() throws {
        let s = store()
        let task = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-2" })
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        s.marks.archive(task)
        model.select(task.hostIdentity, store: s, pushCompactDetail: true)
        XCTAssertTrue(model.showsArchive && model.compactShowsDetail)
        model.unarchive(task, store: s)
        XCTAssertFalse(s.marks.isArchived(task))
        XCTAssertNil(model.panelSelection)
        XCTAssertFalse(model.compactShowsDetail)
    }

    func testStopReplyMustDescribeTheRequestedWrapper() async {
        let store = controlStore()
        let selected = ArchiveFixture.session("replacement")
        store.state.tasks = [selected]
        var requests = 0
        ArchiveFixture.beforeStopReply = { requests += 1 }
        defer { ArchiveFixture.beforeStopReply = nil }
        await store.stopTask(selected)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(store.state.tasks, [selected])
    }

    func testAStopReplyCannotReplaceANewerSessionWithTheSameID() async {
        let store = controlStore()
        defer { ArchiveFixture.beforeStopReply = nil }
        for wrapper in ["first", "replacement"] {
            let selected = ArchiveFixture.session()
            store.state.tasks = [selected]
            var requests = 0
            ArchiveFixture.beforeStopReply = {
                requests += 1
                store.state.tasks = [ArchiveFixture.session(wrapper)]
            }
            await store.stopTask(selected)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(store.state.tasks, [ArchiveFixture.session(wrapper, stopped: wrapper == "first")])
        }
    }

    // spec[verify session.archive.close-owned-pane] spec[verify naming.compat.features]
    func testAnotherHostsFeatureReplyCannotAuthorizeACommand() async {
        let store = controlStore()
        let selected = "caf\u{e9}", peer = "cafe\u{301}"
        func row(_ host: String, _ wrapper: String) -> TaskRecord {
            TaskRecord(id: "protected", prompt: "Test", title: "", provider: .codex, cwd: "/fixture", project: "demo",
                       rexSession: "one", sessionId: wrapper, state: .idle, headline: "", createdAtSecs: 1,
                       updatedAtSecs: 2, hostId: host)
        }
        let chosen = row(selected, "first")
        store.state.tasks = [chosen]
        let result = await store.archiveSession(chosen, action: .archive)
        XCTAssertNil(result)
        XCTAssertTrue(store.notice?.message.contains("cannot confirm") == true)
        do {
            _ = try await store.client.archiveSession(chosen, action: .stop, confirmedHost: peer)
            XCTFail("The host must match before a stop request is built.")
        } catch { XCTAssertEqual(error as? VaporClientError, .invalidURL) }
        do {
            _ = try await store.client.prepareDispatch(.init(), hostId: selected)
            XCTFail("Another Mac cannot negotiate this launch.")
        } catch { XCTAssertEqual(error as? VaporClientError, .invalidResponse) }

        store.state.tasks = [row(peer, "first")]
        await store.stopTask(chosen)
        store.state.tasks = [row(selected, "replacement")]
        await store.closeTask(chosen)
    }

    // spec[verify session.archive.stop-before-close] spec[verify session.archive.close-owned-pane]
    func testOnlyTheOwningHostsConfirmedCloseRecordsTheArchive() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArchiveFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = PoolStore(session: session,
            environment: ["VAPOR_DAEMON_URL":"http://127.0.0.1:9","VAPOR_MAC_LOG_PATH":"/dev/null"],
            allowConnections: true, marksURL: root.appendingPathComponent("marks.json"))
        s.state.tasks = SnapshotRenderer.gridTasks(count: 12, nowSecs: 1_765_000_000)
        let closed = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-2" })
        await s.archiveAfterConfirmation(closed, origin: s.connectionMode)
        XCTAssertTrue(s.marks.isArchived(closed), s.notice?.message ?? "No host response")
        XCTAssertTrue(s.state.tasks.contains { $0.id == closed.id })
        s.marks.unarchive(closed)
        XCTAssertFalse(s.marks.isArchived(closed))
        let resumed = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-5" })
        await s.archiveAfterConfirmation(resumed, origin: s.connectionMode)
        XCTAssertFalse(s.marks.isArchived(resumed))
        XCTAssertEqual(s.notice?.primaryAction?.label, "Stop", s.notice?.message ?? "No host response")
        let stop = try XCTUnwrap(s.notice?.primaryAction)
        s.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture")
        stop.perform()
        XCTAssertEqual(s.notice?.message, "The selected session or connection changed. Select it again.")
        let unboundClient = VaporClient(mode: s.connectionMode, session: session)
        do {
            _ = try await unboundClient.archiveSession(resumed, action: .stop, confirmedHost: "fixture")
            XCTFail("The relay needs an identified owning host")
        } catch {
            XCTAssertEqual(error as? VaporClientError, .invalidURL)
        }
        s.connectionModeOverride = nil
        let working = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-0" })
        s.archive(working)
        let queuedStop = try XCTUnwrap(s.notice?.primaryAction)
        queuedStop.perform()
        s.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://other.invalid")!, token: "test")
        let declined = expectation(description: "Queued Stop rechecks its original connection")
        withObservationTracking { _ = s.notice?.message } onChange: { declined.fulfill() }
        await fulfillment(of: [declined], timeout: 2)
        XCTAssertEqual(s.notice?.message, "The selected session or connection changed. Select it again.")
        s.connectionModeOverride = nil

        let rebound = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-11" })
        defer { ArchiveFixture.beforeArchiveReply = nil }
        var requests = 0
        ArchiveFixture.beforeArchiveReply = {
            requests += 1
            s.state.tasks.removeAll { $0.hostIdentity == rebound.hostIdentity }
        }
        let accepted = await s.archiveAfterConfirmation(rebound, origin: s.connectionMode)
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(accepted)
        XCTAssertFalse(s.marks.isArchived(rebound))

        var legacyData = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(closed)) as? [String: Any])
        legacyData["host_id"] = "older"
        let legacy = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: legacyData))
        s.state.tasks.append(legacy)
        await s.archiveAfterConfirmation(legacy, origin: s.connectionMode)
        XCTAssertFalse(s.marks.isArchived(legacy))
        XCTAssertTrue(s.notice?.message.contains("cannot confirm") == true)

        let missing = try XCTUnwrap(s.state.tasks.first { $0.id == "grid-8" })
        await s.archiveAfterConfirmation(missing, origin: s.connectionMode)
        XCTAssertFalse(s.marks.isArchived(missing))
        XCTAssertEqual(s.notice?.tone, .warning)
    }

    func testAClickOpensThePanelAtOnceAndArrowsAfterTheyRest() async throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        var resume: (() -> Void)?
        model.panelWait = { await withCheckedContinuation { continuation in resume = { continuation.resume() } } }
        let first = try XCTUnwrap(model.drawn(s).first)
        model.select(first.hostIdentity, store: s)
        XCTAssertEqual(model.panelSelection, first.hostIdentity)

        model.moveSelection(by: 1, store: s, across: true)
        let second = try XCTUnwrap(model.selection)
        XCTAssertNotEqual(second, first.hostIdentity)
        XCTAssertEqual(model.panelSelection, first.hostIdentity, "the panel waits while the arrows move")
        for _ in 0..<50 where resume == nil { await Task.yield() }
        let rest = try XCTUnwrap(resume)
        resume = nil
        rest()
        for _ in 0..<50 where model.panelSelection != second { await Task.yield() }
        XCTAssertEqual(model.panelSelection, second)

        // Return right after an arrow opens the selected panel at once.
        model.moveSelection(by: 1, store: s, across: true)
        let third = try XCTUnwrap(model.selectedTask(s))
        model.openPanelNow()
        XCTAssertEqual(model.panelSelection, third.hostIdentity)

        model.selection = nil
        XCTAssertNil(model.panelSelection)
        for _ in 0..<50 where resume == nil { await Task.yield() }
        resume?()
    }

    // spec[verify ui.action.check-before-repeat]
    func testPendingOnlyRegularFilterOwnsTheKeyboardBesideTheEditor() {
        let s = store(0)
        let controller = MainWindowController(store: s, managesActivationPolicy: false,
                                              canCheckForUpdates: { false }, onCheckForUpdates: {}, onQuit: {})
        let model = controller.model
        var ledger = PendingDispatchLedger()
        ledger.enqueue(PendingDispatch(id: "queue", prompt: "First", composerText: "First", project: nil,
                                       provider: .codex, hostId: nil, connection: s.connectionMode.connectionKey,
                                       createdAtSecs: 1_765_000_000))
        s.pendingDispatches = ledger
        XCTAssertTrue(model.showsInitialComposer(s, compact: false))
        XCTAssertEqual(controller.paneKind, .newSession)
        model.isFilterFocused = true
        let context = MainWindowKeys.Context(pane: controller.paneKind, isTyping: true, isFilterFocused: true)
        XCTAssertEqual(MainWindowKeys.intent(keyCode: MainWindowKeys.downArrow, characters: "", command: false,
                                             shift: false, option: false, control: false, context: context), .moveSelection(1))
        model.moveSelection(by: 1, store: s)
        XCTAssertEqual(model.panelPending(s)?.id, "queue")
    }

    func testTheWindowOwnsTheWorkspaceSizeAcrossCompactAndSplitSessions() throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        if policy != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if policy != .prohibited { _ = app.setActivationPolicy(policy) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("The window must stay offscreen") }
        let s = store(2)
        let model = MainWindowModel(defaults: nil)
        let first = try XCTUnwrap(model.drawn(s).first)
        let root = MainWindowView(store: s, model: model, overlayCoordinator: VaporOverlayCoordinator(),
                                  canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
        let hosting = NSHostingView(rootView: root)
        MainWindowController.configureContent(hosting)
        XCTAssertTrue(hosting.sizingOptions.isEmpty)
        let start = MainWindowMetrics.defaultSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: start),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            window.contentView = nil
            window.close()
        }
        window.contentView = hosting
        window.contentMinSize = MainWindowMetrics.minimumSize
        hosting.layoutSubtreeIfNeeded()
        model.select(first.hostIdentity, store: s, pushCompactDetail: true)
        for size in [start, MainWindowMetrics.minimumSize, MainWindowMetrics.compactPreviewSize, start] {
            window.setContentSize(size)
            hosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(hosting.bounds.size, size)
            XCTAssertEqual(window.contentMinSize, MainWindowMetrics.minimumSize)
            XCTAssertEqual(model.selectedTask(s)?.hostIdentity, first.hostIdentity)
        }
    }

    // spec[verify session.archive.stop-before-close]
    func testNarrowingDuringAnArrowMoveShowsTheCurrentCommandTarget() throws {
        let s = store(2)
        let model = MainWindowModel(defaults: nil)
        let first = try XCTUnwrap(model.drawn(s).first)
        model.panelWait = {}
        model.select(first.hostIdentity, store: s, pushCompactDetail: true)
        model.moveSelection(by: 1, store: s)
        XCTAssertEqual(model.panelTask(s)?.hostIdentity, first.hostIdentity)
        XCTAssertNotEqual(model.selectedTask(s)?.hostIdentity, first.hostIdentity)
        // Resize before the delayed panel can run on the main actor.
        model.compactLayout = true
        XCTAssertTrue(model.compactShowsDetail)
        XCTAssertEqual(model.panelTask(s)?.hostIdentity, model.selectedTask(s)?.hostIdentity)
    }

    // spec[verify ui.action.check-before-repeat]
    func testTheFirstUnansweredPromptIsReachableWithoutSendingTheDraft() {
        let s = store(0)
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        let host = "caf\u{e9}"
        s.state.selectedHostId = host
        s.dispatchPrompt = "A different draft"
        XCTAssertTrue(model.showsInitialComposer(s, compact: true))
        var ledger = PendingDispatchLedger()
        ledger.enqueue(PendingDispatch(id: "dispatch-a", prompt: "First", composerText: "First", project: nil,
                                       provider: .codex, hostId: host, connection: s.connectionMode.connectionKey,
                                       createdAtSecs: 1_765_000_000))
        s.pendingDispatches = ledger
        XCTAssertFalse(model.showsInitialComposer(s, compact: true))
        XCTAssertTrue(model.showsInitialComposer(s, compact: false), "The split view keeps the editor beside the grid")
        ledger.fail("dispatch-a", message: "No answer", cause: .timedOut)
        s.pendingDispatches = ledger
        model.filter = "no results"
        XCTAssertFalse(model.showsInitialComposer(s, compact: true), "The filter must stay reachable")
        model.filter = ""
        model.moveSelection(by: 1, store: s)
        XCTAssertEqual(model.pendingSelection, "dispatch-a")
        XCTAssertFalse(model.compactShowsDetail)
        XCTAssertFalse(model.showsInitialComposer(s, compact: false))
        model.openPanelNow(focus: true)
        XCTAssertTrue(model.compactShowsDetail)
        XCTAssertEqual(model.panelFocusRequest, .pending("dispatch-a"))
        XCTAssertNil(model.selectedTask(s))
        XCTAssertTrue(model.handleEscape(store: s))
        XCTAssertFalse(model.compactShowsDetail)
        XCTAssertFalse(model.showsInitialComposer(s, compact: true))
        XCTAssertEqual(s.dispatchPrompt, "A different draft")
        XCTAssertEqual(s.visiblePendingDispatches.map(\.id), ["dispatch-a"])

        model.selectPending("dispatch-a", pushCompactDetail: true)
        s.state.selectedHostId = "cafe\u{301}"
        model.syncSelection(s)
        XCTAssertNil(model.panelPending(s))
        XCTAssertFalse(model.compactShowsDetail)
        XCTAssertTrue(model.showsInitialComposer(s, compact: true))
    }

    func testReturnPushesOnlyTheSelectedSessionInCompactLayout() throws {
        let s = store(2)
        for compact in [true, false] {
            let model = MainWindowModel(defaults: nil)
            model.compactLayout = compact
            model.panelWait = {}
            model.moveSelection(by: 1, store: s)
            let selected = try XCTUnwrap(model.selectedTask(s))
            XCTAssertFalse(model.compactShowsDetail)
            model.openPanelNow(focus: true)
            XCTAssertEqual(model.compactShowsDetail, compact)
            XCTAssertEqual(model.panelTask(s)?.hostIdentity, selected.hostIdentity)
            XCTAssertEqual(model.panelFocusRequest, .session(selected.hostIdentity))
            XCTAssertTrue(model.handleEscape(store: s))
            XCTAssertNil(model.panelSelection)
            XCTAssertNil(model.panelFocusRequest)
        }
    }

    // spec[verify session.archive.stop-before-close]
    func testCompactArrowTargetsTheDisplayedMacForRexAndCommandDelete() throws {
        let now: UInt64 = 1_765_000_000
        func row(_ host: String, rex: String) -> TaskRecord {
            TaskRecord(id: "same", prompt: "", title: host, provider: .codex, cwd: "/fixture",
                       project: "demo", rexSession: rex, state: .working, headline: "Reading files",
                       createdAtSecs: now - 1, updatedAtSecs: now, hostId: host)
        }
        let outside = row("caf\u{e9}", rex: "")
        let inside = row("cafe\u{301}", rex: "pane")
        let s = SnapshotRenderer.makeStore(nowSecs: now, tasks: [outside, inside])
        let model = MainWindowModel(defaults: nil)
        model.compactLayout = true
        model.panelWait = {}
        model.select(outside.hostIdentity, store: s, pushCompactDetail: true)
        let order = model.walkOrder(s)
        let step = order.first == outside.hostIdentity ? 1 : -1
        // No suspension between moving and invoking the shortcut.
        model.moveSelection(by: step, store: s)
        let target = try XCTUnwrap(model.selectedTask(s))
        let panel = try XCTUnwrap(model.panelTask(s))
        XCTAssertEqual(target.hostIdentity, inside.hostIdentity)
        XCTAssertEqual(panel.hostIdentity, target.hostIdentity)
        XCTAssertTrue(SessionActions.canOpenInRex(panel))
        XCTAssertTrue(SessionActions.canOpenInRex(target))
        let context = MainWindowKeys.Context(pane: .sessions, hasSelection: model.selectedTask(s) != nil)
        XCTAssertEqual(MainWindowKeys.intent(keyCode: 15, characters: "R", command: true, shift: true,
                                             option: false, control: false, context: context), .openSelected)
        XCTAssertEqual(MainWindowKeys.intent(keyCode: MainWindowKeys.deleteKey, characters: "", command: true,
                                             shift: false, option: false, control: false, context: context), .archiveSelected)
        XCTAssertEqual(s.currentArchiveSelection(target, origin: s.connectionMode)?.hostIdentity, panel.hostIdentity)
        model.archive(target, store: s)
        XCTAssertEqual(s.notice?.primaryAction?.label, "Stop")
        XCTAssertFalse(s.marks.isArchived(target))

        model.moveSelection(by: -step, store: s, across: true)
        let returned = try XCTUnwrap(model.selectedTask(s))
        XCTAssertEqual(returned.hostIdentity, outside.hostIdentity)
        XCTAssertEqual(model.panelTask(s)?.hostIdentity, returned.hostIdentity)
        XCTAssertFalse(SessionActions.canOpenInRex(returned))
    }

    func testArrowsKeepThePanelDelayWhileTheGridIsVisible() throws {
        let s = store(2)
        for compact in [false, true] {
            let model = MainWindowModel(defaults: nil)
            model.compactLayout = compact
            model.panelWait = {}
            let first = try XCTUnwrap(model.drawn(s).first)
            model.select(first.hostIdentity, store: s, pushCompactDetail: !compact)
            model.moveSelection(by: 1, store: s)
            XCTAssertNotEqual(model.selectedTask(s)?.hostIdentity, first.hostIdentity)
            XCTAssertEqual(model.panelTask(s)?.hostIdentity, first.hostIdentity)
            model.openPanelNow()
        }
    }

    func testAWindowCoverKeepsMenuCommandsOffTheSessionBehindIt() throws {
        let s = store(3)
        let model = MainWindowModel(defaults: nil)
        let first = try XCTUnwrap(model.drawn(s).first)
        let second = try XCTUnwrap(model.drawn(s).last)
        XCTAssertNotEqual(first.hostIdentity, second.hostIdentity)
        model.select(first.hostIdentity, store: s)
        model.showsMissions = true
        model.navigate(store: s)
        XCTAssertTrue(model.showsMissions, "Raising the window retains the workspace")
        XCTAssertNil(model.selectedTask(s))
        model.navigate(selecting: second.hostIdentity, store: s)
        XCTAssertFalse(model.showsMissions)
        XCTAssertEqual(model.panelTask(s)?.hostIdentity, second.hostIdentity)
        XCTAssertEqual(model.selectedTask(s)?.hostIdentity, second.hostIdentity)
        model.showsMissions = true
        model.focusFilter()
        XCTAssertFalse(model.showsMissions)
    }

    func testLeavingAMissionWithInputRequiresAChoiceOnTheSameMac() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        model.showsMissions = true
        model.hasMissionInput = true
        s.state.selectedHostId = "caf\u{e9}"
        model.navigate(pane: .settings, store: s)
        XCTAssertTrue(model.showsMissions)
        XCTAssertEqual(model.pane, .sessions)
        let original = try XCTUnwrap(model.pendingNavigation)
        s.state.selectedHostId = "cafe\u{301}"
        model.leaveMission(original, store: s)
        XCTAssertTrue(model.showsMissions)
        XCTAssertNil(model.pendingNavigation)
        model.request(.filter, store: s)
        let cancelled = try XCTUnwrap(model.pendingNavigation)
        model.pendingNavigation = nil
        XCTAssertTrue(model.hasMissionInput)
        model.navigate(pane: .settings, store: s)
        model.leaveMission(cancelled, store: s)
        XCTAssertTrue(model.showsMissions, "A dismissed action cannot discard edits on the next attempt")
        model.leaveMission(try XCTUnwrap(model.pendingNavigation), store: s)
        XCTAssertFalse(model.sessionsCovered)
        XCTAssertFalse(model.hasMissionInput)
        XCTAssertEqual(model.pane, .settings)
    }

    func testDiscardTargetsTheSessionThatReplacedTheQueuedRow() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(model.drawn(s).first)
        for resolves in [false, true] {
            var ledger = PendingDispatchLedger()
            ledger.enqueue(PendingDispatch(id: "dispatch-open", prompt: task.prompt, composerText: task.prompt,
                                           project: nil, provider: task.provider, hostId: nil,
                                           connection: s.connectionMode.connectionKey, createdAtSecs: 1_765_000_000))
            s.pendingDispatches = ledger
            model.showsMissions = true
            model.hasMissionInput = true
            model.navigate(selecting: "dispatch-open", store: s)
            let request = try XCTUnwrap(model.pendingNavigation)
            if resolves {
                ledger.resolve("dispatch-open", with: task)
                s.pendingDispatches = ledger
            } else {
                s.pendingDispatches = PendingDispatchLedger()
            }
            model.leaveMission(request, store: s)
            XCTAssertEqual(model.showsMissions, !resolves)
            XCTAssertEqual(model.hasMissionInput, !resolves)
            XCTAssertEqual(model.selection, resolves ? task.hostIdentity : nil)
            XCTAssertEqual(model.panelTask(s)?.hostIdentity, resolves ? task.hostIdentity : nil)
            XCTAssertNil(model.pendingSelection)
        }
    }

    func testDiscardExpiresAfterReconnectingToTheSameMac() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        model.showsMissions = true
        model.hasMissionInput = true
        model.navigate(pane: .settings, store: s)
        let request = try XCTUnwrap(model.pendingNavigation)
        let original = s.connectionModeOverride
        s.connectionModeOverride = .local(.defaultLocal)
        s.connectionModeOverride = original
        model.leaveMission(request, store: s)
        XCTAssertTrue(model.showsMissions)
        model.navigate(pane: .settings, store: s)
        let next = try XCTUnwrap(model.pendingNavigation)
        s.selectHost("another")
        s.selectHost(nil)
        model.leaveMission(next, store: s)
        XCTAssertTrue(model.showsMissions)
        XCTAssertTrue(model.hasMissionInput)
        XCTAssertNil(model.pendingNavigation)
    }

    func testAReplacedWrapperCannotAcceptDiscardedEdits() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let task = ArchiveFixture.session()
        s.state.tasks = [task]
        model.showsMissions = true
        model.hasMissionInput = true
        model.navigate(selecting: task.hostIdentity, store: s)
        let request = try XCTUnwrap(model.pendingNavigation)
        s.state.tasks = [ArchiveFixture.session("replacement")]
        model.leaveMission(request, store: s)
        XCTAssertTrue(model.showsMissions)
        XCTAssertTrue(model.hasMissionInput)
        XCTAssertNil(model.selection)
    }

    func testGridAndReuseDoNotBypassUnsentMissionText() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let task = try XCTUnwrap(model.drawn(s).first)
        s.dispatchPrompt = "Keep my draft"
        model.showsMissions = true
        model.hasMissionInput = true
        GridMenu.open(task, store: s, model: model)
        XCTAssertNotNil(model.pendingNavigation)
        XCTAssertNil(model.selection)
        model.pendingNavigation = nil
        SessionActions.dispatchAgain(task, store: s, model: model)
        XCTAssertEqual(s.dispatchPrompt, "Keep my draft")
        XCTAssertTrue(model.hasMissionInput)
        model.leaveMission(try XCTUnwrap(model.pendingNavigation), store: s)
        XCTAssertFalse(model.hasMissionInput)
        XCTAssertEqual(model.pane, .newSession)
        XCTAssertNotEqual(s.dispatchPrompt, "Keep my draft")
    }

    // spec[verify writing.send.draft-only] spec[verify ui.action.primary]
    func testFailedRowEditsWaitForConsentAndTheSameAttempt() throws {
        enum Change: CaseIterable { case none, keep, typing, gone, replaced, retried }
        for change in Change.allCases {
            let s = store(0)
            let model = MainWindowModel(defaults: nil)
            model.showsMissions = true
            model.hasMissionInput = true
            let row = PendingDispatch(id: "dispatch-open", prompt: "café", composerText: "café", project: nil,
                                      provider: .codex, hostId: nil, connection: s.connectionMode.connectionKey,
                                      createdAtSecs: s.nowSecs, phase: .failed("Offline", .unreachable))
            s.pendingDispatches.enqueue(row)
            model.request(.editFailed(row), store: s)
            let request = try XCTUnwrap(model.pendingNavigation)
            XCTAssertTrue(s.dispatchPrompt.isEmpty)
            XCTAssertEqual(s.visiblePendingDispatches, [row])
            XCTAssertTrue(model.hasMissionInput)
            switch change {
            case .none: break
            case .keep: model.pendingNavigation = nil
            case .typing: s.dispatchPrompt = "Something else"
            case .gone: s.pendingDispatches.remove(row.id)
            case .replaced:
                s.pendingDispatches.remove(row.id)
                s.pendingDispatches.enqueue(PendingDispatch(id: row.id, prompt: row.prompt, composerText: "cafe\u{301}",
                    project: nil, provider: .codex, hostId: nil, connection: row.connection,
                    createdAtSecs: s.nowSecs, phase: row.phase))
            case .retried: _ = s.pendingDispatches.requeue(row.id, nowSecs: s.nowSecs + 1, knownSessions: [])
            }
            let before = s.visiblePendingDispatches
            let focus = s.promptFocusRequest
            model.leaveMission(request, store: s)
            XCTAssertEqual(model.hasMissionInput, change != .none)
            XCTAssertEqual(model.showsMissions, change != .none)
            XCTAssertEqual(model.pane, change == .none ? .newSession : .sessions)
            XCTAssertEqual(s.promptFocusRequest, focus + (change == .none ? 1 : 0))
            if change == .none {
                XCTAssertEqual(s.dispatchPrompt, row.composerText)
                XCTAssertEqual(s.selectedProvider, .codex)
            } else {
                XCTAssertEqual(s.dispatchPrompt, change == .typing ? "Something else" : "")
                XCTAssertEqual(s.visiblePendingDispatches, before)
            }
        }
    }

    // spec[verify session.archive.list]
    func testShowArchivedWaitsForMissionConfirmation() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        model.showsMissions = true
        model.hasMissionInput = true
        model.request(.archive, store: s)
        XCTAssertTrue(model.showsMissions)
        XCTAssertFalse(model.showsArchive)
        model.leaveMission(try XCTUnwrap(model.pendingNavigation), store: s)
        XCTAssertFalse(model.showsMissions)
        XCTAssertTrue(model.showsArchive)
    }

    func testMenuOpensPendingPromptsAndSettingsOverTheWorkspace() throws {
        let s = store()
        var ledger = PendingDispatchLedger()
        ledger.enqueue(PendingDispatch(id: "draft", prompt: "Check the fix", composerText: "Check the fix",
                                       project: nil, provider: .codex, hostId: nil,
                                       connection: s.connectionMode.connectionKey, createdAtSecs: 1_765_000_000))
        s.pendingDispatches = ledger
        let pending = try XCTUnwrap(s.visiblePendingDispatches.first)
        let model = MainWindowModel(defaults: nil)
        model.showsMissions = true
        model.navigate(selecting: pending.id, store: s)
        XCTAssertFalse(model.showsMissions)
        XCTAssertEqual(model.panelPending(s)?.id, pending.id)
        XCTAssertNil(model.selectedTask(s))
        model.showsMissions = true
        model.navigate(pane: .settings, store: s)
        XCTAssertFalse(model.showsMissions)
        XCTAssertEqual(model.pane, .settings)
    }

    func testMenuPromptFromArchiveReturnsToItsMacOnBack() throws {
        let s = store(0)
        s.state.selectedHostId = "desk"
        var ledger = PendingDispatchLedger()
        for host in ["desk", "studio"] {
            ledger.enqueue(PendingDispatch(id: host, prompt: "First", composerText: "First", project: nil,
                                           provider: .codex, hostId: host, connection: s.connectionMode.connectionKey,
                                           createdAtSecs: 1_765_000_000))
        }
        s.pendingDispatches = ledger
        let pending = try XCTUnwrap(s.visiblePendingDispatches.first)
        for compact in [false, true] {
            let model = MainWindowModel(defaults: nil)
            model.compactLayout = compact
            model.request(.archive, store: s)
            XCTAssertTrue(model.drawnPending(s).isEmpty)
            model.selectPending(pending.id, pushCompactDetail: true)
            XCTAssertFalse(model.showsArchive)
            XCTAssertEqual(model.panelPending(s)?.id, "desk")
            XCTAssertFalse(model.showsInitialComposer(s, compact: compact))
            model.closePending()
            XCTAssertFalse(model.compactShowsDetail)
            XCTAssertEqual(model.drawnPending(s).map(\.id), ["desk"])
        }
    }

    // spec[verify session.archive.list]
    func testArrowKeysRevealTheNextBatchOfClosedAndArchivedSessionsBeforeLayout() throws {
        let now: UInt64 = 1_765_000_000
        let records = (0..<(2 * SessionGrid.recentPage)).map { index in
            TaskRecord(id: "done-\(index)", prompt: "Archive test", title: "Example", provider: .codex,
                       cwd: "/fixture", project: "demo", rexSession: "", state: .exited, headline: "",
                       createdAtSecs: now - 100, updatedAtSecs: now - UInt64(index))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: records)
        for archived in [false, true] {
            if archived { for record in records { store.marks.archive(record) } }
            let model = MainWindowModel(defaults: nil)
            model.showsArchive = archived
            model.panelWait = {}
            let initial = model.walkOrder(store)
            XCTAssertEqual(initial.count, SessionGrid.recentPage)
            model.select(try XCTUnwrap(initial.last), store: store)
            model.moveSelection(by: 1, store: store, across: true)
            let revealed = model.walkOrder(store)
            XCTAssertEqual(revealed.count, records.count)
            XCTAssertEqual(model.selection, revealed.dropFirst(initial.count).first)
            XCTAssertTrue(model.revealsSelection)

            let grid = MainWindowModel(defaults: nil)
            grid.showsArchive = archived
            grid.panelWait = {}
            grid.gridColumns = 5
            grid.select(try XCTUnwrap(initial.last), store: store)
            grid.moveSelection(by: 1, store: store, across: true)
            XCTAssertEqual(grid.selection, revealed[initial.count], "A page may end partway through a grid row")
            XCTAssertEqual(grid.walkOrder(store), revealed)
            grid.moveSelection(by: -1, store: store, across: true)
            XCTAssertEqual(grid.selection, initial.last)

            let boundary = MainWindowModel(defaults: nil)
            boundary.showsArchive = archived
            boundary.panelWait = {}
            boundary.moveToBoundary(last: true, store: store)
            XCTAssertEqual(boundary.selection, revealed.last)
            XCTAssertEqual(boundary.walkOrder(store), revealed)
            boundary.moveToBoundary(last: false, store: store)
            XCTAssertEqual(boundary.selection, initial.first)
            XCTAssertEqual(boundary.walkOrder(store), revealed)
        }
    }

    func testPendingFocusIsConsumedOnceAcrossRemountsAndWindows() {
        let s = store()
        s.promptFocusRequest += 1
        let first = s.promptFocusRequest
        XCTAssertFalse(s.takePromptFocus(first, menu: true))
        XCTAssertTrue(s.takePromptFocus(first, menu: false))
        XCTAssertFalse(s.takePromptFocus(first, menu: false))
        s.promptFocusRequest += 1
        s.cancelPromptFocus()
        XCTAssertFalse(s.takePromptFocus(s.promptFocusRequest, menu: false))
        s.promptFocusRequest += 1
        XCTAssertFalse(s.takePromptFocus(first, menu: false))
        XCTAssertTrue(s.takePromptFocus(s.promptFocusRequest, menu: false))
    }

    func testGridStartsEachSectionOnANewRowAndForgetsOldColumnsOnResize() throws {
        let s = store(10)
        let model = MainWindowModel(defaults: nil)
        let first = try XCTUnwrap(model.layout(s).sessions.first)
        model.togglePin(first, store: s)
        model.gridColumns = 3
        let rows = model.navigationRows(s)
        XCTAssertEqual(rows.first, [first.hostIdentity])
        XCTAssertEqual(rows.flatMap { $0 }, model.walkOrder(s))
        XCTAssertGreaterThanOrEqual(rows.count, 3)
        model.select(rows[1][2], store: s)
        model.moveSelection(by: -1, store: s)
        XCTAssertEqual(model.selection, first.hostIdentity)
        model.moveSelection(by: 1, store: s)
        XCTAssertEqual(model.selection, rows[1][2])
        model.gridColumns = 1
        model.moveSelection(by: 1, store: s)
        XCTAssertEqual(model.selection, rows[2][0])
        model.moveToBoundary(last: true, store: s)
        XCTAssertEqual(model.selection, rows.last?.last)
        model.moveToBoundary(last: false, store: s)
        XCTAssertEqual(model.selection, first.hostIdentity)
    }

    func testArrowKeysWalkQueuedAndFailedPromptsWhereTheyAreDrawn() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        model.panelWait = {}
        model.gridColumns = 3
        var ledger = PendingDispatchLedger()
        for id in ["dispatch-a", "dispatch-b"] {
            ledger.enqueue(PendingDispatch(id: id, prompt: "prompt \(id)", composerText: "prompt \(id)", project: nil,
                                           provider: .claude, hostId: nil, createdAtSecs: 1_765_000_000))
        }
        ledger.fail("dispatch-a", message: "rex refused")
        s.pendingDispatches = ledger

        let sessions = model.layout(s).sessions.map(\.hostIdentity)
        let walk = model.walkOrder(s)
        XCTAssertEqual(Array(walk.prefix(2 + sessions.count)), ["dispatch-b", "dispatch-a"] + sessions,
                       "the prompts lead the Sessions section, as drawn")

        // Right from nothing lands on the first cell, a queued prompt, and opens its panel.
        model.moveSelection(by: 1, store: s, across: true)
        XCTAssertEqual(model.pendingSelection, "dispatch-b")
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.panelPending(s)?.id, "dispatch-b")
        XCTAssertTrue(model.revealsSelection, "the grid scrolls the cell into view")

        // Down moves one row of three cells: the session under it, in the same column.
        model.moveSelection(by: 1, store: s)
        XCTAssertEqual(model.selection, sessions[1], "two prompts and one session fill the first row")
        XCTAssertNil(model.pendingSelection)

        // Up returns to the prompt, and left and right pass through the failed one.
        model.moveSelection(by: -1, store: s)
        XCTAssertEqual(model.pendingSelection, "dispatch-b")
        model.moveSelection(by: 1, store: s, across: true)
        XCTAssertEqual(model.pendingSelection, "dispatch-a")
        model.moveSelection(by: 1, store: s, across: true)
        XCTAssertEqual(model.selection, sessions[0])

        // The filter hides a prompt from the walk as it hides its cell.
        model.filter = "dispatch-a"
        XCTAssertEqual(model.walkOrder(s).filter { $0.hasPrefix("dispatch-") }, ["dispatch-a"])
    }

    // spec[verify ui.panel.resizable] spec[verify session.panel.open]
    func testDisplayedSessionOwnsItsDividerEvenIfThePointerOutlivesTheSelection() throws {
        let s = store()
        let suite = "vapor-splits-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = MainWindowModel(defaults: defaults)
        model.chosenGridWidth = 382
        model.keepGridWidth()
        let rows = model.drawn(s)
        let first = try XCTUnwrap(rows.first), second = try XCTUnwrap(rows.dropFirst().first)
        model.select(first.hostIdentity, store: s)
        let firstKey = try XCTUnwrap(model.splitKey)
        XCTAssertEqual(model.panelTask(s)?.hostIdentity, first.hostIdentity)
        model.resizeSplit(504, from: 382, for: firstKey)
        XCTAssertEqual(model.splitWidth(for: firstKey), 504)
        XCTAssertEqual(MainWindowModel(defaults: defaults).splitWidth(for: firstKey), 382)
        model.commitSplit(for: firstKey)
        model.resizeSplit(380, from: 380, for: firstKey)
        model.commitSplit(for: firstKey)
        XCTAssertEqual(model.splitWidth(for: firstKey), 504)
        model.resizeSplit(350, from: 380, for: firstKey)
        model.resizeSplit(380, from: 350, for: firstKey)
        model.commitSplit(for: firstKey)
        XCTAssertEqual(model.splitWidth(for: firstKey), 504)
        model.resizeSplit(606, from: 504, for: firstKey)
        model.select(second.hostIdentity, store: s)
        let next = try XCTUnwrap(model.splitKey)
        XCTAssertNotEqual(next, firstKey)
        model.resizeSplit(610, from: 606, for: firstKey)
        model.commitSplit(for: firstKey)
        XCTAssertEqual(model.splitWidth(for: next), 382)
        XCTAssertEqual(model.splitWidth(for: firstKey), 504)
        model.resizeSplit(449, from: 382, for: next)
        model.commitSplit(for: next)
        let reopened = MainWindowModel(defaults: defaults)
        XCTAssertEqual(reopened.splitWidth(for: next), 449)
        XCTAssertEqual(reopened.splitWidth(for: firstKey), 504)
        reopened.select(first.hostIdentity, store: s)
        reopened.resizeSplit(nil, from: 504, for: firstKey)
        reopened.commitSplit(for: firstKey)
        let last = MainWindowModel(defaults: defaults)
        XCTAssertNil(last.splitWidth(for: firstKey))
        XCTAssertEqual(last.splitWidth(for: next), 449)
        XCTAssertEqual(last.chosenGridWidth, 382)
    }

    func testTheDividerWidthIsStoredWhenTheDragEnds() throws {
        let suite = "vapor-divider-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = MainWindowModel(defaults: defaults)
        model.chosenGridWidth = 412
        model.chosenGridWidth = 430
        XCTAssertNil(defaults.object(forKey: "vapor.main.gridWidth"), "a drag writes nothing while it moves")
        model.keepGridWidth()
        XCTAssertEqual(defaults.double(forKey: "vapor.main.gridWidth"), 430)
        XCTAssertEqual(MainWindowModel(defaults: defaults).chosenGridWidth, 430)
        model.chosenGridWidth = nil
        model.keepGridWidth()
        XCTAssertNil(defaults.object(forKey: "vapor.main.gridWidth"))
    }

    func testUnpinReturnsTheCellToTheEndOfSessions() throws {
        let s = store()
        let model = MainWindowModel(defaults: nil)
        let last = try XCTUnwrap(model.layout(s).sessions.last)
        model.togglePin(last, store: s)
        XCTAssertEqual(model.layout(s).pinned.map(\.id), [last.id])
        model.togglePin(last, store: s)
        XCTAssertTrue(model.layout(s).pinned.isEmpty)
        XCTAssertEqual(model.layout(s).sessions.last?.id, last.id)
    }
}
