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
