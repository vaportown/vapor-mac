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

    static let headlineUpdates = 16
    var framesPerPass: Int { max(2 * hz, Self.headlineUpdates) }
    var total: Int { 3 * framesPerPass }
    var step: CGFloat { 1_920 / CGFloat(framesPerPass) }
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

/// Advance after timing the previous move. Both downward passes visit the same
/// positions, with an unmodified return trip between them.
private struct ScrollRun {
    let cadence: ScrollCadence
    private var last: CFTimeInterval?
    private(set) var intervals: [Double] = []

    init(cadence: ScrollCadence) { self.cadence = cadence }

    mutating func advance(at time: CFTimeInterval) -> (y: CGFloat, update: Bool)? {
        guard intervals.count < cadence.total else { return nil }
        if let last { intervals.append((time - last) * 1_000) }
        guard intervals.count < cadence.total else { return nil }
        last = time
        let n = cadence.framesPerPass
        let pass = intervals.count / n
        let step = intervals.count % n + 1
        let position = pass == 1 ? n - step : step
        // Distribute the remainder across frames when the rate isn't a multiple of eight.
        let updates = ScrollCadence.headlineUpdates
        let change = pass == 2 && step * updates / n != (step - 1) * updates / n
        return (CGFloat(position) * cadence.step, change)
    }
}

