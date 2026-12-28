// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AppKit
import QuartzCore
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

/// One display tick owns both simulation and layer submission. The fixture,
/// cadence and edit indices match ReaderDisplayPass. The conversation opens
/// at the live end, so the outbound leg goes up. A separate traversal after
/// the timed moves presses each verified link through the native AX target.
@MainActor
final class VaporSceneDisplayPass: NSObject {
    private let scene: ReaderScrollFixture
    private let cadence: ScrollCadence
    private let view = VaporSceneView(frame: NSRect(origin: .zero, size: ReaderDisplayPass.size))
    private let engine = VaporScene.Engine()
    private let model: MainWindowModel
    private let bindings: SessionBindings
    private let slots = EnvironmentValues().vaporSessionSlotProjection
    private let tasks: [String: TaskRecord]
    private let selected: String
    private let location: NSPoint
    private var warmup = 12
    private var idle = ScrollTimings()
    private var timings = ScrollTimings()
    private var targets: ScrollTargets
    private var visible = true
    private var finished = false
    private var selectionCost: Double?
    private var replyCosts = [Double]()
    private var wheelCosts = [Double]()
    private var frames = [Double]()
    private var reflows = [Int]()
    private var positions = [CGFloat]()
    private var afterInput = [CGFloat]()
    private var heights = [CGFloat]()
    private var gridPositions = [CGFloat]()
    private var edits = [Int]()
    private var chapter: VaporSceneLayer?
    private var selectedLayer: VaporSceneLayer?
    private var chapterProjections: Set<UInt64> = []
    private var replyProjections: Set<UInt64> = []
    private var firstAction: VaporSceneElement?
    private var reviewed: Set<String> = []
    private var tail: CGFloat = 0
    private var failure: Error?

    fileprivate init(window: NSWindow, cadence: ScrollCadence) throws {
        let scene = try ReaderScrollFixture(linkedReply: true)
        XCTAssertFalse(scene.store.allowConnections)
        self.scene = scene
        selected = scene.tasks[0].hostIdentity
        tasks = Dictionary(uniqueKeysWithValues: scene.tasks.map { ($0.hostIdentity, $0) })
        self.cadence = cadence
        targets = ScrollTargets(count: cadence.framesPerPass + 2)
        let model = MainWindowModel(defaults: nil)
        self.model = model
        bindings = SessionBindings(store: scene.store, model: model)
        location = NSPoint(x: ReaderDisplayPass.size.width - 42, y: ReaderDisplayPass.size.height / 2)
        super.init()
        scene.store.isMainWindowOpen = true
        model.syncSelection(scene.store)
        model.density = .standard
        let order = model.layout(scene.store).sessions.map(\.hostIdentity)
        XCTAssertEqual(Set(order), Set(tasks.keys))
        engine.resize(ReaderDisplayPass.size)
        XCTAssertTrue(engine.replaceOrder(order))
        view.useVaporAppearance()
        window.contentView = view
        view.onInput = { [weak self] input in
            guard let self else { return }
            switch self.engine.input(input) {
            case .select(let card)?:
                guard self.bindings.select(card) else { return XCTFail("The live session card could not open") }
                self.engine.select(card.id)
                self.engine.show(self.bindings.reader())
            case .review(let target)?:
                guard let link = self.view.slots[target.id]?.node.link,
                      self.bindings.permits(link.passage, target: target),
                      let address = link.address else { return XCTFail("Retired link reached live dispatch") }
                // Observe the requested disclosure. Never open an external destination.
                self.reviewed.insert(address)
            default: break
            }
        }
        view.onFrame = { [weak self] in self?.paint() }
        view.requestFrame()
        view.flushFrame()
        XCTAssertNil(model.panelSelection)
        XCTAssertNil(engine.reader)
        XCTAssertEqual(engine.visible.count, engine.layout.visible(0).count)
    }

    fileprivate func detach() {
        view.reset()
        bindings.detach()
        scene.store.isMainWindowOpen = false
    }

