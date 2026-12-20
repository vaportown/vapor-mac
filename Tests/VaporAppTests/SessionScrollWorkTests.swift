// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

/// Both reader probes use the same 100 sessions, bound replies and eight linked paragraphs.
@MainActor
struct ReaderScrollFixture {
    let tasks: [TaskRecord]
    let replies: [SessionSummary]
    let store: PoolStore

    init(linkedReply: Bool = false) throws {
        tasks = (0..<100).map { Self.row($0, "Reading files") }
        replies = try Self.readerReplies(tasks[0], linked: linkedReply)
        store = SnapshotRenderer.makeStore(nowSecs: Self.now, tasks: tasks)
    }

    private static let now: UInt64 = 1_799_222_400
    static func row(_ index: Int, _ headline: String) -> TaskRecord {
        let prompt = "Compare the release with the previous build. Check the notes on the test phone and the desktop."
        return TaskRecord(id: "work-\(index)", prompt: prompt,
                          title: "Check package \(index)", provider: .codex, cwd: "/fixture", project: "studio",
                          rexSession: "test-\(index)", sessionId: "pane-\(index)", state: .working, headline: headline,
                          createdAtSecs: now - 600 - UInt64(index), updatedAtSecs: now - UInt64(index), hostId: "studio",
                          facets: index == 0 ? ["vapor.native_session": .object([
                              "provider": .string("codex"), "id": .string("11111111-1111-1111-1111-111111111111")
                          ])] : [:])
    }

    private static func readerReplies(_ task: TaskRecord, linked: Bool) throws -> [SessionSummary] {
        let features = DaemonFeatures(version: "fixture",
            features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task], features: features, local: true))
        let trail = try XCTUnwrap(request.tasks.first?.trailID)
        let session = try XCTUnwrap(task.sessionId)
        let chapter = (1...8).map { step in
            """
            Checked build \(step) against the previous release on the test phone.
            Opened https://example.invalid/build/\(step) and verified both controls.
            Recorded each difference and checked the saved record after the device came back online.
            """
        }.joined(separator: "\n\n")
        return try (100...131).map { turn in
            let text = linked ? "Passed step \(turn). https://example.invalid/status" : "The package passed step \(turn)."
            let row: [String: Any] = [
                "task_id": task.id, "session_id": session, "trail_session_id": trail, "source": "supplied_digests",
                "chapter": ["first_turn": 1, "last_turn": 99, "summary": chapter],
                "latest_turn": ["turn": 99, "exchange_id": "e99", "summary": "Completed."], "pending_from": 100,
                "reply_excerpt": ["turn": turn, "exchange_id": "e\(turn)", "summary": text]
            ]
            let data = try JSONSerialization.data(withJSONObject: ["host_id": request.hostID, "sessions": [row]])
            return try XCTUnwrap(request.read(data).first)
        }
    }
}

/// Opt in to compare CPU work in the menu, grid and reader. The window stays offscreen,
/// so these samples measure layout and submission, never display cadence.
@MainActor
final class SessionScrollWorkTests: XCTestCase {
    private final class Window: NSWindow {
        var wheel: NSEvent?
        override var currentEvent: NSEvent? { wheel ?? super.currentEvent }
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    private func find(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, let document = scroll.documentView,
           document.frame.height - scroll.contentView.bounds.height >= 72 { return scroll }
        for child in view.subviews {
            if let scroll = find(child) { return scroll }
        }
        return nil
    }

    /// Move the native clip while live activity arrives. The delay lets
    /// AppKit process changes between moves. Only CPU on the main thread
    /// counts toward these costs, independent of the display's refresh rate.
    /// Run with VAPOR_MENU_WORK=1 and filter to SessionScrollWorkTests/testOffscreenMenuWork.
    // spec[ref session.live.menu]
    func testOffscreenMenuWork() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAPOR_MENU_WORK"] == "1")
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen process") }
        VaporFonts.register()
        for linked in [false, true] {
            for live in [false, true] {
                try await measureMenu(linked: linked, live: live)
            }
        }
    }

