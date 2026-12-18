// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import os
import SwiftUI
import XCTest
import VaporUI
@testable import VaporApp
@testable import VaporMacCore

private actor HistoryPages {
    private(set) var requests: [String] = []
    private let cursor = SessionHistoryCursor(updatedAtSecs: "980", id: "row-20")

    func read(_ before: SessionHistoryCursor?) async throws -> SessionHistoryPage {
        requests.append(before?.id ?? "first")
        try await Task.sleep(for: .milliseconds(60))
        if before != nil, before != cursor { throw VaporClientError.invalidResponse }
        if requests.count == 2 { throw URLError(.networkConnectionLost) }
        let range = before == nil ? 1...20 : 21...40
        let rows = range.map { number in
            let subjects = ["Check the invoice preview", "Read the mobile sign-in flow", "Compare archived reports",
                            "Review the project settings", "Test the permission prompt"]
            return SessionHistoryRow(TaskRecord(id: "row-\(number)", prompt: "Verify this change on the test device.",
                                                title: "\(number). " + subjects[(number - 1) % subjects.count],
                                                provider: .codex, cwd: "/example", project: "Notebook", rexSession: "",
                                                state: .exited, headline: "Reviewed the sample project.",
                                                createdAtSecs: 1, updatedAtSecs: UInt64(1000 - number)))
        }
        return SessionHistoryPage(tasks: rows, nextCursor: before == nil ? cursor : nil)
    }
}

