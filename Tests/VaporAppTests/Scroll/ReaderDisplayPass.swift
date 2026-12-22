// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp

/// Compatibility control with the original linked document and scroll views.
/// Keep one display clock through selection, the first reply, layout and
/// the wheel sweep. The final callback closes the last wheel interval.
@MainActor
final class ReaderDisplayPass: NSObject {
    static let size = NSSize(width: 960, height: 540)
    static let idleCount = 24
    let host: NSHostingView<AnyView>
    let model: MainWindowModel
    let fixture: ReaderScrollFixture
    private let cadence: ScrollCadence
    private let inputs: [NSEvent]
    private var warmup = 12
    private var idle = ScrollTimings()
    private var timings = ScrollTimings()
    private var targets: ScrollTargets
    private var grid: NSScrollView?
    private var reader: NSScrollView?
    private var firstWheel = 0
    private var edits = [Int]()
    private var positions = [CGFloat]()
    private var afterInput = [CGFloat]()
    private var heights = [CGFloat]()
    private var gridPositions = [CGFloat]()
    private var selectionCost: Double?
    private var replyCosts = [Double]()
    private var wheelCosts = [Double]()
    private var visible = true
    private var focusedSession: String { fixture.tasks[0].hostIdentity }
    private(set) var finished = false

    // Distribute the remainder across moves on displays such as 59 Hz.
    // Both halves traverse exactly 360 points at every supported rate.
    static func position(_ index: Int, count: Int) -> Int {
        min(index, count - index) * 720 / count
    }