    private func measureMenu(linked: Bool, live: Bool) async throws {
        let store = MenuScrollFixture.store(linked: linked, closed: 70)
        let sample = try XCTUnwrap(store.state.accounts.first)
        store.state.accounts = (0..<10).map { index in
            AccountRecord(id: "claude:sample-\(index)", label: "sample-\(index)@example.invalid", provider: .claude,
                          configDir: "/fixture/\(index)", readiness: .ready, usage: sample.usage,
                          activeSessions: 1, activeFrontierSessions: 0)
        }
        guard !store.allowConnections else { return XCTFail("Expected a synthetic menu") }
        let host = NSHostingView(rootView: SnapshotRenderer.makeRoot(store: store))
        host.sizingOptions = []
        host.frame = MenuScrollFixture.rect
        let window = Window(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(find(host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        let height = document.frame.height
        let steps = 120
        let delta = floor((height - clip.bounds.height - 12) / CGFloat(steps))
        XCTAssertGreaterThan(delta, 0)
        let task = try XCTUnwrap(store.state.tasks.first { $0.id == "fixture-3" })
        var costs: [Double] = []
        var edits = 0
        for i in 1...(2 * steps) {
            let next = ContinuousClock.now + .nanoseconds(Int64(1_000_000_000 / steps))
            let y = delta * CGFloat(min(i, steps * 2 - i))
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            if live, (i - 1).isMultiple(of: 6) {
                if (i - 1).isMultiple(of: steps) { store.nowSecs += 1 }
                let changed = TaskRecord(
                    id: task.id, prompt: task.prompt, title: task.title, provider: task.provider,
                    cwd: task.cwd, project: task.project, rexSession: task.rexSession, state: task.state,
                    headline: edits.isMultiple(of: 2) ? "Running tests" : "Reading files",
                    createdAtSecs: task.createdAtSecs, updatedAtSecs: store.nowSecs, attention: task.attention
                )
                _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(changed), nowSecs: store.nowSecs)
                if store.state.tasks.contains(changed) { edits += 1 }
            }
            try await Task.sleep(until: next, clock: .continuous)
            costs.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000)
            XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
            XCTAssertEqual(document.frame.height, height, accuracy: 0.5)
        }
        XCTAssertEqual(edits, live ? 40 : 0)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(MenuScrollFixture.linkCount(in: host), linked ? 10 + TaskPresentation.recentLimit : 0)
        let sorted = costs.sorted()
        print("MenuWork links=\(linked) edits=\(edits) moves=\(costs.count) delta=\(delta)",
              String(format: "mainThreadMs=%.2f p95Ms=%.2f", costs.reduce(0, +), sorted[sorted.count * 95 / 100 - 1]))
    }

    // spec[ref session.grid.layout]
    func testOffscreenScrollWork() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAPOR_GRID_WORK"] == "1")
        _ = NSApplication.shared
        VaporFonts.register()
        for _ in 0..<3 {
            try await measureGrid(.compact, width: 763, linked: true)
            try await measureGrid(.overview, width: 940, linked: false)
        }
    }

