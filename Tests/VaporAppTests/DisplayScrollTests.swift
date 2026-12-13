// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp

private struct ScrollCadence {
    let hz: Int

    init?(maximum: Int) {
        guard maximum > 0 else { return nil }
        hz = min(maximum, 120)
    }

    var framesPerPass: Int { 2 * hz }
    var step: CGFloat { 960 / CGFloat(hz) }
    var lateThresholdMs: Double { 1500 / Double(hz) }

    func stats(_ samples: [Double]) -> [String: Any] {
        let sorted = samples.sorted()
        func percentile(_ q: Double) -> Double {
            sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * q)]
        }
        return [
            "callbackIntervals": samples.count,
            "medianCallbackMs": percentile(0.5),
            "p95CallbackMs": percentile(0.95),
            "p99CallbackMs": percentile(0.99),
            "intervalsOverOneAndHalfFrames": samples.filter { $0 > lateThresholdMs }.count,
        ]
    }
}

@MainActor
final class DisplayScrollTests: XCTestCase {
    func testScrollSamplingAdaptsToTheDisplayAndKeepsTheSameTravel() throws {
        XCTAssertNil(ScrollCadence(maximum: 0))
        for hz in [60, 90, 120, 144] {
            let cadence = try XCTUnwrap(ScrollCadence(maximum: hz))
            XCTAssertEqual(cadence.hz, min(hz, 120))
            XCTAssertEqual(cadence.framesPerPass, 2 * cadence.hz)
            XCTAssertEqual(CGFloat(cadence.framesPerPass) * cadence.step, 1920, accuracy: 0.01)
            XCTAssertEqual(cadence.lateThresholdMs, 1500 / Double(cadence.hz), accuracy: 0.001)
            let frame = 1000 / Double(cadence.hz)
            let sample = cadence.stats([frame, frame * 2, frame])
            XCTAssertEqual(sample["intervalsOverOneAndHalfFrames"] as? Int, 1)
            XCTAssertEqual(cadence.stats([])["callbackIntervals"] as? Int, 0)
        }
    }

