// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

/// Opt in to compare CPU work in the real grid. The window stays offscreen,
/// so these samples measure layout and submission, never display cadence.
@MainActor
final class SessionScrollWorkTests: XCTestCase {
    private final class Window: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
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
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.frame.height - scroll.contentView.bounds.height >= 72 { return scroll }
            for child in view.subviews {
                if let scroll = find(child) { return scroll }
            }
            return nil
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
}