    private func paint() {
        if let frame = engine.draw(card: { id in
            guard let row = tasks[id] else { return nil }
            return bindings.decoratedCard(row, slots: slots, map: nil, activity: nil)
        }, typeset: { [view] passage, style, width in
            view.typeset(passage, style: style, width: width)
        }, measure: view.measure) {
            view.apply(frame)
            bindings.trim(to: Set(engine.visible.keys))
        }
    }

    private func reply(_ index: Int) throws {
        let row = scene.replies[index]
        let start = CACurrentMediaTime()
        scene.store.summaries.installFixture([row], store: scene.store)
        engine.invalidateCards([selected])
        engine.show(bindings.reader())
        replyCosts.append((CACurrentMediaTime() - start) * 1_000)
        XCTAssertEqual(scene.store.summaries.summary(scene.tasks[0])?.replyExcerpt, row.replyExcerpt)
        let reader = try XCTUnwrap(engine.reader)
        XCTAssertTrue(reader.latest.contains("Passed step \(100 + index)."))
        chapterProjections.insert(try XCTUnwrap(reader.chapterText?.revision))
        replyProjections.insert(try XCTUnwrap(reader.responseText?.revision))
    }

    @objc private func tick(_ link: CADisplayLink) {
        do { try advance(target: link.targetTimestamp) }
        catch {
            failure = error
            finished = true
        }
        if finished { link.invalidate() }
    }

    private func verifyReply(_ turn: Int) throws {
        let response = try XCTUnwrap(view.slots["response"])
        let text = try XCTUnwrap(response.element?.accessibilityValue() as? String)
        let passage = try XCTUnwrap(engine.reader?.responseText)
        XCTAssertEqual(text, passage.text)
        XCTAssertEqual(passage.copy(NSRange(location: 0, length: text.utf16.count)), engine.reader?.latest)
        XCTAssertTrue(text.contains("Passed step \(turn)."))
        let lines = try XCTUnwrap(response.clip.sublayers?.first?.sublayers?.compactMap { $0 as? CATextLayer })
        XCTAssertTrue(lines.contains { ($0.string as? NSAttributedString)?.string.contains("Passed step \(turn).") == true })
        XCTAssertFalse(response.clip.frame.isEmpty)
        XCTAssertNotNil(view.slots["reader.inspect"]?.element)
    }

    fileprivate func advance(target: CFTimeInterval) throws {
        guard !finished else { return }
        guard warmup == 0 else { warmup -= 1; return }
        let now = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        visible = visible && view.window?.occlusionState.contains(.visible) == true
        if idle.intervals.count < ReaderDisplayPass.idleCount {
            idle.sample(at: now, cpu: cpu)
            guard idle.intervals.count == ReaderDisplayPass.idleCount else { return }
        }
        timings.sample(at: now, cpu: cpu)
        let index = timings.intervals.count
        let count = cadence.framesPerPass
        let key = VaporScene.Card.key(selected)
        if index > 0 {
            XCTAssertEqual(model.panelSelection, selected)
            XCTAssertEqual(model.selection, selected)
            XCTAssertEqual(engine.reader?.id, selected)
        }
        if index >= 2 {
            let current = try XCTUnwrap(view.slots["chapter"])
            if index == 2 {
                try verifyReply(100)
                firstAction = try XCTUnwrap(view.slots.values.first { $0.node.id.hasPrefix("response.link.") }?.element)
                tail = current.node.rect.minY
                chapter = current
                selectedLayer = try XCTUnwrap(view.slots[key])
            }
            XCTAssertTrue(current === chapter)
            XCTAssertTrue(selectedLayer === view.slots[key])
            positions.append(current.node.rect.minY - tail)
            heights.append(current.node.rect.height)
            gridPositions.append(engine.offset)
            if index == count + 2 {
                finished = true
                return
            }
        }
        let move = targets.begin(at: now, target: target)
        defer { targets.finish(move, at: CACurrentMediaTime()) }
        if index == 0 {
            let rect = try XCTUnwrap(view.slots[key]?.clip.frame)
            let point = CGPoint(x: rect.midX, y: rect.midY)
            let address = try XCTUnwrap(view.scene?.hit(point))
            XCTAssertEqual(address.intent, .select(selected))
            let start = CACurrentMediaTime()
            view.onInput?(.activate(address))
            selectionCost = (CACurrentMediaTime() - start) * 1_000
        } else if index == 1 {
            try reply(0)
        } else {
            let step = index - 2
            if (step + 1) * 16 / count != step * 16 / count {
                edits.append(step)
                try reply(edits.count)
            }
            let delta = ReaderDisplayPass.position(step, count: count) - ReaderDisplayPass.position(step + 1, count: count)
            let start = CACurrentMediaTime()
            view.onInput?(.scroll(location, CGFloat(delta)))
            wheelCosts.append((CACurrentMediaTime() - start) * 1_000)
        }
        let start = CACurrentMediaTime()
        view.requestFrame()
        view.flushFrame()
        frames.append((CACurrentMediaTime() - start) * 1_000)
        reflows.append(view.textLayouts)
        if index >= 2 {
            let current = try XCTUnwrap(view.slots["chapter"])
            afterInput.append(current.node.rect.minY - tail)
        }
    }