    func testVisibleSessionListAtDisplayRate() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VAPOR_SCROLL_RECEIPT"] else { throw XCTSkip("Opt-in visible display measurement") }
        let output = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let app = NSApplication.shared
        let display = NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }
        guard let display, let cadence = ScrollCadence(maximum: display.maximumFramesPerSecond) else {
            let receipt: [String: Any] = ["eligible": false, "maximumDisplayHz": display?.maximumFramesPerSecond ?? 0]
            try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output)
            throw XCTSkip("The scheduled display did not report a refresh rate")
        }

        let originalPolicy = app.activationPolicy()
        _ = app.setActivationPolicy(.regular)
        app.finishLaunching()
        defer { _ = app.setActivationPolicy(originalPolicy) }
        // Command-line XCTest drives a CF run loop. Deliver AppKit's window-server
        // events just as NSApplication.run does in the shipping app.
        func deliverAppEvents() {
            while let event = app.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            app.updateWindows()
        }
        let now: UInt64 = 1_765_000_600
        func task(_ index: Int, headline: String) -> TaskRecord {
            TaskRecord(id: "fixture-\(index)", prompt: "Build the fixture project", title: "Verify session \(index)",
                       provider: index.isMultiple(of: 2) ? .codex : .claude, cwd: "/tmp/vapor-fixture", project: "vapor", rexSession: "fixture",
                       state: .working, headline: headline, createdAtSecs: now - 1200, updatedAtSecs: now - UInt64(index))
        }
        let tasks = (0..<100).map { task($0, headline: "Compiling the selected workspace") }
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: tasks)
        let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 780),
                              styleMask: [.titled], backing: .buffered, defer: false, screen: display)
        window.isReleasedWhenClosed = false
        window.title = "Vapor scroll measurement"
        defer { window.close() }
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: display.visibleFrame.midX - 195, y: display.visibleFrame.midY - 390))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.level = .floating
        app.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let visibilityDeadline = ContinuousClock.now + .seconds(3)
        while !window.occlusionState.contains(.visible), ContinuousClock.now < visibilityDeadline {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(window.occlusionState.contains(.visible), "The scheduled test window must be onscreen before measurement")

        func scrollViews(in view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: host).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        XCTAssertTrue(scroll.contentView.wantsLayer)
        let probe = ScrollDisplayProbe(scroll: scroll, cadence: cadence) { fraction, tick in
            let index = min(tasks.count - 1, max(0, Int(fraction * CGFloat(tasks.count))))
            store.state.tasks[index] = task(index, headline: "Checking workspace file \(tick)")
        }
        let link = host.displayLink(target: probe, selector: #selector(ScrollDisplayProbe.tick))
        let hz = Float(cadence.hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let start = ContinuousClock.now
        while probe.intervals.count < 2 * cadence.framesPerPass, ContinuousClock.now - start < .seconds(16) {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(25))
        }
        link.invalidate()
        let samples = probe.intervals
        var receipt = cadence.stats(samples)
        receipt["eligible"] = true
        receipt["maximumDisplayHz"] = display.maximumFramesPerSecond
        receipt["requestedHz"] = cadence.hz
        receipt["measuredIntervalsMs"] = samples
        receipt["intervalsOver12_5ms"] = samples.filter { $0 > 12.5 }.count
        receipt["lateThresholdMs"] = cadence.lateThresholdMs
        receipt["scrollPointsTraversed"] = probe.distance
        receipt["visibleThroughout"] = probe.visible
        receipt["rows"] = tasks.count
        receipt["headlineUpdates"] = probe.updates
        receipt["steady"] = cadence.stats(Array(samples.prefix(cadence.framesPerPass)))
        receipt["updating"] = cadence.stats(Array(samples.dropFirst(cadence.framesPerPass)))
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        XCTAssertEqual(samples.count, 2 * cadence.framesPerPass)
        XCTAssertGreaterThan(probe.updates, 0)
        XCTAssertTrue(probe.visible)
        XCTAssertGreaterThan(probe.distance, 1000)
    }
}

@MainActor
private final class ScrollDisplayProbe: NSObject {
    let scroll: NSScrollView
    var intervals: [Double] = []
    var distance: CGFloat = 0
    var visible = true
    private var last: CFTimeInterval?
    private var frames = 0

    private let cadence: ScrollCadence
    private let changeHeadline: (CGFloat, Int) -> Void
    private(set) var updates = 0

    init(scroll: NSScrollView, cadence: ScrollCadence, changeHeadline: @escaping (CGFloat, Int) -> Void) {
        self.scroll = scroll
        self.cadence = cadence
        self.changeHeadline = changeHeadline
    }

    @objc func tick(_ link: CADisplayLink) {
        // The run loop can deliver another callback before the driver wakes.
        // Keep both samples the same length, excluding stationary ticks.
        guard intervals.count < 2 * cadence.framesPerPass else { return }
        let now = CACurrentMediaTime()
        if frames > 12, let last { intervals.append((now - last) * 1_000) }
        last = now
        frames += 1
        let clip = scroll.contentView
        let old = clip.bounds.origin.y
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        // Scroll down, then back up through the same rows with live updates.
        // A change made in this callback affects the next measured interval.
        let remaining = 2 * cadence.framesPerPass - intervals.count
        let position = max(0, min(remaining, intervals.count))
        let destination = min(maxY, CGFloat(position) * cadence.step)
        if remaining > 0, remaining <= cadence.framesPerPass,
           (cadence.framesPerPass - remaining).isMultiple(of: max(1, cadence.hz / 8)) {
            updates += 1
            changeHeadline((destination + clip.bounds.height / 2) / max(1, maxY + clip.bounds.height), updates)
        }
        clip.scroll(to: CGPoint(x: 0, y: destination))
        scroll.reflectScrolledClipView(clip)
        distance += abs(clip.bounds.origin.y - old)
        visible = visible && scroll.window?.occlusionState.contains(.visible) == true
    }
}
