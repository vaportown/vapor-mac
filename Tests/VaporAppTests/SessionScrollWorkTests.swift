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
        let tasks = (0..<158).map { index in
            let title = linked && index % 3 == 1 ? "Please assess https://github.com/example/sample/pull/\(index)"
                : "Fit track labels on smaller screens \(index)"
            return TaskRecord(id: "sample-\(index)", prompt: title, title: "", provider: .codex, cwd: "/demo",
                              project: "studio", rexSession: "sample-\(index)", state: .working, headline: "",
                              createdAtSecs: now - UInt64(index), updatedAtSecs: now - UInt64(index))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        XCTAssertFalse(store.allowConnections)
        let model = MainWindowModel(defaults: nil)
        model.chooseDensity(density)
        let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
        let host = NSHostingView(rootView: grid)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: width, height: 440)
        let window = Window(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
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
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = find(child) { return scroll }
            }
            return nil
        }
        for _ in 0..<8 { await update() }
        let scroll = try XCTUnwrap(find(host))
        let clip = scroll.contentView
        let limit = try XCTUnwrap(scroll.documentView).frame.height - clip.bounds.height
        let delta = density == .overview ? 9 : 12
        XCTAssertGreaterThanOrEqual(limit, CGFloat(72 * delta))
        #if DEBUG
        let measurement = SessionGridMeasurement()
        let previous = SessionGridMeasurement.active
        SessionGridMeasurement.active = measurement
        defer { SessionGridMeasurement.active = previous }
        #endif
        var times: [Double] = []
        for step in 1...72 {
            let start = CACurrentMediaTime()
            clip.scroll(to: CGPoint(x: 0, y: CGFloat(step * delta)))
            scroll.reflectScrolledClipView(clip)
            await update()
            let ms = (CACurrentMediaTime() - start) * 1_000
            if step > 8 { times.append(ms) }
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(clip.bounds.minY, CGFloat(72 * delta), accuracy: 1)
        times.sort()
        let label = "GridWork \(density.rawValue) columns=\(model.gridColumns)"
        print(label, String(format: "p50=%.2f p95=%.2f max=%.2f ms", times[31], times[60], times[63]))
        #if DEBUG
        print(label, "bodies=\(measurement.cellBodies) rebinds=\(measurement.rebinds) frames=\(measurement.mappedFrames)")
        #endif
    }
}