    init(window: NSWindow, cadence: ScrollCadence) throws {
        let scene = try ReaderScrollFixture(linkedReply: true)
        fixture = scene
        self.cadence = cadence
        targets = ScrollTargets(count: cadence.framesPerPass + 12)
        var selection: MainWindowModel?
        let root = SnapshotRenderer.makeMainWindow(store: scene.store, compatibility: true) { model, _ in
            model.density = .standard
            selection = model
        }
        model = try XCTUnwrap(selection)
        host = NSHostingView(rootView: root)
        func wheel(_ delta: Int32) throws -> NSEvent {
            let input = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                              wheelCount: 2, wheel1: delta, wheel2: 0, wheel3: 0))
            return try XCTUnwrap(NSEvent(cgEvent: input))
        }
        let count = cadence.framesPerPass
        var events: [Int32: NSEvent] = [:]
        inputs = try (0..<count).map { i in
            let delta = Int32(Self.position(i, count: count) - Self.position(i + 1, count: count))
            if let event = events[delta] { return event }
            let event = try wheel(delta)
            events[delta] = event
            return event
        }
        super.init()
        XCTAssertFalse(scene.store.allowConnections)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: Self.size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(Set(model.layout(scene.store).sessions.map(\.hostIdentity)), Set(scene.tasks.map(\.hostIdentity)))
    }

    @objc func tick(_ link: CADisplayLink) {
        advance(target: link.targetTimestamp)
        if finished { link.invalidate() }
    }

    // Walk the view tree only during initial layout. The reader and grid
    // must stay mounted through all 16 subsequent replies.
    private func findPanes(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView, let page = scroll.documentView,
           page.bounds.height > scroll.contentView.bounds.height + 360 { return [scroll] }
        return view.subviews.flatMap(findPanes)
    }

    /// Collect only geometry and counts, outside the timed path. Include
    /// short documents that did not qualify for the full wheel sweep.
    func failureDetails() -> String {
        func describe(_ view: NSView) -> [String] {
            var items: [String] = []
            if let scroll = view as? NSScrollView, let page = scroll.documentView {
                items.append("document \(page.bounds.height), clip \(scroll.contentView.bounds.height), " +
                             "links \(MenuScrollFixture.linkCount(in: page)), reply \(containsReply(100, in: page))")
            }
            for child in view.subviews { items += describe(child) }
            return items
        }
        let panes = describe(host).joined(separator: " | ")
        return "host \(host.bounds.size), idle \(idle.intervals.count), intervals \(timings.intervals.count), " +
            "replies \(replyCosts.count), moves \(wheelCosts.count), panes [\(panes)]"
    }

    private func reply(_ index: Int) {
        let row = fixture.replies[index]
        let start = CACurrentMediaTime()
        fixture.store.summaries.installFixture([row], store: fixture.store)
        replyCosts.append((CACurrentMediaTime() - start) * 1_000)
        XCTAssertEqual(fixture.store.summaries.summary(fixture.tasks[0])?.replyExcerpt, row.replyExcerpt)
    }

    func advance(target: CFTimeInterval) {
        guard !finished else { return }
        guard warmup == 0 else { warmup -= 1; return }
        let time = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        visible = visible && host.window?.occlusionState.contains(.visible) == true
        if idle.intervals.count < Self.idleCount {
            idle.sample(at: time, cpu: cpu)
            guard idle.intervals.count == Self.idleCount else { return }
        }
        timings.sample(at: time, cpu: cpu)
        let index = timings.intervals.count
        if index > 0, model.selection != focusedSession || model.panelSelection != focusedSession {
            finished = true
            return XCTFail("The reader lost the selected session")
        }
        if let reader, let grid {
            positions.append(reader.contentView.bounds.minY)
            heights.append(reader.documentView?.bounds.height ?? 0)
            gridPositions.append(grid.contentView.bounds.minY)
            if index == firstWheel + cadence.framesPerPass {
                finished = true
                return
            }
        }
        let move = targets.begin(at: time, target: target)
        defer { targets.finish(move, at: CACurrentMediaTime()) }
        if index == 0 {
            XCTAssertNil(model.panelSelection)
            let start = CACurrentMediaTime()
            model.select(focusedSession, store: fixture.store)
            model.openPanelNow()
            selectionCost = (CACurrentMediaTime() - start) * 1_000
            return
        }
        if index == 1 {
            reply(0)
            return
        }
        if reader == nil {
            let panes = findPanes(in: host).sorted {
                $0.convert($0.bounds, to: host).midX < $1.convert($1.bounds, to: host).midX
            }
            guard panes.count == 2, let page = panes[1].documentView,
                  MenuScrollFixture.linkCount(in: page) == 9, containsReply(100, in: page) else { return }
            grid = panes[0]
            reader = panes[1]
            firstWheel = index
            positions.append(panes[1].contentView.bounds.minY)
            heights.append(page.bounds.height)
            gridPositions.append(panes[0].contentView.bounds.minY)
        }
        guard let reader else { return }
        let step = index - firstWheel
        let count = cadence.framesPerPass
        if (step + 1) * 16 / count != step * 16 / count {
            edits.append(step)
            reply(edits.count)
        }
        let start = CACurrentMediaTime()
        reader.contentView.scrollWheel(with: inputs[step])
        wheelCosts.append((CACurrentMediaTime() - start) * 1_000)
        afterInput.append(reader.contentView.bounds.minY)
    }

    // Inspect the first and last replies in the reader. A cache update alone
    // cannot prove that the selected panel rendered the replacement text.
    private func containsReply(_ turn: Int, in page: NSView) -> Bool {
        if let text = page as? NSTextView, text.string.contains("Passed step \(turn).") { return true }
        return page.subviews.contains { containsReply(turn, in: $0) }
    }

    func receipt() async throws -> [String: Any] {
        let grid = try XCTUnwrap(grid)
        let reader = try XCTUnwrap(reader)
        let selectionCost = try XCTUnwrap(selectionCost)
        let page = try XCTUnwrap(reader.documentView)
        let moves = cadence.framesPerPass
        XCTAssertTrue(finished && grid.isDescendant(of: host) && reader.isDescendant(of: host))
        XCTAssertEqual(edits.count, 16)
        XCTAssertEqual(replyCosts.count, 17)
        XCTAssertEqual(wheelCosts.count, moves)
        XCTAssertEqual(firstWheel + moves, timings.intervals.count)
        XCTAssertEqual(positions.count, moves + 1)
        XCTAssertEqual(afterInput.count, moves)
        XCTAssertEqual(positions.first, 0)
        XCTAssertTrue(positions.enumerated().allSatisfy { i, y in
            abs(y - CGFloat(Self.position(i, count: moves))) <= 1
        })
        XCTAssertTrue(zip(positions.dropFirst(), afterInput).allSatisfy { abs($0 - $1) <= 1 })
        XCTAssertTrue(gridPositions.allSatisfy { $0 == grid.contentView.bounds.minY })
        XCTAssertTrue(heights.allSatisfy { abs($0 - page.bounds.height) <= 1 })
        let deadline = ContinuousClock.now + .seconds(2)
        while !containsReply(116, in: page), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(containsReply(116, in: page))
        XCTAssertEqual(reader.contentView.bounds.minY, 0, accuracy: 1)
        XCTAssertEqual(grid.contentView.bounds.minY, try XCTUnwrap(gridPositions.first))
        XCTAssertEqual(page.bounds.height, try XCTUnwrap(heights.first), accuracy: 1)
        let links = MenuScrollFixture.linkCount(in: page)
        XCTAssertEqual(links, 9)
        let idleHz = 1_000 * Double(Self.idleCount) / idle.intervals.reduce(0, +)
        let canEstimate = visible && cadence.hz == 120 && idleHz.rounded() == 120
        var data: [String: Any] = [
            "idleHz": idleHz, "deadlineStatus": canEstimate ? "estimate" : "unscored",
            "visibleThroughout": visible, "presentationMeasured": false,
            "requestedHz": cadence.hz, "targetHz": 120, "idleIntervalsMs": idle.intervals,
            "renderer": "compatibility", "rows": fixture.tasks.count, "links": links, "firstWheelIndex": firstWheel,
            "measuredIntervalsMs": timings.intervals, "mainThreadMs": timings.mainThreadMs,
            "selectionCostMs": selectionCost, "replyCostMs": replyCosts,
            "wheelCostMs": wheelCosts, "wheelReplyIndices": edits,
            "positions": positions, "afterInput": afterInput, "documentHeights": heights,
            "gridPositions": gridPositions,
            "scrollPointsTraversed": zip(positions, positions.dropFirst()).reduce(CGFloat.zero) {
                $0 + abs($1.1 - $1.0)
            }
        ]
        targets.add(to: &data)
        return data
    }
}
