// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionDetailProjectionTests: XCTestCase {
    private let now: UInt64 = 1_765_000_600

    private func row(_ id: String, host: String? = nil, question: Bool = false, activity: String = "Reading files") -> TaskRecord {
        TaskRecord(id: id, prompt: "Build the project", title: "Build \(id)", provider: .codex,
                   cwd: "/fixture", project: "vapor", rexSession: "", sessionId: "wrapper-\(id)", pid: 1024,
                   state: question ? .waiting : .working, headline: question ? "Which target?" : activity,
                   createdAtSecs: 100, updatedAtSecs: question ? 201 : 200, hostId: host,
                   attention: question ? TaskAttention(kind: .question, message: "Which target?", sinceSecs: 201) : nil)
    }

    // spec[verify session.activity.tools-summarized] spec[verify session.live.freshness]
    func testRecentToolsRequireAVisibleRowOnTheSameOnlineMac() {
        let task = row("build", host: "a")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [task],
            mode: .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture"))
        let host = HostSummary(hostId: "a", name: "Studio", online: true, lastSeenSecs: now, projectCount: 1, activeTasks: 1)
        func sample(_ visible: Bool) -> PublicSessionActivity.Sample? {
            store.liveToolSample(task, display: store.display(task), visible: visible)
        }
        store.state.hosts = [host]
        XCTAssertNotNil(sample(true))
        XCTAssertNil(sample(false))
        store.state.hosts = [host, host]
        XCTAssertNil(sample(true))
        store.state.hosts = [HostSummary(hostId: "a", name: "Studio", online: false, lastSeenSecs: now, projectCount: 1, activeTasks: 1)]
        XCTAssertNil(sample(true))
        store.state.hosts = [host]
        store.state.connection = .disconnected
        XCTAssertNil(sample(true))
    }

    func testClosingAndReopeningOneSurfaceRetiresOnlyItsOwnToolHistory() {
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [])
        store.state.connection = .disconnected
        let original = store.connectionGeneration
        store.isMainWindowOpen = true
        store.isPopoverOpen = true
        let menu = store.menuToolVisit
        let window = store.windowToolVisit
        store.isPopoverOpen = false
        store.isPopoverOpen = true
        XCTAssertNotEqual(store.menuToolVisit, menu)
        XCTAssertEqual(store.windowToolVisit, window)
        let reopened = store.menuToolVisit
        store.isMainWindowOpen = false
        XCTAssertNotEqual(store.windowToolVisit, window)
        XCTAssertEqual(store.menuToolVisit, reopened)
        XCTAssertEqual(store.connectionGeneration, original)
        store.isPopoverOpen = false
    }

    // spec[ref session.timeline.chapter-reader] spec[ref session.grid.scale]
    func testReplyChangesReachTheSelectedRowWithoutInvalidatingTheScrollDocument() throws {
        let fixture = try ReaderScrollFixture(linkedReply: true)
        let task = fixture.tasks[0], store = fixture.store
        let model = MainWindowModel(defaults: nil)
        model.select(task.hostIdentity, store: store)
        model.openPanelNow()
        let detail = SessionDetailView(task: task, store: store, model: model)
        let reading = VaporReadingPosition()
        nonisolated(unsafe) var replies = 0
        for (index, rows) in [[fixture.replies[0]], [fixture.replies[1]], []].enumerated() {
            nonisolated(unsafe) var documents = 0
            withObservationTracking { _ = detail.document(reading).content() } onChange: { documents += 1 }
            withObservationTracking { _ = store.summaries.summary(task) } onChange: { replies += 1 }
            store.summaries.installFixture(rows, store: store)
            XCTAssertEqual(documents, 0)
            XCTAssertEqual(replies, index + 1)
            XCTAssertEqual(store.summaries.summary(task)?.replyExcerpt, rows.first?.replyExcerpt)
        }
        nonisolated(unsafe) var access = 0
        withObservationTracking { _ = detail.document(reading).content() } onChange: { access += 1 }
        store.state.connection = .disconnected
        XCTAssertEqual(access, 1)
    }

    // spec[ref session.timeline.chapter-reader] spec[ref summary.final.fallback]
    func testMountedIdleReportFollowsTheLatestReplyAndItsWithdrawal() async throws {
        let app = NSApplication.shared
        let original = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(original) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden reader") }
        VaporFonts.register()
        let fixture = try ReaderScrollFixture(linkedReply: true)
        let base = fixture.tasks[0]
        let first = fixture.replies[0], next = fixture.replies[1]
        let report = try XCTUnwrap(first.replyExcerpt)
        let task = TaskRecord(id: base.id, prompt: base.prompt, title: base.title, provider: base.provider,
                              cwd: base.cwd, project: base.project, rexSession: base.rexSession, sessionId: base.sessionId,
                              state: .idle, headline: report, createdAtSecs: base.createdAtSecs, updatedAtSecs: base.updatedAtSecs,
                              hostId: base.hostId, facets: base.facets)
        XCTAssertEqual(TaskPresentation.statusText(task), report)
        XCTAssertTrue(first.matches(task))
        let store = SnapshotRenderer.makeStore(nowSecs: base.updatedAtSecs + 10, tasks: [task])
        let model = MainWindowModel(defaults: nil)
        model.select(task.hostIdentity, store: store)
        model.openPanelNow()
        let root = SessionDetailView(task: task, store: store, model: model)
            .environment(VaporOverlayCoordinator())
        let host = NSHostingView(rootView: root)
        let frame = NSRect(x: 0, y: 0, width: 360, height: 490)
        host.sizingOptions = []
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host

        func paragraphs(in view: NSView) -> [String] {
            if let text = view as? NSTextView { return [text.string] }
            return view.subviews.flatMap(paragraphs)
        }
        func expect(chapter: Bool, second: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            let expected = (1, second ? 1 : 0, chapter ? 8 : 0)
            var counts = (0, 0, 0)
            var passes = 0, settled = 0
            // Give withdrawal and suppression a chance to revoke the previous layout.
            repeat {
                try await Task.sleep(for: .milliseconds(6))
                host.layoutSubtreeIfNeeded()
                let values = paragraphs(in: host)
                func count(_ text: String) -> Int { values.filter { $0.contains(text) }.count }
                counts = (count("Passed step 100."), count("Passed step 101."), count("Checked build"))
                passes += 1
                settled = counts == expected ? settled + 1 : 0
            } while (passes < 10 || settled < 2) && ContinuousClock.now < deadline
            XCTAssertGreaterThanOrEqual(settled, 2, file: file, line: line)
            XCTAssertEqual(counts.0, expected.0, file: file, line: line)
            XCTAssertEqual(counts.1, expected.1, file: file, line: line)
            XCTAssertEqual(counts.2, expected.2, file: file, line: line)
            XCTAssertFalse(window.isVisible, file: file, line: line)
        }
        try await expect(chapter: false, second: false)
        store.summaries.installFixture([first], store: store)
        try await expect(chapter: true, second: false)
        store.summaries.installFixture([next], store: store)
        try await expect(chapter: true, second: true)
        store.summaries.update(local: false, features: nil, state: store.state, force: true)
        try await expect(chapter: false, second: false)
        store.summaries.installFixture([first], store: store)
        try await expect(chapter: true, second: false)
    }

    // spec[verify session.grid.scale]
    func testDetailDocumentIgnoresActivityOnAnotherMacAndTracksAccess() {
        let first = row("build", host: "a")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, row("build", host: "b")])
        let model = MainWindowModel(defaults: nil)
        model.select(first.hostIdentity)
        _ = model.gridDocument(store)
        let detail = SessionDetailView(task: first, store: store, model: model)
        let reading = VaporReadingPosition()
        nonisolated(unsafe) var changes = 0
        withObservationTracking { _ = detail.document(reading).content() } onChange: { changes += 1 }
        store.state.tasks[1] = row("build", host: "b", question: true)
        XCTAssertEqual(changes, 0)
        store.state.selectedHostId = "b"
        XCTAssertEqual(changes, 1)
        XCTAssertNil(model.panelTask(store))

        store.state.selectedHostId = nil
        withObservationTracking { _ = detail.document(reading).content() } onChange: { changes += 1 }
        store.state.subscriptionRequired = true
        XCTAssertEqual(changes, 2)
        store.state.subscriptionRequired = false
        withObservationTracking { _ = detail.document(reading).content() } onChange: { changes += 1 }
        store.state.connection = .disconnected
        XCTAssertEqual(changes, 3)
    }

    // spec[verify ui.navigation.compact-detail]
    func testSelectedQuestionReachesTheOpenDetailAndDisconnectShowsRecovery() throws {
        _ = NSApplication.shared
        let first = row("first")
        for size in [MainWindowMetrics.compactPreviewSize, CGSize(width: 1_378, height: 934)] {
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, row("other")])
            let root = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
                model.select(first.hostIdentity, store: store, pushCompactDetail: true)
            }
            let host = NSHostingView(rootView: root.environment(\.accessibilityEnabled, true))
            let rect = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            host.sizingOptions = []
            host.frame = rect
            window.contentView = host
            _ = try SnapshotRenderer.element(in: host, id: "vapor.main.detail.copyPrompt")
            _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(row("other", activity: "Running tests")), nowSecs: now)
            _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(row("first", question: true)), nowSecs: now)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.main.detail.attention", inScroll: true)
            store.state.connection = .disconnected
            _ = try SnapshotRenderer.element(in: host, text: store.usesManagedHostEndpoint ? "Start Daemon" : "Reconnect")
            XCTAssertFalse(window.isVisible)
        }
    }
}