private final class ArchivePages: URLProtocol, @unchecked Sendable {
    static let reads = OSAllocatedUnfairLock(initialState: [String]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url, url.path == "/v1/history/tasks",
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.contains(URLQueryItem(name: "host_id", value: "studio")) else {
                throw URLError(.badURL)
            }
            let before = items.first { $0.name == "before_id" }?.value
            let count = Self.reads.withLock {
                $0.append(before ?? "start")
                return $0.count
            }
            if count == 2 { throw URLError(.networkConnectionLost) }
            let rows = (before == nil ? 1...25 : 26...50).map { index in
                SessionHistoryRow(TaskRecord(id: "row-\(index)", prompt: "Check the sample report on the test device.",
                                              title: "Review report \(index)", provider: .codex, cwd: "/example",
                                              project: "Notebook", rexSession: "", state: .exited,
                                              headline: "Checked the totals.", createdAtSecs: 1, updatedAtSecs: UInt64(100 - index)))
            }
            let cursor = SessionHistoryCursor(updatedAtSecs: "75", id: "row-25")
            let page = SessionHistoryPage(tasks: rows, nextCursor: before == nil ? cursor : nil)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONEncoder().encode(page))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class ContinuousListTests: XCTestCase {
    private func wait(in host: NSView, for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private func viewport(in host: NSView) -> VaporOverlayScrollView? {
        if let view = host as? VaporOverlayScrollView { return view }
        for child in host.subviews {
            if let view = viewport(in: child) { return view }
        }
        return nil
    }

    private func snapshot(_ name: String, in host: NSView) throws {
        guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let url = URL(fileURLWithPath: folder).appendingPathComponent("history-\(name).png")
        try SnapshotRenderer.writePNG(host, to: url, size: host.bounds.size)
    }

    // spec[verify ui.surfaces.shared]
    func testPromptHistoryAppendsFromTheSameCursorAfterAnInterruption() async throws {
        @MainActor final class Prompts {
            var cursors: [String?] = []
            func read(_ filter: ComposerHistoryFilter, _ cursor: String?) async throws -> ComposerHistoryPage {
                cursors.append(cursor)
                if cursors.count == 2 { throw URLError(.timedOut) }
                let range = cursor == nil ? 1...25 : 25...49
                let items = range.map {
                    ComposerHistoryItem(id: "prompt-\($0)", kind: .prompt, sessionID: "s", project: nil,
                                        startedAtSecs: 10, excerpt: "Review document \($0)")
                }
                return ComposerHistoryPage(items: items, nextCursor: cursor == nil ? "more" : nil,
                                           projects: [], usedVectors: false)
            }
        }

        let prompts = Prompts()
        let menus = VaporOverlayCoordinator()
        let view = VaporSmoothScrollView {
            VaporComposerHistory(records: [], menus: menus, slot: { _ in nil }, load: prompts.read)
        }.environment(menus).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 440, height: 480)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil }
        try await wait(in: host) { (self.viewport(in: host)?.documentView?.bounds.height ?? 0) > 800 }
        let scroll = try XCTUnwrap(viewport(in: host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        let first = document.bounds.height
        func end() {
            clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
        }
        XCTAssertEqual(prompts.cursors, [nil])
        end()
        try await wait(in: host) { prompts.cursors.count == 2 && document.bounds.height > first }
        end()
        let retry = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        try await wait(in: host) { document.bounds.height > 1.7 * first }
        XCTAssertGreaterThan(clip.bounds.minY, first - clip.bounds.height - 1)
        end()
        XCTAssertEqual(prompts.cursors, [nil, "more", "more"])
        XCTAssertTrue(viewport(in: host) === scroll)
    }

    func testASparseScanRejectsCursorsThatRepeatReverseOrAreMalformed() async throws {
        let first = SessionHistoryCursor(updatedAtSecs: "25", id: "b")
        for invalid in [first, .init(updatedAtSecs: "25", id: "c"),
                        .init(updatedAtSecs: "26", id: "a"), .init(updatedAtSecs: "024", id: "a")] {
            var reads = 0
            do {
                _ = try await SessionHistoryPage.scan(before: nil, fromDevice: nil, skips: 4) { before in
                    reads += 1
                    return SessionHistoryPage(tasks: [], nextCursor: before == nil ? first : invalid)
                } shouldSkip: { _ in true }
                XCTFail("Sparse history followed an invalid cursor")
            } catch VaporClientError.invalidResponse {
                XCTAssertEqual(reads, 2)
            }
        }
    }

    // spec[verify session.archive.list] spec[verify ui.surfaces.shared]
    func testEmptyHistoryWindowsCannotCarryACursorAcrossSources() async throws {
        @MainActor final class Sparse {
            var cursors: [String] = []

            func read(_ before: SessionHistoryCursor?) -> SessionHistoryPage {
                cursors.append(before?.id ?? "start")
                switch cursors.count {
                case 1: return SessionHistoryPage(tasks: [], nextCursor: .init(updatedAtSecs: "30", id: "mac"))
                case 2: return SessionHistoryPage(tasks: [], nextCursor: .init(updatedAtSecs: "20", id: "phone")).markedDeviceCopy()
                default: return SessionHistoryPage(tasks: [])
                }
            }
        }
        let source = Sparse()
        let view = VaporSessionHistoryView(hosts: [], hostID: "desk", requiresHost: true,
                                           load: { _, _, before in await source.read(before) }, close: {})
            .environment(\.accessibilityEnabled, true)
        let size = NSRect(x: 0, y: 0, width: 360, height: 400)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = size
        defer { window.contentView = nil }
        try await wait(in: host) { source.cursors.count >= 2 }
        let retry = try SnapshotRenderer.element(in: host, text: "Retry", enabled: true)
        XCTAssertEqual(source.cursors, ["start", "mac"])
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        try await wait(in: host) { source.cursors.count >= 3 }
        XCTAssertEqual(source.cursors, ["start", "mac", "start"])
    }

    private func sidebarStore(windowOpen: Bool = false, transport: URLProtocol.Type = MissionTestProtocol.self) -> PoolStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [transport]
        let session = URLSession(configuration: configuration)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: root)
        }
        let store = PoolStore(session: session,
            environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:9", "VAPOR_MAC_LOG_PATH": "/dev/null"],
            loadCloudToken: { nil }, findBrowserExecutable: { nil }, locateRex: { nil },
            marksURL: root.appendingPathComponent("marks.json"))
        // Simulate visibility before connecting so a window-open refresh
        // cannot replace the fixture. The NSWindow itself stays hidden.
        store.isMainWindowOpen = windowOpen
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true),
            hosts: [HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 3,
                                projectCount: 1, activeTasks: 0)])
        store.sessionsLoaded = true
        return store
    }

    // spec[verify session.archive.list] spec[verify ui.surfaces.shared]
    func testArchiveFollowsTheGridAcrossDetailAndWidthChanges() throws {
        let store = sidebarStore()
        let model = MainWindowModel(defaults: nil)
        model.showsArchive = true
        model.filter = "desktop"
        func readers() -> [OlderSessionSource.ID] { OlderSessionSource.targets(store, model: model).map(\.id) }
        let initial = readers()
        XCTAssertEqual(initial.count, 1)
        for pane: MainPane in [.apps, .forum, .pool, .settings, .newSession, .sessions] {
            model.pane = pane
            XCTAssertEqual(readers(), initial)
            model.compactLayout = true
            XCTAssertEqual(readers(), pane == .newSession || pane == .sessions ? initial : [])
            model.compactLayout = false
        }
        model.compactLayout = true
        model.compactShowsDetail = true
        XCTAssertTrue(readers().isEmpty)
        let first = try missionPage("studio", id: "alerts")
        model.selectMission(try XCTUnwrap(first.missions.first?.gridKey))
        XCTAssertTrue(readers().isEmpty)
        model.compactLayout = false
        XCTAssertEqual(readers(), initial)
        model.showsMissions = true
        XCTAssertTrue(readers().isEmpty)
        model.showsMissions = false
        XCTAssertEqual(readers(), initial)
        store.sessionsLoaded = false
        XCTAssertTrue(readers().isEmpty)
    }

    // spec[verify mission.grid.section] spec[verify ui.surfaces.shared]
    func testMissionsContinueInTheSidebarBesideAnOpenDetail() async throws {
        try await withSidebar(windowOpen: true, verify: exerciseSidebar)
    }

    func testAnOccludedSidebarWaitsAtThePageBoundary() async throws {
        try await withSidebar(windowOpen: false, verify: exerciseSidebar)
    }

    // spec[verify mission.grid.section]
    func testFilteredMissionsContinueFromAnEmptySidebarOnlyWhileVisible() async throws {
        let server = MissionTestProtocol.host
        try await withSidebar(windowOpen: false, filter: "onboarding") { host, _, model in
            _ = try SnapshotRenderer.element(in: host, text: "Show more Missions", inScroll: true)
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertTrue(server.seenCursors().isEmpty)
            XCTAssertFalse(model.missionGrid.busy || model.missionGrid.failed)
        }
        try await withSidebar(windowOpen: true, filter: "onboarding") { host, store, model in
            let grid = model.missionGrid
            let pane = model.pane
            let first = grid.rows.map(\.id)
            // Let the filter settle during a refresh. The boundary must still
            // work when the same cursor becomes available again.
            await grid.refresh(MissionGridScope(store)) { _, _ in
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertTrue(server.seenCursors().isEmpty)
                return try missionPage("studio", ids: first, next: "imports")
            }
            try await wait(in: host) { grid.more.isEmpty && !grid.busy }
            XCTAssertEqual(server.seenCursors(), ["imports"])
            XCTAssertFalse(grid.failed)
            XCTAssertEqual(model.pane, pane)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.grid.mission.studio.welcome", inScroll: true)
            try snapshot("sidebar-filtered", in: host)
        }
    }

    func testASidebarPageWithNoNewMatchesWaitsForTheReader() async throws {
        // A short list with one earlier match must not drain the host either.
        let server = MissionTestProtocol.host
        for filter in ["reports", "billing"] {
            try await withSidebar(windowOpen: true, filter: filter, pages: [["tickets"], ["welcome"]]) { host, _, model in
                let grid = model.missionGrid
                try await wait(in: host) { !server.seenCursors().isEmpty && !grid.busy }
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertEqual(server.seenCursors(), ["imports"])
                XCTAssertEqual(grid.more[Data("studio".utf8)], "tickets")
                let more = try SnapshotRenderer.element(in: host, text: "Show more Missions", inScroll: true, enabled: true)
                XCTAssertTrue(more.accessibilityPerformPress?() == true)
                try await wait(in: host) { grid.more.isEmpty && !grid.busy }
                XCTAssertEqual(server.seenCursors(), ["imports", "tickets"])
                XCTAssertFalse(grid.failed)
            }
        }
    }

    func testArchiveAndNewFiltersGetTheirOwnMissionBoundary() async throws {
        let server = MissionTestProtocol.host
        let pages = [["tickets"], ["welcome"], ["work"]]
        try await withSidebar(windowOpen: true, filter: "reports", pages: pages) { host, store, model in
            let grid = model.missionGrid
            try await wait(in: host) { grid.more[Data("studio".utf8)] == "tickets" && !grid.busy }
            // Leave session-history reads out of the Mission-only fixture.
            store.sessionsLoaded = false
            model.showsArchive = true
            try await wait(in: host) { grid.more[Data("studio".utf8)] == "welcome" && !grid.busy }
            XCTAssertEqual(server.seenCursors(), ["imports", "tickets"])
            model.filter = "finance"
            host.layoutSubtreeIfNeeded()
            model.compactLayout = true
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(server.seenCursors(), ["imports", "tickets"], "A covered filter must not request a page")
            model.compactLayout = false
            try await wait(in: host) { grid.more.isEmpty && !grid.busy }
            XCTAssertEqual(server.seenCursors(), ["imports", "tickets", "welcome"])
            XCTAssertFalse(grid.failed)
        }
    }

    // spec[verify session.archive.list] spec[verify session.grid.layout]
    func testOlderCardsFillAPartialLineAndKeepTheirPreviewAfterARetry() async throws {
        VaporFonts.register()
        ArchivePages.reads.withLock { $0 = [] }
        let store = sidebarStore(transport: ArchivePages.self)
        let model = MainWindowModel(defaults: nil)
        model.showsArchive = true
        let source = try XCTUnwrap(OlderSessionSource.targets(store, model: model).first)
        let window = SessionRenderWindow()
        let view = VaporSmoothScrollView {
            OlderSessionSection(source: source, store: store, model: model, columns: 3,
                                size: CGSize(width: 200, height: 100), renderWindow: window)
                .padding(12)
                .coordinateSpace(name: "summaryDocument")
        }
        .environment(\.accessibilityEnabled, true)
        .background(VaporTheme.panelBg)
        let frame = NSRect(x: 0, y: 0, width: 640, height: 460)
        let surface = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        surface.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        surface.contentView = host
        host.frame = frame
        defer { surface.contentView = nil }
        XCTAssertFalse(surface.isVisible)
        func press(_ title: String) throws {
            let button = try SnapshotRenderer.element(in: host, text: title, inScroll: true, enabled: true)
            XCTAssertTrue(button.accessibilityPerformPress?() == true)
        }
        try press("Show older")
        try await wait(in: host) { (self.viewport(in: host)?.documentView?.bounds.height ?? 0) > 900 }
        let scroll = try XCTUnwrap(viewport(in: host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        func move(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            window.updateGrid(frames: [:], clip: clip.bounds)
            host.layoutSubtreeIfNeeded()
        }
        let first = document.bounds.height
        move(first - clip.bounds.height)
        try press("Show older")
        try await wait(in: host) { document.bounds.height > first && ArchivePages.reads.withLock { $0.count } == 2 }
        move(document.bounds.height - clip.bounds.height)
        _ = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true)
        try snapshot("archive-retry", in: host)
        try press("Retry")
        try await wait(in: host) { document.bounds.height > 1.5 * first }
        let height = document.bounds.height
        move(first - 270)
        func card(_ index: Int, expanded: Bool) throws -> AnyObject {
            try SnapshotRenderer.element(in: host, id: "vapor.grid.older.studio:row-\(index)",
                                         text: expanded ? "Expanded" : "Collapsed", inScroll: true, enabled: true)
        }
        let row25 = try card(25, expanded: false)
        let row26 = try card(26, expanded: false)
        XCTAssertEqual(try XCTUnwrap(row25.accessibilityFrame?()).minY,
                       try XCTUnwrap(row26.accessibilityFrame?()).minY, accuracy: 1)
        try snapshot("archive-continued", in: host)
        XCTAssertTrue(row26.accessibilityPerformPress?() == true)
        try await wait(in: host) { document.bounds.height > height + 60 }
        _ = try card(26, expanded: true)
        move(document.bounds.height - clip.bounds.height)
        _ = try card(50, expanded: false)
        move(first - 270)
        _ = try card(26, expanded: true)
        try snapshot("archive-preview", in: host)
        try press("Close preview")
        try await wait(in: host) { abs(document.bounds.height - height) < 1 }
        _ = try card(26, expanded: false)

        // Reports 48 and 49 straddle the first group boundary.
        move(height - clip.bounds.height)
        let before = try XCTUnwrap(card(48, expanded: false).accessibilityFrame?())
        let next = try card(49, expanded: false)
        let after = try XCTUnwrap(next.accessibilityFrame?())
        XCTAssertEqual(abs(before.midY - after.midY), 100 + CGFloat(GridDensity.gap), accuracy: 1)
        XCTAssertTrue(next.accessibilityPerformPress?() == true)
        try await wait(in: host) { document.bounds.height > height + 60 }
        move(document.bounds.height - clip.bounds.height)
        _ = try card(49, expanded: true)
        try press("Close preview")
        try await wait(in: host) { abs(document.bounds.height - height) < 1 }
        _ = try card(49, expanded: false)
        XCTAssertTrue(scroll === viewport(in: host))
        XCTAssertEqual(ArchivePages.reads.withLock { $0 }, ["start", "row-25", "row-25"])
        XCTAssertFalse(surface.isVisible)
    }

    private func withSidebar(windowOpen: Bool, filter: String = "", pages: [[String]] = [["welcome"]],
                             verify: (NSView, PoolStore, MainWindowModel) async throws -> Void) async throws {
        VaporFonts.register()
        let server = MissionTestProtocol.host
        server.reset()
        defer { server.reset() }
        let store = sidebarStore(windowOpen: windowOpen)
        defer { store.isMainWindowOpen = false }
        let model = MainWindowModel(defaults: nil)
        let grid = model.missionGrid
        let first = ["alerts", "billing", "calendar", "docs", "exports", "filters", "guides", "imports"]
        await grid.load(MissionGridScope(store)) { _, _ in try missionPage("studio", ids: first, next: "imports") }
        let key = try XCTUnwrap(grid.rows.first?.gridKey)
        model.selectMission(key)
        XCTAssertEqual(model.pane, .mission(key))
        model.filter = filter
        server.list([first] + pages)
        let menus = VaporOverlayCoordinator()
        let view = SessionGridView(store: store, model: model, overlayCoordinator: menus)
            .environment(menus).environment(\.accessibilityEnabled, true).background(VaporTheme.panelBg)
        let size = NSRect(x: 0, y: 0, width: 360, height: 390)
        let window = NSWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        defer { window.close() }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        window.contentView = host
        host.frame = size
        XCTAssertFalse(window.isVisible)
        host.layoutSubtreeIfNeeded()
        try await verify(host, store, model)
    }

    private func exerciseSidebar(host: NSView, store: PoolStore, model: MainWindowModel) async throws {
        let server = MissionTestProtocol.host
        let grid = model.missionGrid
        let first = grid.rows.map(\.id)
        let key = try XCTUnwrap(grid.rows.first?.gridKey)
        try await wait(in: host) { (self.viewport(in: host)?.documentView?.bounds.height ?? 0) > 650 }
        let scroll = try XCTUnwrap(viewport(in: host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        func end() {
            clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(server.seenCursors().isEmpty)
        if !store.isMainWindowOpen {
            end()
            _ = try SnapshotRenderer.element(in: host, text: "Show more Missions", inScroll: true)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(grid.rows.count, first.count)
            XCTAssertTrue(server.seenCursors().isEmpty)
            XCTAssertFalse(grid.busy || grid.failed)
            return
        }
        try snapshot("sidebar-start", in: host)
        let initialHeight = document.bounds.height
        server.failReads(503)
        end()
        try await wait(in: host) { grid.failed && !grid.busy }
        XCTAssertTrue(grid.failed)
        XCTAssertEqual(grid.rows.count, first.count)
        XCTAssertEqual(grid.more[Data("studio".utf8)], "imports")
        server.failReads(nil)
        try await wait(in: host) { document.bounds.height > initialHeight + 20 }
        XCTAssertTrue(server.seenCursors().isEmpty)
        end()
        try snapshot("sidebar-retry", in: host)
        let retry = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        try await wait(in: host) { grid.more.isEmpty && !grid.busy && document.bounds.height > initialHeight + 50 }
        XCTAssertEqual(server.seenCursors(), ["imports"])
        XCTAssertFalse(grid.failed)
        XCTAssertEqual(model.pane, .mission(key))
        XCTAssertEqual(Set(grid.rows.map(\.id)), Set(first + ["welcome"]))
        end()
        _ = try SnapshotRenderer.element(in: host, id: "vapor.grid.mission.studio.welcome", inScroll: true)
        try snapshot("sidebar-continued", in: host)
    }

    // spec[verify session.archive.list] spec[verify ui.surfaces.shared]
    func testScrollRetryAndReturnPreserveTheVisibleRowsAtBothWidths() async throws {
        VaporFonts.register()
        for width in [360, 760] {
            let source = HistoryPages()
            let view = VaporSessionHistoryView(hosts: [], hostID: "desk", requiresHost: true,
                                               load: { _, _, before in try await source.read(before) },
                                               close: { XCTFail("Unexpected dismissal") })
                .environment(\.accessibilityEnabled, true)
            let size = NSRect(x: 0, y: 0, width: width, height: 520)
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            let window = NSWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
            window.contentView = host
            host.frame = size
            defer { window.contentView = nil }
            XCTAssertFalse(window.isVisible)

            try await wait(in: host) { (self.viewport(in: host)?.documentView?.bounds.height ?? 0) > 800 }
            let scroll = try XCTUnwrap(viewport(in: host))
            let clip = scroll.contentView
            let document = try XCTUnwrap(scroll.documentView)
            let firstHeight = document.bounds.height
            func move(to y: CGFloat) {
                clip.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(clip)
                host.layoutSubtreeIfNeeded()
            }

            try await Task.sleep(for: .milliseconds(100))
            let initial = await source.requests
            XCTAssertEqual(initial, ["first"], "Mounting the whole document must not drain the host")
            _ = try SnapshotRenderer.element(in: host, text: "1. Check the invoice preview", inScroll: true)
            try snapshot("start-\(width)", in: host)

            let edge = firstHeight - clip.bounds.height - 45
            move(to: edge)
            try await wait(in: host) { document.bounds.height > firstHeight + 5 }
            XCTAssertEqual(clip.bounds.minY, edge, accuracy: 1)
            move(to: document.bounds.height - clip.bounds.height)
            let retry = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
            try await Task.sleep(for: .milliseconds(100))
            let failed = await source.requests
            XCTAssertEqual(failed, ["first", "row-20"], "Only the retry control should repeat the failed read")
            try snapshot("retry-\(width)", in: host)

            XCTAssertTrue(retry.accessibilityPerformPress?() == true)
            try await wait(in: host) { document.bounds.height > 1.5 * firstHeight }
            XCTAssertTrue(viewport(in: host) === scroll)
            XCTAssertGreaterThan(clip.bounds.minY, edge - 5)
            move(to: firstHeight - 100)
            let reading = clip.bounds.minY
            let row = try SnapshotRenderer.element(in: host, text: "21. Check the invoice preview", inScroll: true)
            try snapshot("continued-\(width)", in: host)
            XCTAssertTrue(row.accessibilityPerformPress?() == true)
            let back = try SnapshotRenderer.element(in: host, text: "Back to results", enabled: true)
            XCTAssertTrue(back.accessibilityPerformPress?() == true)
            _ = try SnapshotRenderer.element(in: host, text: "21. Check the invoice preview", inScroll: true)
            XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1)
            try snapshot("return-\(width)", in: host)

            move(to: document.bounds.height - clip.bounds.height)
            _ = try SnapshotRenderer.element(in: host, text: "40. Test the permission prompt", inScroll: true)
            move(to: 0)
            _ = try SnapshotRenderer.element(in: host, text: "1. Check the invoice preview", inScroll: true)
            let complete = await source.requests
            XCTAssertEqual(complete, ["first", "row-20", "row-20"])
        }
    }
}