    private func checkLinks() throws {
        for slot in view.slots.values where slot.node.role == .link {
            let link = try XCTUnwrap(slot.node.link)
            let address = try XCTUnwrap(link.address)
            let target = try XCTUnwrap(slot.node.target)
            let element = try XCTUnwrap(slot.element)
            XCTAssertEqual(element.accessibilityRole(), .link)
            XCTAssertFalse(link.fragments.isEmpty)
            for rect in link.fragments {
                XCTAssertEqual(view.scene?.hit(CGPoint(x: rect.midX, y: rect.midY)), target)
            }
            guard !reviewed.contains(address) else { continue }
            XCTAssertTrue(element.accessibilityPerformPress())
            XCTAssertTrue(reviewed.contains(address))
        }
    }

    fileprivate func receipt() throws -> [String: Any] {
        let count = cadence.framesPerPass
        let selectionCost = try XCTUnwrap(selectionCost)
        XCTAssertTrue(finished)
        XCTAssertEqual(timings.intervals.count, count + 2)
        XCTAssertEqual(frames.count, count + 2)
        XCTAssertEqual(edits.count, 16)
        XCTAssertEqual(replyCosts.count, 17)
        XCTAssertEqual(wheelCosts.count, count)
        XCTAssertEqual(positions.count, count + 1)
        XCTAssertEqual(afterInput.count, count)
        XCTAssertTrue(positions.enumerated().allSatisfy { i, y in
            abs(y - CGFloat(ReaderDisplayPass.position(i, count: count))) <= 1
        })
        XCTAssertEqual(afterInput, Array(positions.dropFirst()))
        XCTAssertEqual(Set(gridPositions).count, 1)
        XCTAssertEqual(Set(heights).count, 1)
        let reader = try XCTUnwrap(engine.reader)
        let urls = (reader.chapter + reader.latest).components(separatedBy: "https://example.invalid/").count - 1
        XCTAssertEqual(urls, 9)
        try verifyReply(116)
        // The beginning is outside the timed sweep. Check the text actually
        // mounted at both endpoints before acknowledging the receipt.
        view.onInput?(.scroll(location, -1_000_000))
        paint()
        let caption = try XCTUnwrap(view.slots["chapter"]?.element?.accessibilityValue() as? String)
        let projected = try XCTUnwrap(reader.chapterText)
        XCTAssertEqual(caption, projected.text)
        XCTAssertTrue(caption.hasPrefix("Checked build 1"))
        XCTAssertNotNil(view.slots["prompt"])
        XCTAssertTrue(reviewed.isEmpty)
        XCTAssertEqual(chapterProjections.count, 1)
        XCTAssertEqual(replyProjections.count, 17)
        let expected = Set((1...8).map { "https://example.invalid/build/\($0)" } + ["https://example.invalid/status"])
        for _ in 0..<24 {
            try checkLinks()
            if reviewed == expected { break }
            view.onInput?(.scroll(location, 180))
            paint()
        }
        XCTAssertEqual(reviewed, expected)
        view.onInput?(.scroll(location, 1_000_000))
        paint()
        try verifyReply(116)
        let retired = try XCTUnwrap(firstAction)
        let rejected = !retired.accessibilityPerformPress()
        XCTAssertTrue(rejected)
        let idleHz = 1_000 * Double(ReaderDisplayPass.idleCount) / idle.intervals.reduce(0, +)
        let eligible = visible && cadence.hz == 120 && idleHz.rounded() == 120
        var result: [String: Any] = [
            "idleHz": idleHz, "deadlineStatus": eligible ? "estimate" : "unscored",
            "visibleThroughout": visible, "presentationMeasured": false,
            "requestedHz": cadence.hz, "targetHz": 120, "idleIntervalsMs": idle.intervals,
            "rows": scene.tasks.count, "links": reviewed.count, "sourceLinks": urls, "firstWheelIndex": 2,
            "chapterProjections": chapterProjections.count, "replyProjections": replyProjections.count,
            "actionsVerified": reviewed.count, "staleActionRejected": rejected,
            "renderer": "retained", "origin": "tail", "chapterStartVerified": true, "latestReplyVerified": true,
            "measuredIntervalsMs": timings.intervals, "mainThreadMs": timings.mainThreadMs,
            "selectionCostMs": selectionCost, "replyCostMs": replyCosts,
            "wheelCostMs": wheelCosts, "wheelReplyIndices": edits,
            "frameCostMs": frames, "layerReflows": reflows,
            "positions": positions, "afterInput": afterInput, "chapterHeights": heights,
            "gridPositions": gridPositions,
            "scrollPointsTraversed": zip(positions, positions.dropFirst()).reduce(CGFloat.zero) {
                $0 + abs($1.1 - $1.0)
            }
        ]
        targets.add(to: &result)
        return result
    }