    private func measureGrid(_ density: GridDensity, width: CGFloat, linked: Bool) async throws {
        let now: UInt64 = 1_799_222_400
        let live = ProcessInfo.processInfo.environment["VAPOR_GRID_LIVE"] == "1"
        let events = ProcessInfo.processInfo.environment["VAPOR_GRID_EVENTS"] == "1"
        let wholeWindow = ProcessInfo.processInfo.environment["VAPOR_GRID_WINDOW"] == "1"
        func sample(_ index: Int, _ tick: Int) -> TaskRecord {
            let title = linked && index % 3 == 1 ? "Please assess https://github.com/example/sample/pull/\(index)"
                : "Fit track labels on smaller screens \(index)"
            return TaskRecord(id: "sample-\(index)", prompt: title, title: "", provider: .codex, cwd: "/demo",
                              project: "studio", rexSession: "sample-\(index)", state: .working, headline: tick == 0 ? "" : "Reading file \(tick)",
                              createdAtSecs: now - UInt64(index), updatedAtSecs: now - UInt64(index) + UInt64(tick / 8))
        }
        let rows = Int(ProcessInfo.processInfo.environment["VAPOR_GRID_ROWS"] ?? "158") ?? 158
        guard rows == 100 || rows == 158 else { return XCTFail("Use 100 or 158 rows") }
        guard !events || rows <= PoolState.maxTrackedTasks else { return XCTFail("Events require a tracked list") }
        let tasks = (0..<rows).map { sample($0, 0) }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        XCTAssertFalse(store.allowConnections)
        store.marks.noteProjects(in: store.state.filteredTasks)
        let model = MainWindowModel(defaults: nil)
        model.chooseDensity(density)
        let menus = VaporOverlayCoordinator()
        let root: AnyView
        if wholeWindow {
            model.syncSelection(store)
            store.isMainWindowOpen = true
            root = AnyView(MainWindowView(store: store, model: model, overlayCoordinator: menus,
                                          canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {}))
        } else {
            root = AnyView(SessionGridView(store: store, model: model, overlayCoordinator: menus))
        }
        let opening = clock()
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: width, height: wholeWindow ? 560 : 440)
        let window = Window(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { store.isMainWindowOpen = false; window.close() }
        func update() async {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            CATransaction.flush()
        }
        for _ in 0..<8 { await update() }
        let openingCPU = Double(clock() - opening) * 1000 / Double(CLOCKS_PER_SEC)
        let scroll = try XCTUnwrap(find(host))
        let clip = scroll.contentView
        let limit = try XCTUnwrap(scroll.documentView).frame.height - clip.bounds.height
        let delta = min(density == .overview ? 9 : 12, Int(limit / 72))
        XCTAssertGreaterThan(delta, 0)
        XCTAssertGreaterThanOrEqual(limit, CGFloat(72 * delta))
        #if DEBUG
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
        #endif
        var times: [Double] = []
        var mutation: [Double] = []
        var cpu: [Double] = []
        let index = Int(ProcessInfo.processInfo.environment["VAPOR_GRID_INDEX"] ?? "12") ?? 12
        guard tasks.indices.contains(index) else { return XCTFail("Invalid sample index") }
        var retained = 0
        var replacedOnDisplay = 0
        XCTAssertNotNil(store.sessionArrangement)
        for step in 1...72 {
            let tick = clock()
            let start = CACurrentMediaTime()
            if live {
                let arranged = store.sessionArrangement
                let changed = sample(index, step)
                if events {
                    _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(changed), nowSecs: now + UInt64(step))
                } else {
                    store.state.tasks[index] = changed
                }
                if arranged != nil && arranged === store.sessionArrangement { retained += 1 }
            }
            let edit = (CACurrentMediaTime() - start) * 1000
            let document = store.sessionArrangement
            clip.scroll(to: CGPoint(x: 0, y: CGFloat(step * delta)))
            scroll.reflectScrolledClipView(clip)
            await update()
            if document !== store.sessionArrangement { replacedOnDisplay += 1 }
            let ms = (CACurrentMediaTime() - start) * 1_000
            if step > 8 {
                times.append(ms)
                mutation.append(edit)
                cpu.append(Double(clock() - tick) * 1000 / Double(CLOCKS_PER_SEC))
            }
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(replacedOnDisplay, 0)
        XCTAssertNil(store.refreshTasksTask)
        XCTAssertEqual(store.state.tasks.count, rows)
        XCTAssertEqual(store.nowSecs, now)
        XCTAssertEqual(clip.bounds.minY, CGFloat(72 * delta), accuracy: 1)
        if live {
            let changed = store.state.tasks.first { $0.id == tasks[index].id }
            XCTAssertEqual(changed?.headline, "Reading file 72")
            XCTAssertEqual(retained, 72)
        }
        mutation.sort()
        cpu.sort()
        times.sort()
        let label = "GridWork rows=\(rows) live=\(live) events=\(events) window=\(wholeWindow) retained=\(retained) \(density.rawValue) columns=\(model.gridColumns)"
        print(label, "index=\(index)", String(format: "edit50=%.2f edit95=%.2f cpu50=%.2f cpu95=%.2f openCPU=%.2f",
                                              mutation[31], mutation[60], cpu[31], cpu[60], openingCPU))
        print(label, String(format: "p50=%.2f p95=%.2f max=%.2f ms", times[31], times[60], times[63]))
        #if DEBUG
        print(label, "bodies=\(measurement.cellBodies) composer=\(measurement.composerBodies) controls=\(measurement.mapControlsBodies) harness=\(measurement.harnessStatusBodies) placements=\(measurement.placements) rebinds=\(measurement.rebinds) frames=\(measurement.mappedFrames)")
        #endif
    }

