// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
extension VaporSceneView {
    // Keep the view callbacks on the main actor, outside XCTest’s autoclosure.
    func readerFrame(_ engine: VaporScene.Engine, file: StaticString = #filePath,
                     line: UInt = #line) throws -> VaporScene.Frame {
        let frame = engine.draw(card: { _ in nil }, typeset: { [self] passage, style, width in
            typeset(passage, style: style, width: width)
        }, measure: measure)
        return try XCTUnwrap(frame, file: file, line: line)
    }
}

@MainActor
final class VaporSceneViewTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 480, height: 280)

    private func render(_ check: (VaporSceneView, NSWindow) throws -> Void) throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        if policy != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if policy != .prohibited { _ = app.setActivationPolicy(policy) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("The test window stays hidden") }
        let view = VaporSceneView(frame: bounds)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            XCTAssertEqual(app.activationPolicy(), .prohibited)
            window.close()
        }
        window.contentView = view
        try check(view, window)
    }

    private func frame(_ revision: UInt64, _ nodes: [VaporScene.Node],
                       changed: Set<String> = [], focus: String? = nil, range: NSRange? = nil) -> VaporScene.Frame {
        .init(revision: revision, size: bounds.size, nodes: nodes, changed: changed, removed: [],
              focus: focus, selection: range, caret: nil)
    }

    private func card(_ epoch: UInt64 = 1) -> VaporScene.Node {
        .init(id: "one", rect: CGRect(x: 22, y: 12, width: 227, height: 86), clip: bounds,
              style: .card, role: .button, label: "Review estimates", identifier: "vapor.grid.cell.one",
              target: .init(id: "one", epoch: epoch, intent: .select("host:one")))
    }

    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                     windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                     isARepeat: false, keyCode: code))
    }

    // spec[verify session.grid.activity] spec[verify ui.motion.reduced]
    func testFreshActivityIlluminatesOnlyTheTitleAndLeavesNoWorkForTheDisplayLink() throws {
        func sample(_ label: String, at time: UInt64, epoch: UInt64 = 7) -> VaporScene.Motion {
            let task = TaskRecord(id: "one", prompt: "Review", title: "Estimates", provider: .codex,
                                  cwd: "/fixture", project: "Books", rexSession: "shell", state: .working,
                                  headline: label, createdAtSecs: 1, updatedAtSecs: time, hostId: "studio")
            return .activity(.init(task: task, active: true), epoch: epoch)
        }
        try render { view, _ in
            view.flushFrame()
            let row = card(7)
            let baseline = sample("Working", at: 100)
            let fresh = sample("Reading files", at: 101)
            var title = VaporScene.Node(id: "title", rect: CGRect(x: 32, y: 22, width: 200, height: 34),
                                        clip: bounds, style: .title, text: "Estimates", maxLines: 2, motion: baseline)
            view.apply(frame(1, [row, title], focus: row.id))
            let slot = try XCTUnwrap(view.slots[title.id])
            let text = try XCTUnwrap(slot.lines[0])
            let button = try XCTUnwrap(view.slots[row.id]?.element)
            let anchor = text.frame
            let target = view.scene?.hit(CGPoint(x: 42, y: 24))
            XCTAssertEqual(target, row.target)
            title.motion = fresh
            view.apply(frame(2, [row, title], changed: [title.id], focus: row.id))
            XCTAssertEqual(view.textLayouts, 0)
            XCTAssertNil(slot.artwork, "An offscreen window cannot start a pass")

            // Exercise the foreground decision in virtual time. Keep the test window hidden.
            @MainActor func offer(_ previous: VaporScene.Motion?, time: UInt64 = 102) {
                slot.updateSweep(from: previous, allowed: true, now: time, ink: .black)
            }
            offer(nil)
            offer(fresh)
            offer(sample("Working", at: 100, epoch: 8))
            offer(baseline, time: 200)
            offer(baseline, time: 99)
            XCTAssertNil(slot.artwork)
            offer(baseline)
            let art = try XCTUnwrap(slot.artwork)
            let sweep = try XCTUnwrap(art.sweep)
            let key = VaporSceneArtwork.activityKey
            let pass = try XCTUnwrap(sweep.animation(forKey: key) as? CABasicAnimation)
            XCTAssertEqual(pass.keyPath, "position.x")
            XCTAssertEqual(pass.repeatCount, 0)
            XCTAssertEqual(pass.duration, VaporMotion.activityDuration)
            XCTAssertEqual(sweep.bounds.width, art.layer.bounds.width * VaporMotion.activityBand, accuracy: 0.001)
            let colors = try XCTUnwrap(sweep.colors as? [CGColor])
            XCTAssertEqual(colors[1].alpha, CGFloat(VaporMotion.activityOpacity), accuracy: 0.001)
            XCTAssertTrue(art.layer.masksToBounds)
            XCTAssertLessThan(art.layer.bounds.width, anchor.width)
            XCTAssertLessThan(art.layer.bounds.height, title.rect.height)
            XCTAssertTrue(art.layer.superlayer?.sublayers?.first === art.layer)
            XCTAssertLessThanOrEqual(sweep.frame.maxX, 0)
            offer(sample("Thinking", at: 100))
            XCTAssertTrue(slot.artwork?.sweep === sweep)
            XCTAssertTrue(slot.lines[0] === text)
            XCTAssertEqual(text.frame, anchor)
            XCTAssertTrue(view.slots[row.id]?.element === button)
            XCTAssertEqual(view.scene?.focus, row.id)
            XCTAssertEqual(view.scene?.hit(CGPoint(x: 42, y: 24)), target)

            view.sessionMotionSuspended = true
            XCTAssertNil(sweep.animation(forKey: key))
            view.sessionMotionSuspended = false
            XCTAssertNil(sweep.animation(forKey: key), "Enabling motion must not replay a previous report")
            offer(fresh)
            XCTAssertNil(slot.artwork)
            offer(baseline)
            let interrupted = try XCTUnwrap(slot.artwork?.sweep)
            title.motion = nil
            view.apply(frame(3, [row, title], changed: [title.id], focus: row.id))
            XCTAssertNil(interrupted.animation(forKey: key))
            XCTAssertNil(slot.artwork)
            XCTAssertTrue(slot.lines[0] === text)
            XCTAssertFalse(view.frameRequested)
            XCTAssertTrue(view.clock?.isPaused == true)
        }
    }

    // spec[verify session.live.reply] spec[verify session.live.retry] spec[verify ui.motion.reduced]
    func testSubmissionTintFollowsOneReceiptAndStopsForSelection() throws {
        try render { view, _ in
            let status = VaporScene.Node(id: "reader.status", rect: CGRect(x: 12, y: 10, width: 338, height: 18),
                                        clip: bounds, style: .muted, text: "✓ Submitted · Reading files", role: .text)
            view.apply(frame(1, [status]))
            let slot = try XCTUnwrap(view.slots[status.id])
            let text = try XCTUnwrap(slot.lines[0])
            let receipt = VaporScene.Motion.submitted(5)
            slot.updateConfirmation(from: nil, to: receipt, allowed: false)
            slot.updateConfirmation(from: receipt, to: receipt, allowed: true)
            XCTAssertNil(slot.artwork)
            slot.updateConfirmation(from: nil, to: receipt, allowed: true)
            let fill = try XCTUnwrap(slot.artwork?.layer)
            let fade = try XCTUnwrap(fill.animation(forKey: "vapor.submitted") as? CABasicAnimation)
            XCTAssertEqual(fade.keyPath, "opacity")
            XCTAssertEqual((fade.fromValue as? NSNumber)?.doubleValue, VaporMotion.confirmationOpacity)
            XCTAssertEqual(fade.duration, VaporMotion.confirmationDuration)
            XCTAssertEqual(fade.repeatCount, 0)
            XCTAssertEqual(fill.opacity, 0)
            XCTAssertLessThan(fill.bounds.width, text.bounds.width)
            slot.updateConfirmation(from: receipt, to: receipt, allowed: true)
            XCTAssertTrue(slot.artwork?.layer === fill)
            slot.select(NSRange(location: 0, length: 1))
            XCTAssertNil(fill.animation(forKey: "vapor.submitted"))
            XCTAssertNil(fill.superlayer)
            slot.updateConfirmation(from: receipt, to: .submitted(6), allowed: true)
            XCTAssertNil(slot.artwork)
            XCTAssertTrue(slot.lines[0] === text)
            XCTAssertEqual(slot.selectedRange, NSRange(location: 0, length: 1))
        }
    }

    // spec[verify session.grid.layout] spec[verify ui.grid.assistive]
    func testInteractionAndAccessibilityShareTheVisibleClipAndCurrentEpoch() throws {
        try render { view, window in
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            var row = card()
            row.clip = CGRect(x: 0, y: 40, width: 480, height: 180)
            view.apply(frame(1, [row]))
            let item = try XCTUnwrap(view.slots["one"]?.element)
            let target = try XCTUnwrap(row.target)
            XCTAssertTrue(view.wantsLayer)
            XCTAssertNil(view.scene?.hit(CGPoint(x: 40, y: 30)))
            XCTAssertEqual(view.scene?.hit(CGPoint(x: 40, y: 42)), target)
            XCTAssertEqual(item.accessibilityFrame(), window.convertToScreen(view.convert(row.visibleRect, to: nil)))
            XCTAssertEqual(item.accessibilityIdentifier(), row.identifier)
            XCTAssertEqual(item.accessibilityLabel(), row.label)
            XCTAssertTrue(item.accessibilityPerformPress())
            XCTAssertEqual(events, [.activate(target)])
            @MainActor func mouse(_ kind: NSEvent.EventType) throws -> NSEvent {
                let point = view.convert(NSPoint(x: 49, y: 57), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 1,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                       clickCount: 1, pressure: 1))
            }
            events.removeAll()
            view.mouseDown(with: try mouse(.leftMouseDown))
            view.apply(frame(2, [card(2)], changed: ["one"]))
            view.mouseUp(with: try mouse(.leftMouseUp))
            XCTAssertEqual(events, [.focus(target)])
            XCTAssertFalse(item.accessibilityPerformPress())
            XCTAssertNil(item.accessibilityLabel())
            XCTAssertEqual(item.accessibilityFrame(), .zero)
            let replacement = try XCTUnwrap(view.slots["one"]?.element)
            XCTAssertFalse(replacement === item)
            var disabled = card(2)
            disabled.enabled = false
            view.apply(frame(3, [disabled], changed: ["one"]))
            XCTAssertFalse(replacement.accessibilityPerformPress())
            view.apply(frame(4, []))
            view.apply(frame(3, [row]))
            XCTAssertTrue(view.slots.isEmpty)
            XCTAssertFalse(replacement.accessibilityPerformPress())
            XCTAssertEqual(events, [.focus(target)])
        }
    }

    func testShortAndLongTitlesUseTheSameFirstBaselineNextToTheClock() throws {
        try render { view, _ in
            var title = VaporScene.Node(id: "title", rect: CGRect(x: 10, y: 10, width: 134, height: 34),
                                        clip: bounds, style: .title, text: "Open report", maxLines: 2)
            view.apply(frame(1, [title]))
            let layers = try XCTUnwrap(view.slots[title.id]?.clip.sublayers?.first)
            let first = try XCTUnwrap(layers.sublayers?.first as? CATextLayer)
            XCTAssertEqual(first.frame.minY, 0)
            title.text = "Open the report and review pending changes"
            view.apply(frame(2, [title], changed: [title.id]))
            let current = try XCTUnwrap(layers.sublayers?.compactMap { $0 as? CATextLayer })
            XCTAssertEqual(current.map { $0.frame.minY }.sorted(), [0, 17])
            XCTAssertEqual(current.map { $0.frame.maxY }.max(), 34)
        }
    }

    func testAttributedTextKeepsTheWindowInkWhenCompositedInTheOppositeAppearance() throws {
        try render { view, window in
            // A layer can be drawn outside the view's AppKit drawing context.
            // Resolve a light window in a dark process and the inverse.
            let light = try XCTUnwrap(NSAppearance(named: .aqua))
            let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
            let ink = NSColor(name: nil) { mode in
                mode.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? .black : .white
            }
            let paper = NSColor(name: nil) { mode in
                mode.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? .white : .black
            }
            window.setContentSize(.init(width: 180, height: 36))
            let box = view.bounds
            let base = VaporScene.Node(id: "sheet", rect: box, clip: box, style: .background)
            let label = VaporScene.Node(id: "text", rect: box, clip: box, style: .title,
                                        text: "Morning edition", role: .text)
            for (i, mode) in [light, dark, light].enumerated() {
                window.appearance = mode
                view.palette = VaporSceneAppearance(paper: paper, ink: ink)
                view.apply(frame(UInt64(i + 1), [base, label]))
                CATransaction.flush()
                let face = try XCTUnwrap(view.slots[label.id]?.clip.sublayers?.first)
                let layer = try XCTUnwrap(face.sublayers?.first as? CATextLayer)
                let text = try XCTUnwrap(layer.string as? NSAttributedString)
                let color = try XCTUnwrap(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
                let wantsBlack = mode === light
                let opposite = wantsBlack ? dark : light
                opposite.performAsCurrentDrawingAppearance {
                    XCTAssertEqual(color.usingColorSpace(.deviceRGB)?.redComponent ?? -1, wantsBlack ? 0 : 1, accuracy: 0.01)
                }
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: box))
                view.cacheDisplay(in: box, to: bitmap)
                var count = 0
                outer: for y in stride(from: 1, to: bitmap.pixelsHigh - 1, by: 2) {
                    for x in stride(from: 1, to: bitmap.pixelsWide - 1, by: 2) {
                        guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                              pixel.alphaComponent > 0.9 else { continue }
                        if wantsBlack ? pixel.redComponent < 0.4 : pixel.redComponent > 0.6 { count += 1 }
                        if count >= 16 { break outer }
                    }
                }
                XCTAssertGreaterThanOrEqual(count, 16, "Expected contrasting glyphs on the painted sheet")
            }
        }
    }

    func testMotionPreservesTextAndSkippedFramesCatchUp() throws {
        try render { view, _ in
            let source = String(repeating: "Read the result. 確認 👨‍👧\n", count: 160)
            let height = view.measure(source, style: .body, width: 240)
            XCTAssertGreaterThan(height, 2000)
            XCTAssertGreaterThan(view.measure(source, style: .body, width: 58), height)
            var text = VaporScene.Node(id: "caption", rect: CGRect(x: 20, y: 1, width: 240, height: height),
                                       clip: bounds, style: .body, text: source, maxLines: 0, role: .text)
            view.apply(frame(1, [text]))
            let slot = try XCTUnwrap(view.slots[text.id])
            XCTAssertEqual(view.textLayouts, 1)
            for i in 2...65 {
                text.rect.origin.y -= 6
                view.apply(frame(UInt64(i), [text], changed: [text.id]))
                XCTAssertTrue(view.slots[text.id] === slot)
                XCTAssertEqual(view.textLayouts, 0)
                let lines = try XCTUnwrap(slot.clip.sublayers?.first?.sublayers)
                XCTAssertFalse(lines.isEmpty)
                XCTAssertLessThanOrEqual(lines.count, 16)
            }
            text.text = "Withdrawn"
            view.apply(frame(67, [text]))
            XCTAssertEqual(slot.element?.accessibilityValue() as? String, "Withdrawn")
            XCTAssertEqual(view.textLayouts, 1)
            view.apply(frame(68, [text, text]))
            XCTAssertTrue(view.slots.isEmpty)
        }
    }

    // spec[ref session.grid.scale]
    func testSectionEntryAlignsTheLatestClipBeforeItsDisplayLinkWakes() async {
        // No window can provide a display callback. A section can arrive
        // with a request left from layout while it was outside the clip.
        let root = VaporSceneView(frame: bounds)
        root.clipsToBounds = true
        let section = SessionSceneClip(frame: bounds.offsetBy(dx: 0, dy: bounds.height))
        root.addSubview(section)
        let view = section.viewport
        var clips = [CGRect]()
        view.onFrame = { [weak section] in
            guard let section else { return }
            let clip = section.align()
            if !clip.isEmpty { clips.append(clip) }
        }
        defer { view.reset() }
        view.flushFrame()
        section.scrolled()
        XCTAssertFalse(view.frameRequested)
        view.requestFrame()
        for y: CGFloat in [265, 250, 235, 250] {
            section.setFrameOrigin(.init(x: 0, y: y))
            section.scrolled()
        }
        XCTAssertTrue(clips.isEmpty)
        let deadline = ContinuousClock.now + .seconds(1)
        while clips.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(clips, [CGRect(x: 0, y: 0, width: bounds.width, height: 30)])
        XCTAssertEqual(view.frame, section.nextFrame)
        XCTAssertNil(view.window)
    }

    func testGrowingSectionFillsTheLatestExposedAreaWithoutAnotherDisplayPulse() async {
        let root = VaporSceneView(frame: bounds)
        root.clipsToBounds = true
        let section = SessionSceneClip(frame: bounds.offsetBy(dx: 0, dy: 265))
        root.addSubview(section)
        let view = section.viewport
        var heights = [CGFloat]()
        view.onFrame = { [weak section] in
            if let section { heights.append(section.align().height) }
        }
        defer { view.reset() }
        view.requestFrame()
        view.flushFrame()
        XCTAssertEqual(heights, [15])
        section.scrolled()
        XCTAssertFalse(view.frameRequested)

        // A pending ordinary layout must be promoted even though some
        // cards are already painted. Both bounds changes need one draw.
        view.requestFrame()
        for y: CGFloat in [250, 235] {
            section.setFrameOrigin(.init(x: 0, y: y))
            section.scrolled()
        }
        XCTAssertEqual(heights, [15])
        let deadline = ContinuousClock.now + .seconds(1)
        while heights.count < 2 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(heights, [15, 45])
        XCTAssertEqual(view.frame, section.nextFrame)
        XCTAssertFalse(view.frameRequested)
        XCTAssertNil(view.window)

        // A contained shrink can use the existing paint until the next tick.
        section.setFrameOrigin(.init(x: 0, y: 250))
        section.scrolled()
        await Task.yield()
        XCTAssertTrue(view.frameRequested)
        view.flushFrame()
        XCTAssertEqual(heights, [15, 45, 30])
    }

    // spec[ref session.grid.scale]
    func testFirstShiftAfterGrowthFillsEitherEdgeBeforeTheDisplayPulse() async {
        // Three 120-point cards, two 8-point gaps and a 345-point window.
        // The first full-height shift exposes a 15-point strip at either end.
        let steps: [(start: CGFloat, full: CGFloat, shifted: CGFloat)] = [(-12, 3, 18), (33, 18, 3)]
        for step in steps {
            let root = VaporSceneView(frame: CGRect(x: 0, y: 0, width: bounds.width, height: 345))
            root.clipsToBounds = true
            let section = SessionSceneClip(frame: CGRect(x: 0, y: -step.start, width: bounds.width, height: 376))
            root.addSubview(section)
            let view = section.viewport
            defer { view.reset() }
            var clips = [CGRect]()
            view.onFrame = { [weak section] in
                if let section { clips.append(section.align()) }
            }
            view.requestFrame()
            view.flushFrame()
            func move(to top: CGFloat) {
                section.setFrameOrigin(.init(x: 0, y: -top))
                section.scrolled()
            }

            move(to: step.full)
            let first = ContinuousClock.now + .seconds(1)
            while clips.count < 2 && ContinuousClock.now < first { await Task.yield() }
            XCTAssertEqual(view.frame, CGRect(x: 0, y: step.full, width: bounds.width, height: 345))

            // Coalesce a pending layout and multiple scroll notifications.
            view.requestFrame()
            move(to: step.shifted)
            section.scrolled()
            XCTAssertEqual(clips.count, 2)
            let second = ContinuousClock.now + .seconds(1)
            while clips.count < 3 && ContinuousClock.now < second { await Task.yield() }
            XCTAssertEqual(clips.count, 3)
            XCTAssertEqual(view.frame, CGRect(x: 0, y: step.shifted, width: bounds.width, height: 345))
            XCTAssertFalse(view.frameRequested)
            XCTAssertNil(view.window)

            // A sustained run of ordinary shifts stays on the display clock.
            move(to: step.full)
            await Task.yield()
            XCTAssertTrue(view.frameRequested)
            XCTAssertEqual(clips.count, 3)
            view.flushFrame()
            XCTAssertEqual(view.frame, section.nextFrame)
        }
    }

    // spec[ref session.grid.scale]
    func testShrinkingSectionFillsAnExposedEdgeBeforeTheDisplayPulse() async {
        // The return sweep crosses the top by 3 points. Scrolling the other
        // way exposes 13 points at the bottom of the same 376-point section.
        let steps: [(start: CGFloat, offsets: [CGFloat], top: CGFloat, height: CGFloat)] = [
            (33, [18, 3, -12], 0, 333), (-12, [3, 18, 33], 33, 343)
        ]
        for step in steps {
            let root = VaporSceneView(frame: CGRect(x: 0, y: 0, width: bounds.width, height: 345))
            root.clipsToBounds = true
            let section = SessionSceneClip(frame: CGRect(x: 0, y: -step.start, width: bounds.width, height: 376))
            root.addSubview(section)
            let view = section.viewport
            defer { view.reset() }
            var clips = [CGRect]()
            view.onFrame = { [weak section] in
                if let section { clips.append(section.align()) }
            }
            view.requestFrame()
            view.flushFrame()
            for offset in step.offsets {
                let before = clips.count
                view.requestFrame()
                section.setFrameOrigin(.init(x: 0, y: -offset))
                section.scrolled()
                section.scrolled()
                XCTAssertEqual(clips.count, before)
                let deadline = ContinuousClock.now + .seconds(1)
                while clips.count == before && ContinuousClock.now < deadline { await Task.yield() }
                XCTAssertEqual(clips.count, before + 1)
                XCTAssertEqual(view.frame, section.nextFrame)
                XCTAssertFalse(view.frameRequested)
            }
            XCTAssertEqual(view.frame, CGRect(x: 0, y: step.top, width: bounds.width, height: step.height))
            XCTAssertNil(view.window)
        }
    }

    func testRetiredOrAlreadyDrawnEntryCannotConsumeTheFollowingRequest() async {
        let views = (0..<3).map { _ in SessionSceneClip(frame: bounds) }
        var calls = [0, 0, 0]
        defer { for section in views { section.viewport.reset() } }
        for (index, section) in views.enumerated() {
            let view = section.viewport
            view.onFrame = { calls[index] += 1 }
            section.scrolled()
            if index == 0 { view.reset() }
            if index == 1 { view.flushFrame() }
            view.requestFrame()
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while calls[2] == 0 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(calls, [0, 1, 1])
        XCTAssertTrue(views[0].viewport.frameRequested)
        XCTAssertTrue(views[1].viewport.frameRequested)
        XCTAssertFalse(views[2].viewport.frameRequested)
    }

    // spec[verify session.grid.layout]
    func testNarrowingBesideReaderRetainsSingleLineCardInkUntilContentChanges() throws {
        try render { view, _ in
            var card = VaporScene.Card(id: "proof", epoch: 1, title: "A field guide to shore birds",
                                       status: "Reviewing café", model: "Proof", host: "Studio")
            let key = "state." + VaporScene.Card.key(card.id)
            var frames = VaporScene.FrameBuilder()
            @MainActor func place(_ width: CGFloat) throws -> VaporSceneLayer {
                var nodes = [VaporScene.Node]()
                card.place(CGRect(x: 0, y: 0, width: width, height: 120), clip: bounds,
                           selected: false, hovered: false, into: &nodes)
                let next = try XCTUnwrap(frames.publish(nodes, size: bounds.size))
                view.apply(next)
                return try XCTUnwrap(view.slots[key])
            }
            let slot = try place(460)
            let line = try XCTUnwrap(slot.lines[0])
            let ink = try XCTUnwrap(line.string as? NSAttributedString)
            for width: CGFloat in [280, 332.5, 460] {
                let resized = try place(width)
                XCTAssertTrue(slot === resized)
                XCTAssertTrue(resized.lines[0] === line)
                XCTAssertEqual(line.frame.width, resized.node.rect.width)
                XCTAssertEqual(resized.layout?.width, resized.node.rect.width)
                XCTAssertEqual(line.truncationMode, .end)
                XCTAssertEqual(line.string as? NSAttributedString, ink)
            }
            // An equivalent spelling with different bytes must replace the ink.
            card.status = "Reviewing cafe\u{301}"
            let replaced = try place(280)
            XCTAssertNil(line.superlayer)
            let next = try XCTUnwrap(replaced.lines[0]?.string as? NSAttributedString)
            XCTAssertTrue(next.string.utf8.elementsEqual(replaced.node.text.utf8))
            XCTAssertFalse(ink.string.utf8.elementsEqual(next.string.utf8))
        }
    }

    func testChangingSectionClipRetainsLayoutAndFocusButNarrowerCardsReflow() throws {
        try render { view, _ in
            let row = card()
            var title = VaporScene.Node(id: "title", rect: CGRect(x: 30, y: 24, width: 220, height: 64),
                                        clip: bounds, style: .body, text: "A field guide to shore birds", maxLines: 2)
            view.apply(frame(1, [row, title], focus: row.id))
            let held = try XCTUnwrap(view.slots[row.id]?.element)
            let slot = try XCTUnwrap(view.slots[title.id])
            let line = try XCTUnwrap(slot.clip.sublayers?.first?.sublayers?.first)
            for revision in 2...18 {
                let height: CGFloat = revision.isMultiple(of: 2) ? 47 : 220
                let size = CGSize(width: bounds.width, height: height)
                view.apply(.init(revision: UInt64(revision), size: size, nodes: [row, title], changed: [],
                                 removed: [], focus: row.id, selection: nil, caret: nil))
                XCTAssertEqual(view.textLayouts, 0)
                XCTAssertTrue(view.slots[row.id]?.element === held)
                XCTAssertEqual(slot.clip.frame.maxY, min(title.rect.maxY, height))
                XCTAssertTrue(slot.clip.sublayers?.first?.sublayers?.first === line)
                XCTAssertTrue(held.isAccessibilityFocused())
            }
            title.rect.size.width = 108
            view.apply(frame(19, [row, title], changed: [title.id]))
            XCTAssertEqual(view.textLayouts, 1)
            XCTAssertNil(line.superlayer)
            XCTAssertFalse(held.isAccessibilityFocused())
        }
    }

    func testReplyKeepsPlainTextEditingAndUndoWithNoWindowMenu() throws {
        try render { view, window in
            let target = VaporScene.Target(id: "input", epoch: 32, intent: .edit)
            let field = VaporScene.Node(id: target.id, rect: CGRect(x: 24, y: 145, width: 366, height: 76),
                                        clip: bounds, style: .editor, role: .editor, label: "Reply",
                                        identifier: "vapor.session.input.editor", target: target)
            view.apply(frame(1, [field], focus: field.id))
            let editor = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.inlinePredictionType, .no)
            if #available(macOS 15.0, *) { XCTAssertEqual(editor.writingToolsBehavior, .none) }
            XCTAssertEqual(editor.acceptableDragTypes, [.string])
            XCTAssertEqual(editor.readablePasteboardTypes, [.string])
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("Cafe\u{301}\r\n/command\rlast", forType: .string)
            XCTAssertFalse(editor.readSelection(from: board, type: .rtf))
            XCTAssertNil(editor.menu(for: try key(0)))
            XCTAssertTrue(editor.readSelection(from: board, type: .string))
            let draft = "Cafe\u{301}\n/command\nlast"
            XCTAssertTrue(editor.string.utf8.elementsEqual(draft.utf8))

            func command(_ letter: String, shift: Bool = false) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: shift ? [.command, .shift] : .command,
                    timestamp: 0, windowNumber: 0, context: nil, characters: letter,
                    charactersIgnoringModifiers: letter, isARepeat: false, keyCode: letter == "a" ? 0 : 6))
            }
            XCTAssertTrue(editor.performKeyEquivalent(with: try command("a")))
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: draft.utf16.count))
            XCTAssertTrue(editor.performKeyEquivalent(with: try command("z")))
            XCTAssertEqual(editor.string, "")
            editor.keyDown(with: try command("Z", shift: true))
            XCTAssertTrue(editor.string.utf8.elementsEqual(draft.utf8))
            editor.isEditable = false
            XCTAssertFalse(editor.readSelection(from: board, type: .string))
            editor.keyDown(with: try command("z"))
            XCTAssertEqual(editor.string, draft)
        }
    }

    func testMarkedTextSurvivesAFrameAndOnlyCommitsToItsOwnReply() throws {
        try render { view, window in
            let box = CGRect(x: 24, y: 145, width: 366, height: 76)
            let target = VaporScene.Target(id: "input", epoch: 14, intent: .edit)
            var field = VaporScene.Node(id: "input", rect: box, clip: bounds, style: .editor,
                                        role: .editor, label: "Reply", identifier: "vapor.session.input.editor", target: target)
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            view.apply(frame(1, [field], focus: field.id))
            let editor = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.firstResponder === editor)
            let replacement = NSRange(location: NSNotFound, length: 0)
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: replacement)
            XCTAssertTrue(editor.hasMarkedText())
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("stay out", forType: .string)
            XCTAssertFalse(editor.readSelection(from: board, type: .string))
            XCTAssertFalse(editor.handlePromptShortcut(try key(36, flags: .command)))
            view.apply(frame(2, [field, card()], changed: ["one"], focus: field.id))
            XCTAssertTrue(editor.hasMarkedText())
            XCTAssertEqual(editor.string, "に")
            view.editor?.submit()
            XCTAssertTrue(events.isEmpty)
            editor.insertText("日本", replacementRange: replacement)
            XCTAssertEqual(events, [.draft(target, "日本", NSRange(location: 2, length: 0))])
            editor.keyDown(with: try key(36, flags: .shift))
            XCTAssertEqual(editor.string, "日本\n")
            editor.keyDown(with: try key(36))
            XCTAssertEqual(events.last, .submit(target))
            events.removeAll()
            field.target = .init(id: field.id, epoch: 15, intent: .edit)
            view.apply(frame(3, [field], changed: [field.id], focus: field.id))
            XCTAssertTrue(window.firstResponder === view.editor?.textView)
            XCTAssertFalse(editor === view.editor?.textView)
            XCTAssertEqual(editor.string, "")
            editor.keyDown(with: try key(36))
            XCTAssertTrue(events.isEmpty)
            view.reset()
            XCTAssertNil(view.editor)
            XCTAssertFalse(window.firstResponder is VaporSceneField)
        }
    }


    // spec[verify ui.action.check-before-repeat]
    func testReplyButtonCannotSendThePreviousDraftDuringOrAfterComposition() throws {
        try checkComposition(.send)
        try checkComposition(.action("steer"))
    }

    // spec[verify session.live.steer]
    private func checkComposition(_ intent: VaporScene.Intent) throws {
        try render { view, window in
            let edit = VaporScene.Target(id: "input", epoch: 7, intent: .edit, session: "book")
            let send = VaporScene.Target(id: "send", epoch: 7, intent: intent, edit: 1, session: "book")
            var field = VaporScene.Node(id: edit.id, rect: CGRect(x: 24, y: 55, width: 350, height: 90),
                                        clip: bounds, style: .editor, text: "Old", role: .editor,
                                        label: "Reply", target: edit)
            var button = VaporScene.Node(id: send.id, rect: CGRect(x: 290, y: 110, width: 74, height: 27),
                                         clip: bounds, style: .primaryButton, text: "Reply", role: .button,
                                         label: "Reply", target: send)
            @MainActor func mouse(_ kind: NSEvent.EventType) throws -> NSEvent {
                let point = view.convert(CGPoint(x: button.rect.midX, y: button.rect.midY), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 1,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                        clickCount: 1, pressure: 1))
            }
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            view.apply(frame(1, [field, button], focus: edit.id))
            let old = try XCTUnwrap(view.slots[send.id]?.element)
            let editor = try XCTUnwrap(view.editor?.textView)
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: NSRange(location: 0, length: 3))
            XCTAssertTrue(editor.hasMarkedText())
            XCTAssertFalse(old.accessibilityPerformPress())
            view.mouseDown(with: try mouse(.leftMouseDown))
            view.mouseUp(with: try mouse(.leftMouseUp))
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(editor.hasMarkedText())
            XCTAssertTrue(events.isEmpty)
            editor.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(old.accessibilityPerformPress())
            XCTAssertEqual(events, [.draft(edit, "日本", NSRange(location: 2, length: 0))])
            field.text = editor.string
            var next = send
            next.edit += 1
            button.target = next
            view.apply(frame(2, [field, button], changed: [edit.id, send.id], focus: edit.id))
            XCTAssertFalse(old.accessibilityPerformPress())
            XCTAssertTrue(try XCTUnwrap(view.slots[send.id]?.element).accessibilityPerformPress())
            XCTAssertEqual(events.last, .activate(next))
        }
    }

    // spec[verify ui.focus.navigation] spec[verify session.timeline.chapter-reader]
    func testClickingSummaryAndLatestKeepsTheDraftSelectionAndMarkedText() throws {
        try checkSummaryClicks(size: bounds.size, status: "")
        try checkSummaryClicks(size: .init(width: 320, height: 230), status: "Working")
    }

    private func checkSummaryClicks(size: CGSize, status: String) throws {
        try render { view, window in
            window.setContentSize(size)
            let engine = VaporScene.Engine()
            let draft = "Check the cover."
            let report = (1...40).map { "Plate \($0)." }.joined(separator: "\n")
            var reader = VaporScene.Reader(id: "book", epoch: 4, title: "Cover", status: status,
                chapter: "The cover fits.", latest: "Send a proof.",
                composer: .init(epoch: 5, draft: draft, canSubmit: true), hasWindowHeader: true,
                speaker: "Codex", sourceLabel: "Summary",
                preview: .init(turn: 4, request: nil, response: .init(revision: 8, text: report, runs: [])))
            reader.chapterText = .init(revision: 6, text: reader.chapter, runs: [])
            reader.responseText = .init(revision: 7, text: reader.latest, runs: [])
            engine.resize(size, surface: .reader)
            engine.show(reader)
            var events = [VaporScene.Input]()
            view.onInput = { event in
                events.append(event)
                _ = engine.input(event)
            }
            view.apply(try view.readerFrame(engine))
            let editor = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.makeFirstResponder(editor))
            let range = (draft as NSString).range(of: "cover")
            editor.setSelectedRange(range)
            view.editor?.changed()
            view.apply(try view.readerFrame(engine))
            XCTAssertEqual(engine.selection, range)

            @MainActor func click(_ id: String) throws {
                let slot = try XCTUnwrap(view.slots[id])
                let target = try XCTUnwrap(slot.node.target)
                let point = view.convert(CGPoint(x: slot.clip.frame.midX, y: slot.clip.frame.midY), to: nil)
                @MainActor func mouse(_ kind: NSEvent.EventType) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 1,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                }
                events.removeAll()
                view.mouseDown(with: try mouse(.leftMouseDown))
                XCTAssertTrue(window.firstResponder === editor)
                view.mouseUp(with: try mouse(.leftMouseUp))
                XCTAssertEqual(events, [.activate(target)])
                view.apply(try view.readerFrame(engine))
                XCTAssertTrue(window.firstResponder === editor && view.editor?.textView === editor)
                XCTAssertEqual(engine.focus, VaporScene.Conversation.editorID)
                XCTAssertEqual(engine.reader?.composer?.draft, draft)
            }
            for composing in [false, true] {
                if composing {
                    editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: range)
                }
                let text = editor.string, selection = editor.selectedRange(), marked = editor.markedRange()
                for id in ["reader.toSummary", "reader.toLatest"] {
                    try click(id)
                    XCTAssertEqual(view.slots["chapter"] != nil, id == "reader.toSummary")
                    XCTAssertEqual(editor.string, text)
                    XCTAssertEqual(editor.selectedRange(), selection)
                    XCTAssertEqual(editor.hasMarkedText(), composing)
                    XCTAssertEqual(editor.markedRange(), marked)
                }
            }
        }
    }

    // spec[verify ui.focus.navigation]
    func testButtonActivationAndTabPassThroughTheWindowKeyLoop() throws {
        try render { view, window in
            let container = NSView(frame: bounds)
            window.contentView = container
            let before = NSTextView(frame: CGRect(x: 5, y: 5, width: 80, height: 24))
            let after = NSTextView(frame: CGRect(x: 5, y: 244, width: 80, height: 24))
            container.addSubview(before)
            container.addSubview(view)
            container.addSubview(after)
            let history = VaporScene.Target(id: "history", epoch: 2, intent: .inspect, session: "book")
            let button = VaporScene.Node(id: history.id, rect: CGRect(x: 24, y: 70, width: 130, height: 30),
                                         clip: bounds, style: .button, text: "History", role: .button,
                                         label: "History", target: history)
            let field = VaporScene.Node(id: "input", rect: CGRect(x: 24, y: 112, width: 350, height: 90),
                                        clip: bounds, style: .editor, role: .editor, label: "Reply",
                                        target: .init(id: "input", epoch: 3, intent: .edit, session: "book"))
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            view.apply(frame(1, [button, field], focus: history.id))
            let editor = try XCTUnwrap(view.editor?.textView)
            window.autorecalculatesKeyViewLoop = false
            before.nextKeyView = view
            view.nextKeyView = editor
            editor.nextKeyView = after
            after.nextKeyView = before
            XCTAssertTrue(window.makeFirstResponder(view))
            for code: UInt16 in [36, 76, 49] {
                let event = try key(code)
                XCTAssertTrue(view.handlesActivation(event))
                view.keyDown(with: event)
            }
            XCTAssertEqual(events, Array(repeating: .activate(history), count: 3))
            XCTAssertFalse(view.handlesActivation(try key(36, flags: .command)))
            view.moveOutside(backwards: true)
            XCTAssertTrue(window.firstResponder === before)
            XCTAssertTrue(window.makeFirstResponder(editor))
            view.moveOutside(backwards: false)
            XCTAssertTrue(window.firstResponder === after)
            view.apply(frame(2, [button, field]))
            XCTAssertTrue(window.firstResponder === after)
            XCTAssertFalse(view.handlesActivation(try key(36)))
        }
    }

    func testRejectedPasteThenReturnCannotSendOrLeakCompositionBeforeTheTick() throws {
        try render { view, window in
            let target = VaporScene.Target(id: "input", epoch: 20, intent: .edit, session: "invoice")
            let node = VaporScene.Node(id: target.id, rect: CGRect(x: 32, y: 90, width: 300, height: 58),
                                       clip: bounds, style: .editor, text: "OK", role: .editor, label: "Reply",
                                       identifier: "vapor.session.input.editor", target: target)
            let accepted = frame(1, [node], focus: target.id)
            let append = NSRange(location: NSNotFound, length: 0)
            var events = [VaporScene.Input]()
            view.onInput = { [weak view] event in
                events.append(event)
                if case .draft(let address, _, _) = event { view?.rejectDraft(address) }
            }
            view.onFrame = { [weak view] in view?.apply(accepted) }
            view.apply(accepted)
            let rejected = try XCTUnwrap(view.editor?.textView)
            rejected.insertText("!", replacementRange: append)
            rejected.keyDown(with: try key(36))
            XCTAssertNil(view.editor)
            XCTAssertEqual(rejected.string, "")
            XCTAssertFalse(rejected.undoManager?.canUndo == true)
            XCTAssertEqual(events, [.draft(target, "OK!", NSRange(location: 3, length: 0))])
            view.flushFrame()
            let restored = try XCTUnwrap(view.editor?.textView)
            XCTAssertFalse(restored === rejected)
            XCTAssertTrue(window.firstResponder === restored)
            XCTAssertEqual(restored.string, "OK")
            events.removeAll()
            view.onInput = { events.append($0) }
            restored.insertText("👍", replacementRange: append)
            restored.keyDown(with: try key(36, flags: .command))
            XCTAssertEqual(events, [.draft(target, "OK👍", NSRange(location: 4, length: 0)), .submit(target)])

            restored.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: append)
            var next = node
            next.target?.session = "report"
            next.text = ""
            view.apply(frame(2, [next], changed: [node.id], focus: node.id))
            XCTAssertEqual(view.editor?.textView.hint?.string, "Reply")
            XCTAssertFalse(restored.hasMarkedText())
            XCTAssertTrue(restored.string.isEmpty)
            XCTAssertEqual(view.editor?.textView.string, "")
            XCTAssertFalse(restored === view.editor?.textView)
            XCTAssertEqual(events.count, 2)
        }
    }

    func testWrappedLinkHitsOnlyPaintedFragmentsAndSelectionCopiesTheFullDestination() throws {
        try render { view, window in
            let prefix = "Check 📰 "
            let label = "the new proof for the blue cover and each page of the illustrated field guide"
            let text = prefix + label + "."
            let address = "https://press.invalid/field-guide/cover#ink"
            let run = NSRange(location: prefix.utf16.count, length: label.utf16.count)
            let passage = VaporScene.Passage(revision: 12, text: text, runs: [
                .init(range: run, strong: true, address: address)
            ])
            var reader = VaporScene.Reader(id: "proof", epoch: 7, title: "Proofs", latest: text)
            reader.responseText = passage
            let engine = VaporScene.Engine()
            engine.resize(CGSize(width: 250, height: bounds.height), surface: .reader)
            engine.show(reader)
            let first = try view.readerFrame(engine)
            view.apply(first)
            let node = try XCTUnwrap(first.nodes.first { $0.role == .link })
            let target = try XCTUnwrap(node.target)
            let link = try XCTUnwrap(node.link)
            let element = try XCTUnwrap(view.slots[node.id]?.element)
            XCTAssertEqual(element.accessibilityRole(), .link)
            XCTAssertEqual(element.accessibilityLabel(), label)
            XCTAssertEqual(link.address, address)
            XCTAssertGreaterThan(Set(link.fragments.map(\.minY)).count, 1)
            for part in link.fragments {
                XCTAssertTrue(node.clip.contains(part))
                XCTAssertEqual(first.hit(CGPoint(x: part.midX, y: part.midY)), target)
            }
            let start = try XCTUnwrap(link.fragments.first)
            let at = CGPoint(x: start.midX, y: start.midY)
            let firstGutter = CGPoint(x: start.minX - 6, y: start.midY)
            XCTAssertTrue(node.rect.contains(firstGutter))
            XCTAssertNil(first.hit(firstGutter))
            @MainActor func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil),
                                                 modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            view.mouseDown(with: try mouse(.leftMouseDown, at))
            view.mouseUp(with: try mouse(.leftMouseUp, at))
            XCTAssertTrue(element.accessibilityPerformPress())
            XCTAssertEqual(events, [.activate(target), .activate(target)])
            XCTAssertNil(engine.input(.focus(target)))
            XCTAssertEqual(engine.input(.key(.enter)), .review(target))
            view.apply(try view.readerFrame(engine))
            for code: UInt16 in [36, 76, 49] {
                let activation = try key(code)
                XCTAssertTrue(view.handlesActivation(activation))
                view.keyDown(with: activation)
            }
            XCTAssertEqual(events, Array(repeating: .activate(target), count: 5))
            let end = try XCTUnwrap(link.fragments.last)
            let endPoint = CGPoint(x: end.midX, y: end.midY)
            view.onInput = { [weak view] event in
                XCTAssertEqual(view?.activatedFragment, end)
                events.append(event)
            }
            view.mouseDown(with: try mouse(.leftMouseDown, endPoint))
            view.mouseUp(with: try mouse(.leftMouseUp, endPoint))
            view.rightMouseDown(with: try mouse(.rightMouseDown, endPoint))
            XCTAssertNil(view.activatedFragment)
            XCTAssertEqual(events, Array(repeating: .activate(target), count: 7))
            view.onInput = { events.append($0) }
            events.removeAll()
            view.mouseDown(with: try mouse(.leftMouseDown, at))
            view.mouseDragged(with: try mouse(.leftMouseDragged, firstGutter))
            view.mouseUp(with: try mouse(.leftMouseUp, at))
            XCTAssertTrue(events.isEmpty)
            let partial = try XCTUnwrap(view.selection.value)
            XCTAssertFalse(partial.isEmpty)
            view.permitsCopy = { node, _ in node.passage === passage }
            XCTAssertTrue(view.copySelection { XCTAssertEqual($0, partial) })
            view.selectAll(nil)
            XCTAssertEqual(view.selection.value, text)
            XCTAssertTrue(view.copySelection { XCTAssertEqual($0, prefix + address + ".") })
            view.permitsCopy = nil
            XCTAssertFalse(view.copySelection { _ in XCTFail("Missing access must deny a copy") })
            view.mouseDown(with: try mouse(.leftMouseDown, at))
            view.mouseUp(with: try mouse(.leftMouseUp, at))
            events.removeAll()
            view.selectAll(nil)
            XCTAssertEqual(view.selection.value, text)
            view.permitsCopy = { _, _ in false }
            XCTAssertFalse(view.copySelection { _ in XCTFail("Private text left the retired visit") })
            XCTAssertNil(view.selection.value)

            view.mouseDown(with: try mouse(.leftMouseDown, at))
            reader.responseText = .init(revision: 13, text: text, runs: [
                .init(range: run, address: "https://press.invalid/next")
            ])
            engine.show(reader)
            XCTAssertNil(engine.input(.activate(target)))
            view.apply(try view.readerFrame(engine))
            view.mouseUp(with: try mouse(.leftMouseUp, at))
            XCTAssertTrue(events.isEmpty)
            XCTAssertFalse(element.accessibilityPerformPress())
            XCTAssertNil(element.accessibilityLabel())
            XCTAssertTrue(element.accessibilityFrame().isEmpty)
            let replacement = try XCTUnwrap(view.slots.values.first { $0.node.role == .link })
            XCTAssertEqual(replacement.node.label, label)
            XCTAssertFalse(replacement.element === element)
            XCTAssertEqual(replacement.node.link?.address, "https://press.invalid/next")
            XCTAssertEqual(view.scene?.focus, nil)
        }
    }

    func testOpeningRequestSharesOnlyItsExactMeasuredLinesUntilPaint() throws {
        try render { view, _ in
            let engine = VaporScene.Engine()
            engine.resize(bounds.size, surface: .reader)
            let request = "Check the cafe\u{301} proof before printing."
            engine.show(.init(id: "press", epoch: 1, title: "Proof", launchPrompt: request))
            let frame = try view.readerFrame(engine)
            let prompt = try XCTUnwrap(frame.nodes.first { $0.id == "prompt" })
            let layout = try XCTUnwrap(view.prepared(prompt))
            XCTAssertEqual(layout.height, prompt.rect.height)
            var changed = prompt
            changed.text = "Check the café proof before printing."
            XCTAssertEqual(changed.text, prompt.text)
            XCTAssertNil(view.prepared(changed))
            changed = prompt
            changed.rect.size.width += 1
            XCTAssertNil(view.prepared(changed))
            changed = prompt
            changed.style = .body
            XCTAssertNil(view.prepared(changed))
            changed = prompt
            changed.maxLines = 1
            XCTAssertNil(view.prepared(changed))
            changed = prompt
            changed.passage = .init(revision: 1, text: request, runs: [])
            XCTAssertNil(view.prepared(changed))
            view.apply(frame)
            XCTAssertNil(view.prepared(prompt))
            XCTAssertEqual(view.slots["prompt"]?.node.text, request)
            _ = view.measure(request, style: .request, width: prompt.rect.width)
            XCTAssertNotNil(view.prepared(prompt))
            view.apply(frame)
            XCTAssertNil(view.prepared(prompt))
            _ = view.measure(request, style: .request, width: prompt.rect.width)
            view.viewDidChangeBackingProperties()
            XCTAssertNil(view.prepared(prompt))
            _ = view.measure(request, style: .request, width: prompt.rect.width)
            view.viewDidChangeEffectiveAppearance()
            XCTAssertNil(view.prepared(prompt))
            _ = view.measure(request, style: .request, width: prompt.rect.width)
            view.palette = .init()
            XCTAssertNil(view.prepared(prompt))
            _ = view.measure(request, style: .request, width: prompt.rect.width)
            view.reset()
            XCTAssertNil(view.prepared(prompt))
        }
    }

    // spec[verify summary.pending.original] spec[verify summary.pending.accessible]
    // spec[verify session.summary.generated+2] spec[verify ui.motion.reduced]
    func testPendingTurnKeepsTheCompletedChapterAndTheNativeEditingClient() throws {
        try render { view, window in
            let engine = VaporScene.Engine()
            let request = "Which **proof**?"
            let question = VaporScene.Passage(revision: 8, text: "Which proof?", runs: [
                .init(range: NSRange(location: 6, length: 5), strong: true)
            ])
            let answer = VaporScene.Passage(revision: 9, text: "Read the proof.", runs: [
                .init(range: NSRange(location: 5, length: 9), address: "https://press.invalid/proof")
            ])
            var reader = VaporScene.Reader(id: "book", epoch: 4, title: "Cover", launchPrompt: request,
                chapter: "The cover fits.", latest: "Send a proof.", latestLabel: "Latest turn 3",
                composer: .init(epoch: 5, draft: "", canSubmit: false), hasWindowHeader: true,
                outgoing: request, speaker: "Codex", sourceLabel: "Summary", chapterTitle: "Paper weight",
                preview: .init(turn: 4, request: question, response: answer, originalRequest: request))
            reader.titleText = .init(revision: 5, text: "Paper weight", runs: [])
            reader.chapterText = .init(revision: 6, text: reader.chapter, runs: [])
            reader.responseText = .init(revision: 7, text: reader.latest, runs: [])
            let size = CGSize(width: 320, height: 640)
            window.setContentSize(size)
            engine.resize(size, surface: .reader)
            @MainActor func paint() throws {
                engine.show(reader)
                view.apply(try view.readerFrame(engine))
            }
            engine.show(reader)
            let first = try view.readerFrame(engine)
            let rich = first.nodes.filter { $0.passage != nil && $0.role == .text }
            XCTAssertEqual(rich.map(\.id), ["chapter.title", "chapter", "response", "pending.request", "pending.response"])
            for node in rich { XCTAssertNotNil(view.prepared(node), node.id) }
            view.apply(first)
            for node in rich { XCTAssertNil(view.prepared(node), node.id) }
            let order = ["chapter.title", "chapter", "speaker", "response", "pending.request",
                         "pending.status", "pending.response", "reader.inspect", "composer.editor"]
            let rects = try order.map { try XCTUnwrap(view.slots[$0]?.node.rect) }
            for (before, after) in zip(rects, rects.dropFirst()) { XCTAssertLessThan(before.maxY, after.minY) }
            XCTAssertGreaterThan(rects[4].minX, rects[6].minX)
            XCTAssertEqual(view.slots.values.filter { $0.node.text == question.text }.count, 1)
            XCTAssertNil(view.slots["prompt"])
            XCTAssertNil(view.slots["outgoing"])
            reader.launchPrompt = question.text
            reader.outgoing = ""
            try paint()
            XCTAssertEqual(view.slots["prompt"]?.node.text, question.text)
            XCTAssertEqual(view.slots["pending.status"]?.node.text, "Summarizing turn 4")
            XCTAssertNil(view.slots["pending.status"]?.artwork?.shimmer)
            let original = try XCTUnwrap(view.slots["pending.response"]?.element)
            XCTAssertEqual(original.accessibilityValue() as? String, answer.text)
            let link = try XCTUnwrap(view.slots.values.first { $0.node.role == .link })
            let address = try XCTUnwrap(link.node.target)
            XCTAssertEqual(engine.input(.activate(address)), .review(address))
            let editor = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(editor.hasMarkedText())
            let selection = editor.selectedRange()
            reader.preview = nil
            reader.chapterTitle = "Printing"
            reader.titleText = .init(revision: 10, text: "Printing", runs: [])
            reader.responseText = .init(revision: 11, text: reader.chapter, runs: [])
            reader.latest = reader.chapter
            reader.latestLabel = "Latest turn 4"
            try paint()
            XCTAssertTrue(window.firstResponder === editor && view.editor?.textView === editor)
            XCTAssertTrue(editor.hasMarkedText())
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(editor.string, "に")
            XCTAssertEqual(view.slots["chapter.title"]?.node.text, "Printing")
            XCTAssertEqual(view.slots.values.filter { $0.node.text == reader.latest }.count, 1)
            XCTAssertFalse(view.slots.keys.contains { $0.hasPrefix("pending.") })
            XCTAssertNil(original.accessibilityValue())
            XCTAssertNil(engine.input(.activate(address)))
            XCTAssertFalse(link.element?.accessibilityPerformPress() ?? false)
        }
        let mark = VaporSceneArtwork.summarizing(size: CGSize(width: 180, height: 19), ink: .labelColor)
        let shimmer = try XCTUnwrap(mark.shimmer)
        mark.setReducedMotion(false)
        XCTAssertNotNil(shimmer.animation(forKey: "vapor.summarizing"))
        mark.setReducedMotion(true)
        XCTAssertNil(shimmer.animation(forKey: "vapor.summarizing"))
    }

    // spec[verify session.summary.generated+2] spec[verify markdown.link.target-shown]
    func testWindowUsesTheSameWrapForChapterAndResponseHitsAfterEachWidthChange() throws {
        try render { view, window in
            let chapter = "Check the printer’s proof before printing the blue cover and the illustrations."
            let response = "Read the revised proof for the front and back cover, then send it to print."
            let engine = VaporScene.Engine()
            var reader = VaporScene.Reader(id: "book", epoch: 4, title: "Cover", chapter: chapter, latest: response,
                                           latestLabel: "Latest reply", hasWindowHeader: true,
                                           speaker: "Codex", sourceLabel: "Reply preview")
            reader.chapterText = .init(revision: 5, text: chapter, runs: [
                .init(range: (chapter as NSString).range(of: "printer’s proof before printing the blue cover"),
                      strong: true, address: "https://press.invalid/prior")
            ])
            reader.responseText = .init(revision: 6, text: response, runs: [
                .init(range: (response as NSString).range(of: "revised proof for the front and back cover"),
                      address: "https://press.invalid/latest")
            ])
            engine.show(reader)
            for width: CGFloat in [196, 320, 390, 560, 820, 320] {
                let size = CGSize(width: width, height: 550)
                window.setContentSize(size)
                engine.resize(size, surface: .reader)
                let frame = try view.readerFrame(engine)
                view.apply(frame)
                XCTAssertEqual(frame.nodes.filter { $0.role == .link }.count, 2)
                XCTAssertEqual(frame.nodes.filter { $0.text == response }.map(\.id), ["response"])
                let speaker = try XCTUnwrap(view.slots["speaker"]?.node)
                XCTAssertNil(view.slots["turn"])
                XCTAssertEqual(view.slots["chapter"]?.node.style, .context)
                XCTAssertLessThan(try XCTUnwrap(view.slots["chapter"]?.node.rect.maxY), speaker.rect.minY)
                XCTAssertLessThan(speaker.rect.maxY, try XCTUnwrap(view.slots["response"]?.node.rect.minY))
                for id in ["chapter", "response"] {
                    let paragraph = try XCTUnwrap(view.slots[id])
                    let source = try XCTUnwrap(paragraph.node.passage)
                    let measured = try XCTUnwrap(paragraph.layout).geometry(for: source)
                    let link = try XCTUnwrap(frame.nodes.first { $0.link?.passage === source })
                    let parts = try XCTUnwrap(measured.links[0]).map {
                        $0.offsetBy(dx: paragraph.node.rect.minX, dy: paragraph.node.rect.minY)
                    }
                    XCTAssertEqual(link.link?.fragments, parts)
                    if width == 196 { XCTAssertGreaterThan(Set(parts.map(\.minY)).count, 1) }
                    for fragment in parts {
                        XCTAssertEqual(frame.hit(.init(x: fragment.midX, y: fragment.midY)), link.target)
                    }
                    let ink = try XCTUnwrap(paragraph.clip.sublayers?.first?.sublayers?.compactMap { $0 as? CATextLayer })
                    XCTAssertFalse(ink.isEmpty)
                    XCTAssertTrue(ink.allSatisfy { $0.alignmentMode == .left && $0.truncationMode == .none })
                    XCTAssertEqual(ink.sorted { $0.frame.minY < $1.frame.minY }.compactMap {
                        ($0.string as? NSAttributedString)?.string
                    }.joined(), source.text)
                }
            }
        }
    }

    func testReadingFontAndLinkHitsChangeTogetherEvenWhenTheParagraphStaysOneLine() throws {
        try render { view, window in
            let caption = "iiiiiiiiiiiiiii"
            let passage = VaporScene.Passage(revision: 5, text: caption, runs: [
                .init(range: NSRange(location: 0, length: caption.utf16.count), address: "https://press.invalid/proof")
            ])
            var reader = VaporScene.Reader(id: "proof", epoch: 4, title: "Proof", latest: caption)
            reader.responseText = passage
            let engine = VaporScene.Engine()
            engine.resize(bounds.size, surface: .reader)
            engine.show(reader)
            @MainActor func paint() throws -> VaporScene.Frame {
                let next = try view.readerFrame(engine)
                view.apply(next)
                return next
            }
            @MainActor func paintedFont() throws -> NSFont {
                let paragraph = try XCTUnwrap(view.slots["response"])
                let layers = try XCTUnwrap(paragraph.clip.sublayers?.first?.sublayers?.compactMap { $0 as? CATextLayer })
                XCTAssertEqual(layers.count, 1)
                let line = try XCTUnwrap(layers.first)
                XCTAssertEqual(line.contentsScale, window.backingScaleFactor)
                let ink = try XCTUnwrap(line.string as? NSAttributedString)
                XCTAssertEqual(ink.string, caption)
                return try XCTUnwrap(ink.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            }
            let before = try paint()
            let old = try XCTUnwrap(before.nodes.first { $0.role == .link })
            let paragraph = try XCTUnwrap(view.slots["response"]?.node.rect)
            let original = try paintedFont()
            let wider = try XCTUnwrap(NSFont(name: "Menlo-Regular", size: original.pointSize))
            view.palette.reading = wider.fontName
            engine.appearanceChanged()
            // A repeated frame, a second palette update and a display change
            // must all leave the previous ink paired with its original target.
            view.apply(before)
            view.palette.accent = .systemBlue
            view.viewDidChangeBackingProperties()
            view.viewDidChangeEffectiveAppearance()
            XCTAssertEqual(try paintedFont().fontName, original.fontName)
            XCTAssertEqual(view.slots[old.id]?.node.rect, old.rect)
            let after = try paint()
            let current = try XCTUnwrap(view.slots[old.id]?.node)
            XCTAssertEqual(after.revision, before.revision + 1)
            XCTAssertEqual(view.slots["response"]?.node.rect, paragraph)
            XCTAssertGreaterThan(current.rect.maxX, old.rect.maxX)
            let point = CGPoint(x: (old.rect.maxX + current.rect.maxX) / 2, y: current.rect.midY)
            XCTAssertNil(before.hit(point))
            XCTAssertEqual(after.hit(point), current.target)
            XCTAssertEqual(try paintedFont().fontName, wider.fontName)
            let layout = try XCTUnwrap(view.slots["response"]?.layout)
            let pieces = try XCTUnwrap(layout.geometry(for: passage).links[0])
            XCTAssertEqual(current.link?.fragments, pieces.map { $0.offsetBy(dx: paragraph.minX, dy: paragraph.minY) })
            view.viewDidChangeBackingProperties()
            XCTAssertEqual(try paintedFont().fontName, wider.fontName)
            view.palette.reading = nil
            engine.appearanceChanged()
            let restored = try paint()
            XCTAssertNil(restored.hit(point))
            XCTAssertEqual(try paintedFont().fontName, original.fontName)
        }
    }

    func testOneTypesetSurvivesScrollingAndClippingButNotNarrowingOrAChangedReply() throws {
        try render { view, _ in
            let text = String(repeating: "Here is the field guide.\n", count: 30) + "Blue cover"
            let range = (text as NSString).range(of: "Blue cover")
            let run = VaporScene.Passage.Run(range: range, address: "https://press.invalid/cover")
            var reader = VaporScene.Reader(id: "proof", epoch: 7, title: "Proofs", latest: text)
            reader.responseText = .init(revision: 4, text: text, runs: [run])
            let engine = VaporScene.Engine()
            engine.resize(bounds.size, surface: .reader)
            engine.show(reader)
            var layouts = 0
            @MainActor func paint() throws {
                let frame = try XCTUnwrap(engine.draw(card: { _ in nil }, typeset: { passage, style, width in
                    layouts += 1
                    return view.typeset(passage, style: style, width: width)
                }, measure: view.measure))
                view.apply(frame)
            }
            try paint()
            let link = try XCTUnwrap(view.slots.values.first { $0.node.role == .link }?.element)
            let response = try XCTUnwrap(view.slots["response"])
            var actions = 0
            view.onInput = { _ in actions += 1 }
            XCTAssertTrue(link.accessibilityPerformPress())
            XCTAssertEqual(layouts, 1)
            for step in [-160, -160, 160, 160] {
                let hadHistory = view.slots["reader.inspect"] != nil
                XCTAssertNil(engine.input(.scroll(.init(x: 50, y: 150), CGFloat(step))))
                try paint()
                XCTAssertEqual(layouts, 1)
                XCTAssertTrue(view.slots["response"] === response)
                // History leaves the clip on the first upward scroll. Its
                // button label is the only text remounted on the way back.
                let addedHistory = !hadHistory && view.slots["reader.inspect"] != nil
                XCTAssertEqual(view.textLayouts, addedHistory ? 1 : 0)
                XCTAssertFalse(link.accessibilityPerformPress())
                if step < 0 { XCTAssertFalse(view.slots.values.contains { $0.node.role == .link }) }
            }
            XCTAssertEqual(actions, 1)
            XCTAssertTrue(view.slots.values.contains { $0.node.role == .link })
            engine.resize(CGSize(width: 218, height: bounds.height), surface: .reader)
            try paint()
            XCTAssertEqual(layouts, 2)
            reader.responseText = .init(revision: 5, text: text, runs: [run])
            engine.show(reader)
            try paint()
            XCTAssertEqual(layouts, 3)
            engine.show(nil)
            try paint()
            XCTAssertFalse(view.slots.values.contains { $0.node.role == .link || $0.node.passage != nil })
        }
    }

    func testReadOnlySelectionFollowsTheClipAndExpiresOnCorrectionOrReaderReplacement() throws {
        try render { view, window in
            let address = VaporScene.Target(id: "reader", epoch: 5, intent: .action("read"), session: "one")
            var panel = VaporScene.Node(id: "reader", rect: bounds, clip: bounds, style: .panel, target: address)
            var response = VaporScene.Node(id: "response", rect: CGRect(x: 24, y: 30, width: 280, height: 140),
                                           clip: bounds, style: .body, text: "Check the quote.\nTotal: €100 👩‍💻\nCafe\u{301}",
                                           maxLines: 0, role: .text, label: "Response")
            view.apply(frame(1, [panel, response]))
            let slot = try XCTUnwrap(view.slots[response.id])
            let ax = try XCTUnwrap(slot.element)
            @MainActor func mouse(_ kind: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, count: Int = 1) throws -> NSEvent {
                let at = view.convert(NSPoint(x: x, y: y), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: at, modifierFlags: [], timestamp: 1,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                       clickCount: count, pressure: 1))
            }
            view.mouseDown(with: try mouse(.leftMouseDown, 35, 35, count: 2))
            view.mouseUp(with: try mouse(.leftMouseUp, 35, 35, count: 2))
            XCTAssertEqual(view.selection.value, "Check")
            XCTAssertEqual(ax.accessibilitySelectedText(), "Check")
            XCTAssertEqual(ax.accessibilitySelectedTextRange(), NSRange(location: 0, length: 5))
            view.mouseDown(with: try mouse(.leftMouseDown, 24, 36))
            view.mouseDragged(with: try mouse(.leftMouseDragged, 250, 57))
            view.mouseUp(with: try mouse(.leftMouseUp, 250, 57))
            XCTAssertTrue(view.selection.value?.hasPrefix("Check the quote.\nTotal: €100 👩‍💻") == true)
            view.selectAll(nil)
            var written = ""
            view.permitsCopy = { _, target in target == address }
            XCTAssertTrue(view.copySelection { written = $0 })
            XCTAssertEqual(Array(written.utf8), Array(response.text.utf8))
            response.rect.origin.y -= 9
            view.apply(frame(2, [panel, response], changed: [response.id]))
            XCTAssertEqual(view.selection.value, response.text)
            XCTAssertTrue(view.copySelection { XCTAssertEqual(Array($0.utf8), Array(response.text.utf8)) })
            XCTAssertEqual(view.textLayouts, 0)
            response.text = response.text.precomposedStringWithCanonicalMapping
            view.apply(frame(3, [panel, response], changed: [response.id]))
            XCTAssertNil(view.selection.value)
            XCTAssertNil(ax.accessibilitySelectedText())
            view.mouseDown(with: try mouse(.leftMouseDown, 40, 25, count: 2))
            XCTAssertEqual(view.selection.value, "Check")
            panel.target = .init(id: panel.id, epoch: 6, intent: .action("read"), session: "one")
            view.apply(frame(4, [panel, response], changed: [panel.id]))
            view.mouseDragged(with: try mouse(.leftMouseDragged, 120, 48))
            XCTAssertFalse(view.selection.copy { _ in XCTFail("Withdrew access") })
            XCTAssertNil(ax.accessibilityValue())
            XCTAssertNil(ax.accessibilitySelectedText())
            XCTAssertFalse(view.selection.extending)
            view.mouseDown(with: try mouse(.leftMouseDown, 42, 25, count: 2))
            view.apply(frame(5, [panel]))
            XCTAssertNil(slot.selectedRange)
            XCTAssertNil(view.selection.slot)
            XCTAssertNil(view.selection.value)
        }
    }

    func testReadingActionsPageTheLiveConversationAndExpireWhenTheSessionChanges() throws {
        try render { view, _ in
            let target = VaporScene.Target(id: "reader", epoch: 7, intent: .action("read"), session: "invoice")
            var panel = VaporScene.Node(id: "reader", rect: bounds, clip: bounds, style: .panel, target: target)
            let content = CGRect(x: 24, y: 40, width: 432, height: 120)
            let value = String(repeating: "The export is ready. ", count: 125)
            let text = VaporScene.Node(id: "response", rect: CGRect(x: 24, y: 40, width: 432, height: 2000),
                                       clip: content, style: .body, text: value, maxLines: 0, role: .text,
                                       label: "Latest reply", identifier: "vapor.reader.response")
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            view.apply(frame(1, [panel, text]))
            let reading = try XCTUnwrap(view.slots[text.id]?.element)
            XCTAssertEqual(reading.accessibilityRole(), .staticText)
            XCTAssertEqual(reading.accessibilityValue() as? String, value)
            XCTAssertFalse(reading.accessibilityPerformPress())
            let actions = try XCTUnwrap(reading.accessibilityCustomActions())
            XCTAssertEqual(actions.map(\.name), ["Scroll conversation up", "Scroll conversation down"])
            XCTAssertEqual(view.accessibilityCustomActions()?.count, 2)
            let down = try XCTUnwrap(actions.last?.handler)
            XCTAssertTrue(down())
            XCTAssertEqual(events, [.scroll(CGPoint(x: 240, y: 100), 100)])
            view.keyDown(with: try key(116))
            view.keyDown(with: try key(121))
            XCTAssertEqual(events.suffix(2), [
                .scroll(CGPoint(x: 240, y: 100), -100),
                .scroll(CGPoint(x: 240, y: 100), 100)
            ])
            panel.target?.session = "report"
            view.apply(frame(2, [panel, text], changed: ["reader"]))
            XCTAssertFalse(down())
            XCTAssertNil(reading.accessibilityValue())
            XCTAssertFalse(reading === view.slots[text.id]?.element)
            let updated = try XCTUnwrap(view.accessibilityCustomActions()?.first?.handler)
            XCTAssertTrue(updated())
            view.reset()
            XCTAssertFalse(updated())
            XCTAssertEqual(events.count, 4)
        }
    }

    func testDragCancelsClicksAndRechecksTheVisibleDestinationsOnRelease() throws {
        try render { view, window in
            let first = card()
            let source = try XCTUnwrap(first.target)
            var second = VaporScene.Node(id: "two", rect: CGRect(x: 22, y: 128, width: 208, height: 86), clip: bounds,
                                         style: .card, role: .button, label: "File the report", identifier: "vapor.grid.cell.two",
                                         target: .init(id: "two", epoch: 8, intent: .select("host:two")))
            var starts = 0
            var cancels = 0
            var hover = [VaporScene.Target?]()
            var drops = [VaporScene.Target]()
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            view.onDrag = { address, rect, _ in
                XCTAssertEqual(address, source)
                XCTAssertEqual(rect, first.rect)
                starts += 1
                return true
            }
            view.onHoverDrop = { address, _, _ in
                hover.append(address)
                return address != nil && address != source
            }
            view.onDrop = { address, _, _ in drops.append(address); return true }
            view.onCancelDrag = { cancels += 1 }
            @MainActor func mouse(_ kind: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
                let at = view.convert(NSPoint(x: 50, y: y), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: at, modifierFlags: [], timestamp: 1,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                       clickCount: 1, pressure: 1))
            }
            let down = try mouse(.leftMouseDown, y: 44)
            let move = try mouse(.leftMouseDragged, y: 168)
            let up = try mouse(.leftMouseUp, y: 168)
            view.apply(frame(1, [first, second]))
            view.mouseDown(with: down)
            view.mouseDragged(with: try mouse(.leftMouseDragged, y: 46))
            XCTAssertEqual(starts, 0)
            view.mouseDragged(with: move)
            view.mouseDragged(with: try mouse(.leftMouseDragged, y: 124))
            XCTAssertEqual(hover, [second.target, nil])
            second.enabled = false
            view.apply(frame(2, [first, second], changed: ["two"]))
            view.mouseUp(with: up)
            XCTAssertEqual(cancels, 1)
            XCTAssertTrue(drops.isEmpty)
            second.enabled = true
            view.apply(frame(3, [first, second], changed: ["two"]))
            view.mouseDown(with: down)
            view.mouseDragged(with: move)
            view.mouseUp(with: up)
            XCTAssertEqual(drops, [try XCTUnwrap(second.target)])
            view.mouseDown(with: down)
            view.mouseDragged(with: move)
            view.keyDown(with: try key(53))
            view.mouseUp(with: up)
            view.mouseDown(with: down)
            view.mouseDragged(with: move)
            view.apply(frame(4, [card(19), second], changed: ["one"]))
            view.mouseUp(with: up)
            XCTAssertEqual(starts, 4)
            XCTAssertEqual(cancels, 3)
            XCTAssertEqual(drops.count, 1)
            XCTAssertEqual(events, Array(repeating: .focus(source), count: 4))
        }
    }

    func testExternalDropRechecksSourceOnReleaseAndCannotEscapeTheWindow() throws {
        try render { view, window in
            let container = NSView(frame: bounds)
            window.contentView = container
            container.addSubview(view)
            view.frame = CGRect(x: 0, y: 0, width: 320, height: 280)
            var cancellations = 0
            var phases = [Bool]()
            var stale = false
            var accept = true
            view.onInput = { event in if case .activate = event { XCTFail("A drag cannot become a click") } }
            view.onDrag = { _, _, _ in true }
            view.onCancelDrag = { cancellations += 1 }
            let replacement = frame(2, [card(2)], changed: ["one"])
            view.onExternalDrag = { [weak view] point, release in
                XCTAssertEqual(point, CGPoint(x: 360, y: 40))
                phases.append(release)
                if stale { view?.apply(replacement) }
                return accept
            }
            @MainActor func mouse(_ kind: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
                let at = view.convert(NSPoint(x: x, y: 40), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: at, modifierFlags: [], timestamp: 1,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                       clickCount: 1, pressure: 1))
            }
            let begin = try mouse(.leftMouseDown, 52)
            let peer = try mouse(.leftMouseDragged, 360)
            let end = try mouse(.leftMouseUp, 360)
            view.apply(frame(1, [card()]))
            view.mouseDown(with: begin)
            view.mouseDragged(with: peer)
            view.mouseUp(with: end)
            XCTAssertEqual(phases, [false, false, true])
            XCTAssertEqual(cancellations, 0)
            phases.removeAll()
            view.mouseDown(with: begin)
            view.mouseDragged(with: peer)
            stale = true
            view.mouseUp(with: end)
            XCTAssertEqual(phases, [false, false])
            XCTAssertEqual(cancellations, 1)
            stale = false
            accept = false
            view.mouseDown(with: begin)
            view.mouseDragged(with: peer)
            view.mouseUp(with: end)
            XCTAssertEqual(phases, [false, false, false])
            XCTAssertEqual(cancellations, 2)
            view.mouseDown(with: begin)
            view.mouseDragged(with: try mouse(.leftMouseDragged, 520))
            view.mouseUp(with: end)
            XCTAssertEqual(phases, [false, false, false])
            XCTAssertEqual(cancellations, 3)
        }
    }

    func testContextClickThroughEllipsisNeedsTheCurrentUnderlyingCard() throws {
        try render { view, window in
            let row = card()
            let address = try XCTUnwrap(row.target)
            let button = VaporScene.Node(id: "menu", rect: CGRect(x: 94, y: 16, width: 28, height: 28), clip: bounds,
                                         style: .button, text: "…", role: .button, label: "Actions",
                                         target: .init(id: "menu", epoch: 1, intent: .action("menu"), session: "host:one"))
            view.apply(frame(1, [row, button]))
            let point = CGPoint(x: 100, y: 22)
            XCTAssertEqual(view.scene?.hit(point), button.target)
            var events = [VaporScene.Input]()
            view.onInput = { events.append($0) }
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(point, to: nil),
                                                       modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber,
                                                       context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            view.rightMouseDown(with: click)
            XCTAssertEqual(events, [.context(address, point)])
            view.apply(frame(2, [card(2), button], changed: [row.id]))
            view.rightMouseDown(with: click)
            XCTAssertEqual(events, [.context(address, point)])
        }
    }

    func testLiveReplyPreservesExternalFocusUntilTheEditorIsRequestedAgain() throws {
        try render { view, window in
            let target = VaporScene.Target(id: "input", epoch: 20, intent: .edit, session: "invoice")
            let node = VaporScene.Node(id: target.id, rect: CGRect(x: 32, y: 90, width: 300, height: 58),
                                       clip: bounds, style: .editor, text: "Hi", role: .editor, label: "Reply",
                                       identifier: "vapor.session.input.editor", target: target)
            view.apply(frame(1, [node], focus: target.id))
            let editor = try XCTUnwrap(view.editor?.textView)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(window.makeFirstResponder(view))
            view.apply(frame(2, [node, card()], changed: ["one"], focus: target.id))
            XCTAssertTrue(window.firstResponder === view)
            view.apply(frame(3, [node]))
            view.apply(frame(4, [node], focus: target.id))
            XCTAssertTrue(window.firstResponder === editor)
            let height = view.measure("Line", style: .editor, width: 270)
            XCTAssertEqual(view.measure("Line\n", style: .editor, width: 270), 2 * height)
        }
    }

    func testHoverTracksTheMenuOwnedByTheCardAndReleasesOnMovementOrReset() throws {
        try render { view, window in
            var changes = [VaporScene.Target?]()
            view.onHover = { changes.append($0) }
            @MainActor func hover(_ x: CGFloat) throws {
                let at = view.convert(NSPoint(x: x, y: 44), to: nil)
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [],
                                                            timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                                            eventNumber: 1, clickCount: 0, pressure: 0))
                view.mouseMoved(with: event)
            }
            var row = card()
            let menu = VaporScene.Node(id: "actions", rect: CGRect(x: 175, y: 30, width: 28, height: 28),
                                       clip: bounds, style: .button, text: "…", role: .button, label: "Actions",
                                       target: .init(id: "actions", epoch: 1, intent: .action("menu"), session: "host:one"))
            view.apply(frame(1, [row]))
            try hover(50)
            try hover(60)
            view.apply(frame(2, [row, menu], changed: [menu.id]))
            try hover(182)
            XCTAssertEqual(changes, [row.target, menu.target])
            view.apply(frame(3, [row]))
            try hover(60)
            row.rect.origin.y -= 8
            view.apply(frame(4, [row], changed: [row.id]))
            try hover(60)
            view.reset()
            XCTAssertEqual(changes, [row.target, menu.target, nil, row.target, nil, row.target, nil])
        }
    }

    private final class WheelSink: NSScrollView {
        var events = [NSEvent]()
        override func scrollWheel(with event: NSEvent) { events.append(event) }
    }

    func testSectionForwardsOneUnmodifiedWheelToItsScrollView() throws {
        try render { view, window in
            let sink = WheelSink(frame: bounds)
            window.contentView = sink
            sink.documentView = view
            view.passesWheelToViewport = true
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                             wheel1: -14, wheel2: 0, wheel3: 0))
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            view.onInput = { _ in XCTFail("Only the outer viewport moves") }
            view.scrollWheel(with: event)
            XCTAssertEqual(sink.events.count, 1)
            XCTAssertTrue(sink.events.first === event)
        }
    }

    func testCardArtworkIsRetainedAcrossMotionAndNeverInterceptsClicksOrVoice() throws {
        try render { view, _ in
            var renders = [VaporScene.Ornament]()
            view.makeArtwork = { ornament, size, _, _ in
                renders.append(ornament)
                let layer = CALayer()
                layer.frame = CGRect(origin: .zero, size: size)
                return VaporSceneArtwork(layer: layer)
            }
            let row = card()
            let avatar = VaporScene.Ornament.avatar(id: "one", status: "working", topic: 3, slot: 1)
            var picture = VaporScene.Node(id: "icon", rect: CGRect(x: 34, y: 22, width: 25.5, height: 25.5),
                                          clip: bounds, style: .label, ornament: avatar)
            view.apply(frame(1, [row, picture]))
            let original = try XCTUnwrap(view.slots[picture.id]?.artwork?.layer)
            XCTAssertEqual(view.scene?.hit(CGPoint(x: 38, y: 28)), row.target)
            XCTAssertEqual(view.accessibilityChildren()?.count, 1)
            XCTAssertNil(view.slots[picture.id]?.element)
            picture.rect.origin.y -= 6
            picture.clip.origin.y = 18
            view.apply(frame(2, [row, picture], changed: [picture.id]))
            XCTAssertTrue(view.slots[picture.id]?.artwork?.layer === original)
            XCTAssertEqual(renders, [avatar])
            let alert = VaporScene.Ornament.avatar(id: "one", status: "needsYou", topic: 3, slot: 1)
            picture.ornament = alert
            view.apply(frame(3, [row, picture], changed: [picture.id]))
            XCTAssertEqual(renders, [avatar, alert])
            XCTAssertNil(original.superlayer)
            XCTAssertTrue(view.slots[picture.id]?.artwork?.layer !== original)
            picture.ornament = nil
            view.apply(frame(4, [row, picture], changed: [picture.id]))
            XCTAssertNil(view.slots[picture.id]?.artwork)
            XCTAssertEqual(view.textLayouts, 0)
        }
    }

    // spec[ref session.grid.scale]
    func testSectionAlignmentDoesNotQueueTheSameSizeAgain() throws {
        try render { root, _ in
            root.clipsToBounds = true
            let section = SessionSceneClip(frame: bounds)
            root.addSubview(section)
            let view = section.viewport
            var requested = [CGSize]()
            view.enqueueFrame = { [weak section] _ in
                if let section { requested.append(section.nextFrame.size) }
            }
            var followUp = false
            view.onFrame = { [weak section] in
                guard let section else { return }
                _ = section.align()
                if followUp { section.viewport.requestFrame() }
            }
            defer {
                view.enqueueFrame = nil
                view.onFrame = nil
            }
            view.requestFrame()
            view.flushFrame()
            XCTAssertEqual(view.frame, bounds)
            XCTAssertFalse(view.frameRequested)
            requested.removeAll()

            for y: CGFloat in [15, 30, 45, 30, 15, 0] {
                section.setFrameOrigin(.init(x: 0, y: y))
                view.requestFrame()
                let next = section.nextFrame
                XCTAssertEqual(next.height, bounds.height - y)
                XCTAssertEqual(requested, [next.size])
                view.flushFrame()
                XCTAssertEqual(view.frame, next)
                XCTAssertFalse(view.frameRequested)
                requested.removeAll()
            }

            // A separate update during the same tick must survive placement.
            section.setFrameOrigin(.init(x: 0, y: 15))
            followUp = true
            view.requestFrame()
            view.flushFrame()
            XCTAssertTrue(view.frameRequested)
            followUp = false
            view.flushFrame()
            XCTAssertFalse(view.frameRequested)
            view.setFrameSize(.init(width: 300, height: 40))
            XCTAssertTrue(view.frameRequested)
        }
    }

    func testRateFitsTheDisplayAndLeavesUnknownRatesToTheSystem() {
        for hz in [nil, -1, 0, 24, 59, 60, 90, 120, 144, 240] as [Int?] {
            let rates = VaporSceneView.frameRates(maximum: hz)
            guard let hz, hz > 0 else {
                XCTAssertEqual(rates, .default)
                continue
            }
            XCTAssertEqual(rates.minimum, Float(min(hz, 60)))
            XCTAssertEqual(rates.maximum, Float(min(hz, 120)))
            XCTAssertEqual(rates.preferred, rates.maximum)
        }
    }

    func testChangingDisplaysPreservesQueuedWorkAndLeavesAnIdleLinkAsleep() throws {
        try render { view, window in
            var frames = 0
            view.onFrame = { frames += 1 }
            view.requestFrame()
            let clock = try XCTUnwrap(view.clock)
            let expected = VaporSceneView.frameRates(maximum: window.screen?.maximumFramesPerSecond)
            let other = VaporSceneView.frameRates(maximum: expected.maximum == 60 ? 120 : 60)
            let center = NotificationCenter.default
            clock.preferredFrameRateRange = other
            center.post(name: NSWindow.didChangeScreenNotification, object: window)
            XCTAssertTrue(clock === view.clock)
            XCTAssertEqual(clock.preferredFrameRateRange, expected)
            XCTAssertFalse(clock.isPaused)
            XCTAssertTrue(view.frameRequested)
            XCTAssertEqual(frames, 0)
            view.flushFrame()
            XCTAssertEqual(frames, 1)
            clock.preferredFrameRateRange = other
            center.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApplication.shared)
            XCTAssertEqual(clock.preferredFrameRateRange, expected)
            XCTAssertTrue(clock.isPaused)
            XCTAssertFalse(view.frameRequested)
            view.reset()
            center.post(name: NSWindow.didChangeScreenNotification, object: window)
            XCTAssertNil(view.clock)
            XCTAssertFalse(view.frameRequested)
            view.requestFrame()
            let replacement = try XCTUnwrap(view.clock)
            XCTAssertFalse(clock === replacement)
            XCTAssertEqual(replacement.preferredFrameRateRange, expected)
            view.flushFrame()
            XCTAssertEqual(frames, 2)
        }
    }

    func testDemandCoalescesAndReentrantInputRequestsTheFollowingFrame() throws {
        try render { view, _ in
            var ticks = 0
            view.onFrame = { [weak view] in
                ticks += 1
                if ticks == 1 { view?.requestFrame() }
            }
            for _ in 0..<100 { view.requestFrame() }
            view.flushFrame()
            XCTAssertEqual(ticks, 1)
            XCTAssertTrue(view.frameRequested)
            view.flushFrame()
            view.flushFrame()
            XCTAssertFalse(view.frameRequested)
            XCTAssertEqual(ticks, 2)
            view.setFrameSize(NSSize(width: 440, height: 284))
            view.setFrameSize(NSSize(width: 440, height: 284))
            view.flushFrame()
            XCTAssertEqual(ticks, 3)
            view.requestFrame()
            view.reset()
            view.flushFrame()
            XCTAssertEqual(ticks, 3)
        }
    }
}