    static func measure(window: NSWindow, display: NSScreen, cadence: ScrollCadence,
                        deliver: () -> Void) async throws -> [String: Any] {
        // Only the existing opt-in runner can supply a visible window. A
        // hidden test never orders a window on the person's desktop.
        let pass = try VaporSceneDisplayPass(window: window, cadence: cadence)
        defer { pass.detach() }
        guard window.occlusionState.contains(.visible), window.screen == display,
              pass.view.bounds.size == ReaderDisplayPass.size else { throw Failure.display }
        let link = pass.view.displayLink(target: pass, selector: #selector(tick))
        let hz = Float(cadence.hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let deadline = ContinuousClock.now + .seconds(15)
        while !pass.finished, ContinuousClock.now < deadline {
            deliver()
            try await Task.sleep(for: .milliseconds(15))
        }
        if let failure = pass.failure { throw failure }
        guard pass.finished, pass.visible, window.screen == display,
              pass.view.bounds.size == ReaderDisplayPass.size else { throw Failure.display }
        return try pass.receipt()
    }

    private enum Failure: Error { case display }
}

@MainActor
final class VaporSceneDisplayPassTests: XCTestCase {
    func testTheCompleteHiddenSweepChecksBothEndsAndNeverScoresADeadline() throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: ReaderDisplayPass.size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let rate = try XCTUnwrap(ScrollCadence(maximum: 60))
        let pass = try VaporSceneDisplayPass(window: window, cadence: rate)
        defer { pass.detach() }
        for _ in 0..<(rate.framesPerPass + 48) {
            try pass.advance(target: CACurrentMediaTime() + 1.0 / 60)
        }
        let result = try pass.receipt()
        XCTAssertEqual(result["visibleThroughout"] as? Bool, false)
        XCTAssertEqual(result["deadlineStatus"] as? String, "unscored")
        XCTAssertEqual(result["scrollPointsTraversed"] as? CGFloat, 720)
        XCTAssertEqual(result["actionsVerified"] as? Int, 9)
        XCTAssertEqual(result["staleActionRejected"] as? Bool, true)
        XCTAssertEqual(result["chapterProjections"] as? Int, 1)
        XCTAssertEqual(result["replyProjections"] as? Int, 17)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(result))
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }
}