    #if DEBUG
    /// Run with VAPOR_READER_WORK=1 and filter to SessionScrollWorkTests/testOffscreenReaderWork.
    /// Compare the same 240 movements with no change, a headline in each location, and new replies.
    /// High distant edit cost or unrelated cell bodies suggest a broad invalidation. Compare the
    /// selected and neighboring rows to see the additional cost of changing the open session.
    /// Set VAPOR_READER_ACCESSIBILITY=1 to keep every card available to assistive navigation.
    /// Full Keyboard Access, VoiceOver and Switch Control can also keep distant cards mounted.
    /// Probe the real hit target before moving the clip directly. No event is posted.
    /// Flush time ends when Core Animation returns to the app. Only the display runner can measure
    /// the next frame on screen. There is no frame-rate assertion in this hidden window.
    // spec[ref session.timeline.chapter-reader] spec[ref session.grid.scale]
    func testOffscreenReaderWork() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAPOR_READER_WORK"] == "1")
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen process") }
        VaporFonts.register()
        for change in ReaderChange.allCases { try await measureReader(change) }
    }

    private enum ReaderChange: CaseIterable { case none, selected, neighbor, distant, reply }

    private func measureReader(_ change: ReaderChange) async throws {
        let fixture = try ReaderScrollFixture()
        let tasks = fixture.tasks, replies = fixture.replies, store = fixture.store
        guard !store.allowConnections else { return XCTFail("Expected a synthetic reader") }
        store.summaries.installFixture([replies[0]], store: store)
        let initial = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = initial
        defer { SessionGridMeasurement.active = previous }
        let root = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
            model.density = .standard
            model.select(tasks[0].hostIdentity, store: store)
            model.openPanelNow()
        }
        let accessible = ProcessInfo.processInfo.environment["VAPOR_READER_ACCESSIBILITY"] == "1"
        let host = NSHostingView(rootView: root.environment(\.accessibilityEnabled, accessible))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 1_240, height: 612)
        let window = Window(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle(_ count: Int) async {
            for _ in 0..<count {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
            host.displayIfNeeded()
        }
        await settle(16)
        try await Task.sleep(for: .milliseconds(300))
        await settle(16)
        func panels(_ view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView, let page = scroll.documentView,
               page.frame.height - scroll.contentView.bounds.height > 160 { return [scroll] }
            return view.subviews.flatMap(panels)
        }
        let views = panels(host).sorted { $0.convert($0.bounds, to: host).midX < $1.convert($1.bounds, to: host).midX }
        guard views.count == 2 else { return XCTFail("Expected a grid and a reader") }
        let grid = views[0].contentView.bounds
        let scroll = views[1]
        let clip = scroll.contentView
        let page = try XCTUnwrap(scroll.documentView)
        let frames = try tasks.map { try XCTUnwrap(initial.summaryFrames[$0.hostIdentity]) }
        XCTAssertTrue(frames[0].intersects(grid))
        let neighbor = try XCTUnwrap(frames.indices.dropFirst().first { grid.contains(frames[$0]) })
        // The band keeps some cards at the far end for a return trip.
        // Probe a row deep in the middle, away from both buffers.
        let gridHeight = try XCTUnwrap(views[0].documentView).frame.height
        let distant = try XCTUnwrap(frames.indices.first { frames[$0].minY > gridHeight / 2 })
        XCTAssertGreaterThan(frames[distant].minY, grid.maxY + grid.height)
        XCTAssertLessThan(frames[distant].maxY, gridHeight - grid.height)
        let target = change == .neighbor ? neighbor : change == .distant ? distant : 0
        XCTAssertEqual(MenuScrollFixture.linkCount(in: page), 8)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(store.summaries.summary(tasks[0])?.replyExcerpt, replies[0].replyExcerpt)

        let input = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -20, wheel2: 0, wheel3: 0))
        let wheel = try XCTUnwrap(NSEvent(cgEvent: input))
        let point = clip.convert(NSPoint(x: clip.bounds.midX, y: clip.bounds.midY), to: host.superview)
        var hitCPU: Double = 0
        var direct = 0
        let notices = NotificationCenter.default
        notices.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        let measurement = SessionGridMeasurement()
        measurement.lastEdited = tasks[target].hostIdentity
        let clock = { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        var cpu: [Double] = [], edit: [Double] = [], toFlush: [Double] = [], flush: [Double] = []
        var edits = 0
        var height = page.frame.height
        var lastY = clip.bounds.minY
        for step in -12..<240 {
            if step < 0 { height = page.frame.height }
            if step == 0 {
                lastY = clip.bounds.minY
                XCTAssertGreaterThan(height - clip.bounds.height, 260)
                SessionGridMeasurement.active = measurement
            }
            let changing = change != .none && step.isMultiple(of: 8)
            let y = max(0, height - clip.bounds.height - 260) + CGFloat(20 * abs((step + 12) % 24 - 12))
            let next = ContinuousClock.now + .nanoseconds(8_333_333)
            let start = CACurrentMediaTime()
            window.wheel = wheel
            let tick = clock()
            let receiver = host.hitTest(point)
            let hit = clock() - tick
            window.wheel = nil
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            if changing {
                if step >= 0 { edits += 1 }
                if change == .reply {
                    store.summaries.installFixture([replies[edits + 1]], store: store)
                } else {
                    store.state.tasks[target] = ReaderScrollFixture.row(target, edits.isMultiple(of: 2) ? "Editing files" : "Reading files")
                }
            }
            await settle(4)
            let commit = CACurrentMediaTime()
            CATransaction.flush()
            let end = CACurrentMediaTime()
            let elapsed = Double(clock() - tick) / 1_000_000
            if step >= 0 {
                XCTAssertTrue(receiver === clip || receiver?.isDescendant(of: clip) == true)
                if receiver === clip { direct += 1 }
                hitCPU += Double(hit) / 1_000_000
                cpu.append(elapsed)
                toFlush.append((end - start) * 1_000)
                flush.append((end - commit) * 1_000)
                if changing { edit.append(elapsed) }
                XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
                XCTAssertEqual(page.frame.height, height, accuracy: 0.5)
                XCTAssertEqual(abs(clip.bounds.minY - lastY), 20, accuracy: 0.5)
                lastY = y
                if changing && change == .reply {
                    XCTAssertEqual(store.summaries.summary(tasks[0])?.replyExcerpt, replies[edits + 1].replyExcerpt)
                } else if changing {
                    XCTAssertEqual(store.state.tasks[target].headline, edits.isMultiple(of: 2) ? "Editing files" : "Reading files")
                }
            }
            try await Task.sleep(until: next, clock: .continuous)
        }
        let released = clock()
        notices.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        await settle(8)
        CATransaction.flush()
        let releaseCPU = Double(clock() - released) / 1_000_000
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(views[0].contentView.bounds, grid)
        XCTAssertEqual(clip.bounds.minY, lastY, accuracy: 0.5)
        XCTAssertEqual(page.frame.height, height, accuracy: 0.5)
        XCTAssertEqual(MenuScrollFixture.linkCount(in: page), 8)
        XCTAssertEqual(edits, change == .none ? 0 : 30)
        XCTAssertEqual(measurement.cellBodies, measurement.lastEditedBodies)
        XCTAssertEqual(measurement.composerBodies, 0)
        XCTAssertEqual(measurement.rebinds, 0)
        XCTAssertEqual(measurement.mappedFrames, 0)
        func p95(_ values: [Double]) -> Double {
            values.isEmpty ? 0 : values.sorted()[Int(ceil(0.95 * Double(values.count))) - 1]
        }
        print("ReaderWork change=\(change) index=\(target) edits=\(edits) moves=\(cpu.count)",
              String(format: "mainThreadMs=%.2f p95Ms=%.2f edit95Ms=%.2f releaseMs=%.2f toFlush95Ms=%.2f flush95Ms=%.3f",
                     cpu.reduce(0, +), p95(cpu), p95(edit), releaseCPU, p95(toFlush), p95(flush)),
              String(format: "hitMs=%.2f", hitCPU), "direct=\(direct)",
              "accessible=\(accessible) keyboard=\(NSApplication.shared.isFullKeyboardAccessEnabled)",
              "bodies=\(measurement.cellBodies) edited=\(measurement.lastEditedBodies) composer=\(measurement.composerBodies)",
              "rebinds=\(measurement.rebinds) frames=\(measurement.mappedFrames)")
    }
    #endif
}