/// The compact list has one fixed-height column. The remaining document
/// height bounds the header and footer together. Require the entire row to
/// fit for either extreme, without walking the accessibility tree mid-scroll.
private func visibleRow(in clip: CGRect, documentHeight: CGFloat, count: Int) -> Int? {
    let height = CGFloat(GridDensity.list.cellHeight)
    let gap = CGFloat(GridDensity.gap)
    let stride = height + gap
    let extra = documentHeight - (CGFloat(count) * stride - gap)
    guard count > 0, !clip.isEmpty, clip.minY >= 0, clip.maxY <= documentHeight,
          documentHeight.isFinite, extra >= 0, extra + height <= clip.height else { return nil }
    let index = Int((clip.midY - extra / 2) / stride)
    let top = CGFloat(index) * stride
    guard (0..<count).contains(index), clip.minY <= top, top + extra + height <= clip.maxY else { return nil }
    return index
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

    func testEachScrollMoveGetsOneIntervalAndEachPassCoversTheSameRows() throws {
        for hz in [60, 90, 120, 144] {
            let cadence = try XCTUnwrap(ScrollCadence(maximum: hz))
            var run = ScrollRun(cadence: cadence)
            let n = cadence.framesPerPass
            var positions: [CGFloat] = []
            var updates: [Int] = []
            for index in 0..<(3 * n) {
                let move = try XCTUnwrap(run.advance(at: Double(index)))
                XCTAssertEqual(run.intervals.count, index)
                positions.append(move.y)
                if move.update { updates.append(index) }
            }
            XCTAssertNil(run.advance(at: Double(3 * n)))
            XCTAssertNil(run.advance(at: Double(3 * n + 1)))
            XCTAssertEqual(run.intervals, Array(repeating: 1_000, count: 3 * n))
            XCTAssertEqual(positions.prefix(n), positions.suffix(n))
            XCTAssertEqual(positions[n - 1], 1_920, accuracy: 0.01)
            XCTAssertEqual(positions[2 * n - 1], 0)
            for (prior, next) in zip([0] + positions, positions) {
                XCTAssertEqual(abs(next - prior), cadence.step, accuracy: 0.01)
            }
            XCTAssertEqual(updates.count, 16)
            for (tick, index) in updates.enumerated() {
                let expected = Double(n * (tick + 1)) / 16
                XCTAssertEqual(index, 2 * n + Int(ceil(expected)) - 1)
            }
        }
    }

    func testTargetRowFitsEvenWhenTheHeaderTakesAllTheExtraSpace() throws {
        let rowHeight = CGFloat(GridDensity.list.cellHeight)
        let gap = CGFloat(GridDensity.gap)
        let stride = rowHeight + gap
        let rowsHeight = 100 * stride - gap
        for offset in [0, 320, 1_920] {
            let visible = CGRect(x: 0, y: offset, width: 390, height: 650)
            let index = try XCTUnwrap(visibleRow(in: visible, documentHeight: rowsHeight + 56, count: 100))
            XCTAssertGreaterThanOrEqual(CGFloat(index) * stride, visible.minY)
            XCTAssertLessThanOrEqual(CGFloat(index) * stride + rowHeight + 56, visible.maxY)
            XCTAssertNil(visibleRow(in: visible, documentHeight: rowsHeight - 10, count: 100))
            XCTAssertNil(visibleRow(in: visible, documentHeight: rowsHeight + 650, count: 100))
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
                       state: .working, headline: headline, createdAtSecs: now - 1200 - UInt64(index), updatedAtSecs: now - UInt64(index))
        }
        let tasks = (0..<100).map { task($0, headline: "Compiling the selected workspace") }
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: tasks)
        var windowModel: MainWindowModel?
        let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store) { model, _ in windowModel = model })
        let model = try XCTUnwrap(windowModel)
        let size = MainWindowMetrics.compactPreviewSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false, screen: display)
        window.isReleasedWhenClosed = false
        window.title = "Vapor scroll measurement"
        defer { window.close() }
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: display.visibleFrame.midX - size.width / 2, y: display.visibleFrame.midY - size.height / 2))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.level = .floating
        app.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let visibilityDeadline = ContinuousClock.now + .seconds(3)
        while (!window.occlusionState.contains(.visible) || !model.compactLayout), ContinuousClock.now < visibilityDeadline {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(50))
        }
        host.layoutSubtreeIfNeeded()
        guard window.occlusionState.contains(.visible), window.screen == display, host.bounds.size == size,
              model.compactLayout, model.gridColumns == 1, model.pane == .sessions, !model.compactShowsDetail else {
            return XCTFail("Expected the compact session list on the selected display")
        }
        let ids = model.layout(store).sessions.map(\.hostIdentity)
        guard ids == tasks.map(\.hostIdentity), model.drawnPending(store).isEmpty else {
            return XCTFail("The fixture and grid must list the same sessions in the same order")
        }

        func scrollViews(in view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: host).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.documentVisibleRect
        guard scroll.contentView.wantsLayer, clip.minY == 0, document.bounds.height >= clip.height + 1_920,
              visibleRow(in: clip, documentHeight: document.bounds.height, count: ids.count) != nil else {
            return XCTFail("Expected the full single-column list at its first row")
        }
        let probe = ScrollDisplayProbe(scroll: scroll, cadence: cadence, ids: ids) { index, tick in
            guard store.state.tasks.indices.contains(index), store.state.tasks[index].hostIdentity == ids[index],
                  store.state.tasks[index].state == .working else { return nil }
            store.state.tasks[index] = task(index, headline: "Checking workspace file \(tick)")
            return store.state.tasks[index].hostIdentity
        }
        let link = host.displayLink(target: probe, selector: #selector(ScrollDisplayProbe.tick))
        let hz = Float(cadence.hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let start = ContinuousClock.now
        while probe.intervals.count < cadence.total, ContinuousClock.now - start < .seconds(30) {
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
        receipt["headlineUpdates"] = probe.updatedRows.count
        receipt["updatedRowIDs"] = probe.updatedRows
        receipt["updateSampleIndices"] = probe.updateSamples
        receipt["steady"] = cadence.stats(Array(samples.prefix(cadence.framesPerPass)))
        receipt["returning"] = cadence.stats(Array(samples.dropFirst(cadence.framesPerPass).prefix(cadence.framesPerPass)))
        receipt["updating"] = cadence.stats(Array(samples.dropFirst(2 * cadence.framesPerPass)))
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        XCTAssertEqual(samples.count, cadence.total)
        XCTAssertEqual(probe.updateSamples.count, ScrollCadence.headlineUpdates)
        XCTAssertEqual(Set(probe.updatedRows).count, ScrollCadence.headlineUpdates)
        XCTAssertEqual(model.layout(store).sessions.map(\.hostIdentity), ids)
        XCTAssertTrue(probe.visible)
        XCTAssertEqual(probe.distance, 3 * 1_920, accuracy: 1)
    }
}

@MainActor
private final class ScrollDisplayProbe: NSObject {
    private let scroll: NSScrollView
    private let ids: [String]
    private let changeHeadline: (Int, Int) -> String?
    private var run: ScrollRun
    private var warmup = 12
    var intervals: [Double] { run.intervals }
    private(set) var distance: CGFloat = 0
    private(set) var visible = true
    private(set) var updatedRows: [String] = []
    private(set) var updateSamples: [Int] = []

    init(scroll: NSScrollView, cadence: ScrollCadence, ids: [String], changeHeadline: @escaping (Int, Int) -> String?) {
        self.scroll = scroll
        self.ids = ids
        self.run = ScrollRun(cadence: cadence)
        self.changeHeadline = changeHeadline
    }

    @objc func tick(_ link: CADisplayLink) {
        guard warmup == 0 else { warmup -= 1; return }
        visible = visible && scroll.window?.occlusionState.contains(.visible) == true
        guard let move = run.advance(at: CACurrentMediaTime()) else { return }
        let clip = scroll.contentView
        let old = clip.bounds.minY
        clip.scroll(to: CGPoint(x: 0, y: move.y))
        scroll.reflectScrolledClipView(clip)
        guard clip.bounds.minY != old, abs(clip.bounds.minY - move.y) <= 1 else {
            return XCTFail("Each sample must advance the list to its requested position")
        }
        distance += abs(clip.bounds.minY - old)

        guard move.update else { return }
        guard let document = scroll.documentView,
              let index = visibleRow(in: scroll.documentVisibleRect, documentHeight: document.bounds.height, count: ids.count),
              let id = changeHeadline(index, updatedRows.count + 1), id == ids[index] else {
            return XCTFail("A headline change must target a visible working session")
        }
        updatedRows.append(id)
        updateSamples.append(run.intervals.count)
    }
}
