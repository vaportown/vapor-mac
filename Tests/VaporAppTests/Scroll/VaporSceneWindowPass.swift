// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

/// Observe only the mounted surfaces the workload already visits. The reader
/// may have drawn before its first visit. Record that boundary for each view.
@MainActor
private final class WindowPresentations {
    @MainActor
    private final class Surface {
        weak var view: VaporSceneView?
        let role: String
        let previousMode: Bool
        let attached = CACurrentMediaTime()
        var frames = [SceneMetalDisplay.Receipt]()

        init(_ view: VaporSceneView) {
            self.view = view
            role = view.superview is SessionSceneClip ? "grid" : "reader"
            previousMode = view.drawsOnDisplay
            view.drawsOnDisplay = true
            frames.reserveCapacity(32)
            view.didPresent = { [weak self] frame in self?.frames.append(frame) }
        }
    }

    private var surfaces = [Surface]()
    var start: CFTimeInterval?
    var end: CFTimeInterval?

    func observe(_ view: VaporSceneView) {
        guard !view.isDecoration, view.didPresent == nil else { return }
        surfaces.append(Surface(view))
    }

    func detach() {
        for surface in surfaces {
            surface.view?.didPresent = nil
            surface.view?.drawsOnDisplay = surface.previousMode
        }
        surfaces.removeAll()
    }

    func add(to result: inout [String: Any], at cutoff: CFTimeInterval = CACurrentMediaTime()) {
        guard let start, let end else { return XCTFail("Missing Sessions window observation interval") }
        func milliseconds(_ time: CFTimeInterval) -> Double { (time - start) * 1_000 }
        var measured = false
        var observations = [[String: Any]]()
        for (index, surface) in surfaces.enumerated() {
            var frames = [[String: Any]]()
            // Don't fold idle callbacks or requests from the drain into the sweep.
            for frame in surface.frames where start <= frame.requested && frame.requested <= end {
                var entry: [String: Any] = [
                    "revision": frame.revision, "outcome": frame.outcome.rawValue,
                    "requestedAtMs": milliseconds(frame.requested), "drawnAtMs": milliseconds(frame.drawn)
                ]
                if frame.target > 0 { entry["targetAtMs"] = milliseconds(frame.target) }
                if frame.displayed > 0 {
                    entry["displayedAtMs"] = milliseconds(frame.displayed)
                    if frame.outcome == .displayed { measured = true }
                }
                frames.append(entry)
            }
            observations.append(["id": index + 1, "role": surface.role,
                                 "attachedAtMs": milliseconds(surface.attached), "frames": frames])
        }
        result["presentationMeasured"] = measured
        result["presentations"] = ["version": 1, "captureEndMs": milliseconds(cutoff),
                                   "surfaces": observations] as [String: Any]
    }
}

/// Exercise the application mount as well as the isolated frame cost probe.
/// spec[ref session.grid.scale]
/// One click, one reader visit and one editable field. The reply can already
/// be on screen when the host read returns, or arrive in the same frame.
private struct ReaderOpening {
    var start: Double?
    var narrowed: Double?
    private var mounted: Double?
    private var visit: UInt64?
    private var frame: Double?
    private var reply: Double?
    private var offer: Double?
    private(set) var installed: (time: Double, field: UInt64)?
    private var invalid = false

    mutating func mount(at time: Double) {
        if mounted != nil || start == nil || visit != nil { invalid = true }
        mounted = time
    }

    mutating func read(_ epoch: UInt64, at time: Double) {
        if offer != nil || (visit != nil && visit != epoch) { invalid = true }
        visit = epoch
        offer = time
    }

    mutating func applied(_ epoch: UInt64, response: Bool, editor: UInt64?, at time: Double) {
        if visit != nil && visit != epoch { invalid = true }
        visit = epoch
        if frame == nil { frame = time }
        if response && reply == nil { reply = time }
        if let editor, installed == nil { installed = (time, editor) }
    }

    func receipt(visit epoch: UInt64, field: UInt64, at end: Double) -> [String: Double]? {
        guard !invalid, visit == epoch, let start, let mounted, let frame, let reply, let offer,
              let installed, installed.field == field, start <= mounted, mounted <= frame, frame <= reply,
              mounted <= offer, max(offer, frame) <= installed.time, max(reply, installed.time) <= end else {
            return nil
        }
        var stamps = ["mountedMs": mounted, "frameAppliedMs": frame, "responseAppliedMs": reply,
                      "offerReadMs": offer, "editorInstalledMs": installed.time]
        if let narrowed, start <= narrowed && narrowed <= end { stamps["gridNarrowedMs"] = narrowed }
        return stamps.mapValues { ($0 - start) * 1_000 }
    }
}

/// Charge nested calls once per observer. Window work can contain document
/// work, so keep their totals separate at the same reader timestamps.
@MainActor
private final class OpeningWork<Stage: Hashable & CaseIterable & RawRepresentable> where Stage.RawValue == String {
    private struct Counter {
        var calls = 0
        var nanos: UInt64 = 0
    }

    private let clock: () -> UInt64
    private var previous: UInt64 = 0
    private var stack = [Stage]()
    private var totals = Dictionary(uniqueKeysWithValues: Stage.allCases.map { ($0, Counter()) })
    private var samples = [String: [Stage: Counter]]()

    init(clock: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }) {
        self.clock = clock
    }

    private func accrue() {
        let cpu = clock()
        if let stage = stack.last, cpu >= previous { totals[stage]?.nanos += cpu - previous }
        previous = cpu
    }

    func begin(_ work: Stage) {
        accrue()
        stack.append(work)
        totals[work]?.calls += 1
    }

    func end() {
        accrue()
        stack.removeLast()
    }

    func sample(_ event: String) {
        accrue()
        samples[event] = totals
    }

    var receipt: [String: [String: [String: Any]]] {
        samples.mapValues { sample in
            Dictionary(uniqueKeysWithValues: sample.map { stage, counter in
                (stage.rawValue, ["calls": counter.calls, "cpuMs": Double(counter.nanos) / 1_000_000] as [String: Any])
            })
        }
    }
}

extension OpeningWork: VaporDocumentObserver where Stage == VaporDocumentWork {}

/// Main-thread CPU since the synthetic click, in callback order. Events
/// can nest. Only matching begin/end marks delimit a measured operation.
@MainActor
private final class OpeningLayoutTrace {
    private let clock: () -> UInt64
    private var events = [(name: String, cpu: UInt64)]()
    private var dropped = 0
    private var finished = false

    init(clock: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }) {
        self.clock = clock
        events.reserveCapacity(128)
    }

    func record(_ name: String) {
        guard !finished else { return }
        finished = name == "editor"
        guard events.count < 127 || finished else { dropped += 1; return }
        events.append((name, clock()))
    }

    // A SwiftUI Layout may be called on a worker. Its CPU clock has a
    // different origin and dispatching to the main thread would add work.
    nonisolated func observe(_ name: String) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { record(name) }
    }

    var receipt: [String: Any] {
        let start = events.first?.cpu ?? 0
        let trace = events.map { ["name": $0.name, "cpuMs": Double($0.cpu - start) / 1_000_000] as [String: Any] }
        return ["version": 1, "dropped": dropped, "events": trace]
    }
}

/// Observe the existing window host without forcing a layout pass. An editor
/// can arrive during either callback, so balance calls on the original meter.
@MainActor
private final class WindowHost: NSHostingView<AnyView> {
    enum Work: String, CaseIterable { case constraints, layout }
    weak var meter: OpeningWork<Work>?
    weak var trace: OpeningLayoutTrace?

    override func updateConstraints() {
        let observer = meter
        observer?.begin(.constraints)
        super.updateConstraints()
        observer?.end()
    }

    override func layout() {
        let observer = meter
        observer?.begin(.layout)
        trace?.record("hostLayoutBegin")
        super.layout()
        trace?.record("hostLayoutEnd")
        observer?.end()
    }
}

/// Preserve one lag index per wheel step. Record the bounds of each late
/// section so a shrinking clip can be distinguished from an uncovered edge.
private struct WindowClipLag {
    private(set) var indices = [Int]()
    private var samples = [(step: Int, section: Int, visible: CGRect, viewport: CGRect, hasButton: Bool)]()

    mutating func observe(step: Int, section: Int, visible: CGRect, viewport: CGRect, hasButton: Bool) {
        guard !visible.isEmpty,
              viewport.minY != visible.minY || viewport.height != visible.height || !hasButton else { return }
        if indices.last != step { indices.append(step) }
        samples.append((step, section, visible, viewport, hasButton))
    }

    // Build JSON only after the timed sweep.
    var details: [[String: Any]] {
        samples.map { sample in
            ["step": sample.step, "section": sample.section, "hasButton": sample.hasButton,
             "visibleTop": Double(sample.visible.minY), "visibleHeight": Double(sample.visible.height),
             "viewportTop": Double(sample.viewport.minY), "viewportHeight": Double(sample.viewport.height)]
        }
    }
}

/// Only the existing opt-in display job supplies a visible window. Never
/// force a layout or a frame inside a timed display callback.
@MainActor
final class VaporSceneWindowPass: NSObject {
    private enum Failure: Error { case display, selection, editor, wheel, timeout }
    private let fixture: SnapshotRenderer.SceneFixture
    private let host: WindowHost
    private let model: MainWindowModel
    private let cadence: ScrollCadence
    private var idle = ScrollTimings()
    private var timings = ScrollTimings()
    private var targets = ScrollTargets(count: 64)
    private let draft = ["Please ", "extend ", "the sky."]
    private var reader: VaporSceneView?
    private var editor: VaporSceneEditor?
    private var list: NSScrollView?
    private var grid = [SessionSceneClip]()
    private var card: VaporSceneView?
    private var events = [NSEvent]()
    private var action = [String]()
    private var wheelEvents = [NSEvent]()
    private var positions = [CGFloat]()
    private var clipLag = WindowClipLag()
    private var firstReply = false
    private var changedReply = false
    private var visible = true
    private var finished = false
    private var failure: Error?
    private var icons = Set<String>()
    private var marks = Set<String>()
    private var pulses = 0
    private var selectionCost: Double?
    private var inputCost: Double?
    private var replyCost: Double?
    private var mountAt: Int?
    private var editedAt: Int?
    private var wheelAt: Int?
    private var presentations: WindowPresentations?
    private var readerOpening = ReaderOpening()
    private var readerReady: (visit: UInt64, field: UInt64, at: Double)?
    private weak var observedDriver: SessionReaderDriver?
    private weak var observedEditor: VaporSceneEditor?
    private weak var observedGrid: VaporOverlayScrollView?
    private weak var observedComposer: VaporComposerScrollView?
    private let trace = OpeningLayoutTrace()
    private let gridDocument = OpeningWork<VaporDocumentWork>()
    private let hostWork = OpeningWork<WindowHost.Work>()
    private var gridWidth: CGFloat = 0
#if DEBUG
    private let counts = SessionGridMeasurement()
    private let opening = SessionOpenWork()
    private var firstCallback: SessionOpenWork.Sample?
    private var mounted: SessionOpenWork.Sample?

    private func stopTracing() {
        if SessionGridMeasurement.active === counts { SessionGridMeasurement.active = nil }
        counts.opening = nil
    }

    private func attribution(_ work: SessionOpenWork.Sample, _ cpu: Double) -> [String: Any] {
        let total = Double(work.nanos.values.reduce(0, +)) / 1_000_000
        return ["cpuMs": cpu, "stagesMs": work.nanos.mapValues { Double($0) / 1_000_000 },
                "calls": work.calls, "otherMs": cpu - total]
    }
#endif

    fileprivate init(window: NSWindow, cadence: ScrollCadence) throws {
        let scene = try SnapshotRenderer.SceneFixture()
        fixture = scene
        self.cadence = cadence
        var current: MainWindowModel?
        let root = scene.window { model, _ in
            model.density = .standard
            model.request(.list(clearSelection: true), store: scene.store)
            current = model
        }
        guard let current else { scene.close(); throw Failure.selection }
        model = current
        host = WindowHost(rootView: AnyView(root.environment(\.accessibilityEnabled, false)))
        super.init()
        model.observeReaderMount = { [weak self] driver, id in
            guard let self, id == fixture.selected else { return }
            observe(driver)
        }
        do {
            for delta: Int32 in [-15, 15] {
                let raw = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                               wheelCount: 2, wheel1: delta, wheel2: 0, wheel3: 0))
                let wheel = try XCTUnwrap(NSEvent(cgEvent: raw))
                wheelEvents += Array(repeating: wheel, count: 12)
            }
        } catch {
            fixture.close()
            throw error
        }
        MainWindowController.configureContent(host)
        host.frame = NSRect(origin: .zero, size: ReaderDisplayPass.size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    fileprivate func detach() {
#if DEBUG
        stopTracing()
#endif
        model.observeReaderMount = nil
        stopLayoutTrace()
        host.meter = nil
        if observedGrid?.documentObserver === gridDocument { observedGrid?.documentObserver = nil }
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: observedGrid)
        presentations?.detach()
        host.window?.contentView = nil
        fixture.close()
    }

    private func stopLayoutTrace() {
        model.observeReaderLayout = nil
        host.trace = nil
        if let observedComposer {
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: observedComposer)
        }
    }

    private func sampleOpening(_ event: String) {
        gridDocument.sample(event)
        hostWork.sample(event)
        trace.record(event)
    }

    /// Wrap only this fixture's existing callback. Applying a frame includes
    /// installing the text view and accessibility children, before presentation.
    private func observe(_ driver: SessionReaderDriver) {
        readerOpening.mount(at: CACurrentMediaTime())
        sampleOpening("mount")
        observedDriver = driver
        guard let view = driver.view, let draw = view.onFrame else { return }
        driver.bindings.observeOfferRead = { [weak self] visit in
            self?.readerOpening.read(visit, at: CACurrentMediaTime())
        }
        view.onFrame = { [weak self, weak driver, weak view] in
            draw()
            let now = CACurrentMediaTime()
            guard let self, let driver, let view, driver.view === view,
                  let window = view.window, window === host.window,
                  let target = view.slots["reader"]?.node.target, target.session == fixture.selected,
                  let current = driver.engine.reader, current.epoch == target.epoch else { return }
            let reply = view.slots["response"]?.node.text == fixture.latest
            var editor: UInt64?
            if let live = view.editor, live.target.session == target.session,
               live.target.epoch == current.composer?.epoch, live.textView.window === window, live.textView.isEditable {
                if readerOpening.installed == nil {
                    guard let observedGrid, observedGrid.window === window,
                          observedGrid.documentObserver === gridDocument, host.meter === hostWork else {
                        failure = Failure.display
                        finished = true
                        return
                    }
                    observedEditor = live
                    sampleOpening("editor")
                    stopLayoutTrace()
                    host.meter = nil
                    observedGrid.documentObserver = nil
                }
                editor = live.target.epoch
            }
            readerOpening.applied(target.epoch, response: reply, editor: editor, at: now)
            if reply && editor != nil { view.onFrame = draw }
        }
    }

    @objc private func gridResized(_ note: Notification) {
        guard readerOpening.start != nil, readerOpening.narrowed == nil,
              let grid = observedGrid, grid.frame.width > 0, grid.frame.width < gridWidth else { return }
        readerOpening.narrowed = CACurrentMediaTime()
        if readerOpening.installed == nil { sampleOpening("narrow") }
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: grid)
    }

    @objc private func composerResized(_ note: Notification) {
        if readerOpening.start != nil { trace.record("promptFrame") }
    }

    private func surfaces(in parent: NSView) -> [VaporSceneView] {
        if readerOpening.start == nil, observedComposer == nil, let composer = parent as? VaporComposerScrollView {
            observedComposer = composer
        }
        if let view = parent as? VaporSceneView {
            presentations?.observe(view)
            return [view]
        }
        return parent.subviews.flatMap(surfaces)
    }

    /// Flatten the initial hierarchy and create events before measuring the
    /// selection. Both events use the same captured hit on this window.
    private func prepare() throws -> Bool {
        let key = VaporScene.Card.key(fixture.selected)
        guard let window = host.window, model.panelSelection == nil,
              fixture.store.summaries.summary(fixture.task)?.latest.summary == fixture.latest else { return false }
        let views = surfaces(in: host)
        guard let view = views.first(where: { $0.slots[key] != nil }),
              let picked = view.slots[key], picked.element?.isAccessibilityEnabled() == true,
              let target = picked.node.target, target.intent == .select(fixture.selected) else { return false }
        let point = CGPoint(x: picked.clip.frame.midX, y: picked.clip.frame.midY)
        guard view.visibleRect.contains(point), view.scene?.hit(point) == target else { return false }
        let location = view.convert(point, to: nil)
        events = try [NSEvent.EventType.leftMouseDown, .leftMouseUp].map {
            try XCTUnwrap(NSEvent.mouseEvent(with: $0, location: location, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                           clickCount: 1, pressure: 1))
        }
        for scene in views {
            for slot in scene.slots.values where slot.artwork != nil {
                switch slot.node.ornament {
                case .avatar: icons.insert("avatar")
                case .provider: icons.insert("provider")
                case .chip: icons.insert("chip")
                case .mark: icons.insert("mark")
                case .card(let status, _, _): marks.insert(status)
                case nil: break
                }
                if let pulse = slot.artwork?.pulse {
                    XCTAssertEqual(pulse.animation(forKey: "vapor.launching") != nil, !scene.reducedMotion)
                    if !scene.reducedMotion { pulses += 1 }
                }
            }
        }
        guard let grid = view.enclosingScrollView as? VaporOverlayScrollView else { return false }
        observedGrid = grid
        gridWidth = grid.frame.width
        if let observedComposer, observedComposer.postsFrameChangedNotifications {
            NotificationCenter.default.addObserver(self, selector: #selector(composerResized),
                                                   name: NSView.frameDidChangeNotification, object: observedComposer)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(gridResized),
                                               name: NSView.frameDidChangeNotification, object: grid)
        card = view
        return true
    }

    @objc private func tick(_ link: CADisplayLink) {
        do { try step(target: link.targetTimestamp) }
        catch { failure = error; finished = true }
        if finished { link.invalidate() }
    }

    private func step(target: CFTimeInterval) throws {
        guard !finished else { return }
        let now = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        guard let window = host.window else { throw Failure.display }
        visible = visible && window.occlusionState.contains(.visible)
        if card == nil {
            guard try prepare() else { return }
            return
        }
        if idle.intervals.count < ReaderDisplayPass.idleCount {
            idle.sample(at: now, cpu: cpu)
            guard idle.intervals.count == ReaderDisplayPass.idleCount else { return }
        }
        timings.sample(at: now, cpu: cpu)
        let index = timings.intervals.count
#if DEBUG
        if index == 0 {
            guard SessionGridMeasurement.active == nil else { throw Failure.display }
            counts.opening = opening
            SessionGridMeasurement.active = counts
        } else if index == 1 {
            firstCallback = opening.sample(at: cpu)
        }
#endif
        if index > 0, model.selection != fixture.selected || model.panelSelection != fixture.selected {
            throw Failure.selection
        }
        if let editor {
            guard let reader, reader.window === window, reader.editor === editor,
                  editor.textView.string == draft.joined(), window.firstResponder === editor.textView else {
                throw Failure.editor
            }
        }
        if let list, let wheelAt {
            guard list.window === window else { throw Failure.wheel }
            let step = index - wheelAt
            positions.append(list.contentView.bounds.minY)
            // A display link can run ahead of the section callback. Preserve
            // that ordering as evidence rather than forcing an update here.
            var sawVisibleSection = false
            for (offset, section) in grid.enumerated() {
                // A discarded section can have an empty visibleRect. Do not
                // count a detached grid or an empty sample as a timely paint.
                guard section.window === window, section.enclosingScrollView === list,
                      section.viewport.superview === section else { throw Failure.wheel }
                let rect = section.visibleRect.intersection(section.bounds)
                guard !rect.isEmpty else { continue }
                sawVisibleSection = true
                let view = section.viewport
                clipLag.observe(step: step, section: offset + 1, visible: rect, viewport: view.frame,
                                hasButton: view.slots.values.contains { $0.node.role == .button })
            }
            guard sawVisibleSection else { throw Failure.wheel }
            if step == wheelEvents.count {
                presentations?.end = now
                finished = true
                return
            }
        }
        let move = targets.begin(at: now, target: target)
        defer { targets.finish(move, at: CACurrentMediaTime()) }
        if index == 0 {
            guard let card, card.window === window, let observedGrid, card.enclosingScrollView === observedGrid,
                  observedGrid.documentObserver == nil, host.meter == nil else { throw Failure.selection }
            model.observeReaderLayout = trace.observe
            host.trace = trace
            trace.record("select")
            presentations?.start = now
            readerOpening.start = now
            observedGrid.documentObserver = gridDocument
            host.meter = hostWork
            action.append("select")
            let start = CACurrentMediaTime()
            card.mouseDown(with: events[0])
            card.mouseUp(with: events[1])
            selectionCost = (CACurrentMediaTime() - start) * 1_000
            return
        }
        if editor == nil {
            let views = surfaces(in: host)
            guard let panel = views.first(where: { $0.slots["reader"] != nil }),
                  let live = panel.editor, live.target.session == fixture.selected,
                  panel.slots["response"]?.element?.accessibilityValue() as? String == fixture.latest else {
                action.append("mount")
                return
            }
#if DEBUG
            mounted = opening.sample(at: cpu)
            stopTracing()
#endif
            guard let driver = observedDriver, driver.view === panel, observedEditor === live,
                  let current = driver.engine.reader,
                  current.id == fixture.selected, current.composer?.epoch == live.target.epoch else {
                throw Failure.editor
            }
            // A retained field can still be covered or have its previous
            // frame. Check the actual pointer route before setting focus.
            guard let rect = panel.slots["composer.editor"]?.node.rect,
                  let root = window.contentView else { throw Failure.editor }
            let box = VaporScene.ReplyLayout.textBox(rect)
            let point = NSPoint(x: box.midX, y: box.midY)
            guard panel.visibleRect.contains(point), panel.scene?.hit(point) == live.target,
                  root.hitTest(panel.convert(point, to: root.superview)) === live.textView else {
                throw Failure.editor
            }
            driver.bindings.observeOfferRead = nil
            readerReady = (current.epoch, live.target.epoch, now)
            reader = panel
            editor = live
            mountAt = index
            firstReply = true
            action.append("type")
            let start = CACurrentMediaTime()
            guard window.makeFirstResponder(live.textView) else { throw Failure.editor }
            for part in draft {
                live.textView.insertText(part, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            inputCost = (CACurrentMediaTime() - start) * 1_000
            return
        }
        guard let reader, reader.slots["composer.editor"]?.node.text == draft.joined(),
              reader.slots["composer.send"]?.node.enabled == true else {
            guard editedAt == nil else { throw Failure.editor }
            action.append("edit")
            return
        }
        if editedAt == nil {
            editedAt = index
            action.append("reply")
            let start = CACurrentMediaTime()
            try fixture.reply(1)
            replyCost = (CACurrentMediaTime() - start) * 1_000
            return
        }
        if wheelAt == nil {
            guard reader.slots["response"]?.element?.accessibilityValue() as? String == fixture.latest else {
                action.append("read")
                return
            }
            changedReply = true
            let views = surfaces(in: host)
            grid = views.compactMap { $0.superview as? SessionSceneClip }
            let key = VaporScene.Card.key(fixture.selected)
            guard let current = grid.first(where: { $0.viewport.slots[key] != nil }),
                  let list = current.enclosingScrollView else { throw Failure.wheel }
            self.list = list
            wheelAt = index
            positions.append(list.contentView.bounds.minY)
        }
        let step = index - (wheelAt ?? index)
        action.append(step < 12 ? "down" : "back")
        list?.contentView.scrollWheel(with: wheelEvents[step])
    }

    fileprivate func receipt() throws -> [String: Any] {
        guard finished, let mountAt, let editedAt, let wheelAt, let readerReady,
              let readerTimes = readerOpening.receipt(visit: readerReady.visit, field: readerReady.field,
                                                      at: readerReady.at),
              let selectionCost, let inputCost, let replyCost,
              let origin = positions.first else { throw Failure.timeout }
        XCTAssertTrue(firstReply && changedReply)
        XCTAssertEqual(fixture.reads, 1)
        XCTAssertTrue(fixture.submissions.isEmpty)
        XCTAssertTrue(icons.contains("mark") || icons.contains("avatar"))
        XCTAssertTrue(icons.isSuperset(of: ["chip", "provider"]))
        XCTAssertTrue(marks.isSuperset(of: [TaskMark.launching.rawValue, TaskMark.needsYou.rawValue]))
        XCTAssertEqual(timings.intervals.count, action.count)
        XCTAssertEqual(action.count, wheelAt + wheelEvents.count)
        XCTAssertEqual(positions.count, wheelEvents.count + 1)
        XCTAssertTrue(positions.enumerated().allSatisfy { index, y in
            abs(y - origin - CGFloat(min(index, wheelEvents.count - index) * 15)) <= 1
        })
        let idleHz = 1_000 * Double(ReaderDisplayPass.idleCount) / idle.intervals.reduce(0, +)
        let eligible = visible && cadence.hz == 120 && idleHz.rounded() == 120
        var result: [String: Any] = [
            "renderer": "sessions-window", "requestedHz": cadence.hz, "targetHz": 120,
            "idleHz": idleHz, "idleIntervalsMs": idle.intervals, "visibleThroughout": visible,
            "deadlineStatus": eligible ? "estimate" : "unscored", "presentationMeasured": false,
            "rows": fixture.store.state.tasks.count, "icons": icons.sorted(), "states": marks.sorted(),
            "activePulses": pulses, "hostReads": fixture.reads, "submissions": fixture.submissions.count,
            "selectionCostMs": selectionCost, "typingCostMs": inputCost, "replyCostMs": replyCost,
            "actions": action, "editorReadyIndex": mountAt, "draftRenderedIndex": editedAt,
            "readerOpening": readerTimes, "gridDocument": gridDocument.receipt, "windowHost": hostWork.receipt,
            "layoutTrace": trace.receipt,
            "firstWheelIndex": wheelAt, "positions": positions, "clipLagIndices": clipLag.indices,
            "clipLagDetails": clipLag.details,
            "measuredIntervalsMs": timings.intervals, "mainThreadMs": timings.mainThreadMs
        ]
#if DEBUG
        guard let firstCallback, let mounted, let firstCPU = timings.mainThreadMs.first else {
            throw Failure.display
        }
        result["openWork"] = [
            "firstCallback": attribution(firstCallback, firstCPU),
            "throughEditor": attribution(mounted, timings.mainThreadMs.prefix(mountAt).reduce(0, +)),
            "mappedFrames": counts.mappedFrames, "membershipScans": counts.membershipScans,
            "cardBodies": counts.cellBodies, "mapControls": counts.mapControlsBodies,
            "composerBodies": counts.composerBodies, "harnessStatus": counts.harnessStatusBodies
        ] as [String: Any]
#endif
        targets.add(to: &result)
        presentations?.add(to: &result)
        return result
    }

    static func measure(window: NSWindow, display: NSScreen, cadence: ScrollCadence,
                        deliver: () -> Void) async throws -> [String: Any] {
        let pass = try VaporSceneWindowPass(window: window, cadence: cadence)
        defer { pass.detach() }
        guard window.occlusionState.contains(.visible), window.screen == display,
              pass.host.bounds.size == ReaderDisplayPass.size else { throw Failure.display }
        pass.presentations = WindowPresentations()
        let link = pass.host.displayLink(target: pass, selector: #selector(tick))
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
        guard pass.finished else { throw Failure.timeout }
        // The display link has stopped. Let the last drawables report their
        // outcomes without extending a measured interval or forcing a flush.
        let drain = ContinuousClock.now + .milliseconds(250)
        while ContinuousClock.now < drain {
            deliver()
            guard window.occlusionState.contains(.visible), window.screen == display else { throw Failure.display }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard pass.visible, window.occlusionState.contains(.visible), window.screen == display,
              pass.host.bounds.size == ReaderDisplayPass.size else { throw Failure.display }
        return try pass.receipt()
    }

    fileprivate func checkSplitAfterTyping() throws {
        let grid = try XCTUnwrap(observedGrid)
        let panel = try XCTUnwrap(reader)
        let input = try XCTUnwrap(editor?.textView)
        let column = grid.convert(grid.bounds, to: host)
        let body = panel.convert(panel.bounds, to: host)
        let field = input.convert(input.visibleRect, to: host)
        XCTAssertGreaterThan(column.width, 0)
        XCTAssertLessThan(column.width, gridWidth)
        XCTAssertGreaterThanOrEqual(body.width, CGFloat(PaneSplit.minimumPanelWidth) - 1)
        XCTAssertFalse(column.intersects(body))
        XCTAssertGreaterThan(field.width, 0)
        XCTAssertGreaterThan(field.height, 0)
        XCTAssertTrue(body.insetBy(dx: -1, dy: -1).contains(field))
        XCTAssertEqual(input.string, draft.joined())
        XCTAssertTrue(input.window?.firstResponder === input)
    }

    /// A hidden host may never receive a display callback. Drive the same
    /// operations synchronously for correctness, with all scoring disabled.
    fileprivate func hiddenRun() async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(10)
        while !finished, ContinuousClock.now < deadline {
            guard host.window?.isVisible == false else { throw Failure.display }
            host.layoutSubtreeIfNeeded()
            for view in surfaces(in: host) { view.flushFrame() }
            try step(target: CACurrentMediaTime())
            try await Task.sleep(for: .milliseconds(8))
        }
        return try receipt()
    }
}

@MainActor
final class VaporSceneWindowPassTests: XCTestCase {
    func testWindowLayoutClockRequiresAnExplicitObserver() {
        let model = MainWindowModel(defaults: nil)
        XCTAssertNil(model.observeReaderLayout)
    }

    func testOpeningTraceKeepsNestedAndRepeatedEventsAndStopsWithTheEditor() throws {
        var tick: UInt64 = 0
        let trace = OpeningLayoutTrace {
            tick += 1_000_000
            return tick
        }
        let observe: @Sendable (String) -> Void = trace.observe
        for event in ["select", "hostLayoutBegin", "mount", "promptFrame", "promptFrame", "hostLayoutEnd"] {
            observe(event)
        }
        for _ in 0..<125 { trace.record("fit") }
        trace.record("editor")
        observe("late")
        let receipt = trace.receipt
        let events = try XCTUnwrap(receipt["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, 128)
        XCTAssertEqual(receipt["dropped"] as? Int, 4)
        XCTAssertEqual(events.prefix(6).compactMap { $0["name"] as? String },
                       ["select", "hostLayoutBegin", "mount", "promptFrame", "promptFrame", "hostLayoutEnd"])
        XCTAssertEqual(events.first?["cpuMs"] as? Double, 0)
        XCTAssertEqual(events.last?["name"] as? String, "editor")
        XCTAssertEqual(events.last?["cpuMs"] as? Double, 127)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(receipt))
    }

    func testClipLagCountsOnceAndRetainsEachLateSectionAtReversal() {
        var lag = WindowClipLag()
        let visible = CGRect(x: 0, y: 0, width: 320, height: 30)
        lag.observe(step: 1, section: 1, visible: visible, viewport: visible, hasButton: true)
        lag.observe(step: 1, section: 2, visible: .zero, viewport: visible, hasButton: false)
        XCTAssertTrue(lag.indices.isEmpty)
        XCTAssertTrue(lag.details.isEmpty)

        lag.observe(step: 12, section: 2, visible: visible, viewport: .zero, hasButton: false)
        lag.observe(step: 13, section: 1, visible: visible, viewport: visible.offsetBy(dx: 0, dy: 15), hasButton: true)
        let larger = CGRect(x: 0, y: 0, width: 320, height: 45)
        lag.observe(step: 13, section: 2, visible: visible, viewport: larger, hasButton: true)
        lag.observe(step: 24, section: 1, visible: visible, viewport: visible, hasButton: false)
        XCTAssertEqual(lag.indices, [12, 13, 24])
        let details = lag.details
        XCTAssertEqual(details.compactMap { $0["step"] as? Int }, [12, 13, 13, 24])
        XCTAssertEqual(details.compactMap { $0["section"] as? Int }, [2, 1, 2, 1])
        XCTAssertEqual(details.compactMap { $0["hasButton"] as? Bool }, [false, true, true, false])
        XCTAssertEqual(details.compactMap { $0["visibleTop"] as? Double }, [0, 0, 0, 0])
        XCTAssertEqual(details.compactMap { $0["visibleHeight"] as? Double }, [30, 30, 30, 30])
        XCTAssertEqual(details.compactMap { $0["viewportTop"] as? Double }, [0, 15, 0, 0])
        XCTAssertEqual(details.compactMap { $0["viewportHeight"] as? Double }, [0, 30, 45, 30])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(details))
    }

    func testWindowHintsFitWholeShortcutsThroughAResize() {
        let hints = WindowShortcutRow.Metrics([
            CGSize(width: 70, height: 14), CGSize(width: 45, height: 18), CGSize(width: 40, height: 16)
        ])
        XCTAssertEqual(hints.prefixes.map(\.width), [70, 129, 183])
        XCTAssertEqual(hints.size(fitting: nil), CGSize(width: 183, height: 18))
        XCTAssertEqual(hints.size(fitting: 182.5), CGSize(width: 129, height: 18))
        XCTAssertEqual(hints.size(fitting: 129), CGSize(width: 129, height: 18))
        XCTAssertEqual(hints.size(fitting: 128.5), CGSize(width: 70, height: 14))
        XCTAssertEqual(hints.size(fitting: 0), CGSize(width: 70, height: 14))
        XCTAssertEqual(hints.size(fitting: 183), CGSize(width: 183, height: 18))
        XCTAssertEqual(WindowShortcutRow.Metrics([]).size(fitting: 300), .zero)

        let narrow = CGRect(origin: CGPoint(x: 16, y: 6), size: hints.size(fitting: 182.5))
        XCTAssertEqual(hints.frame(for: 0, in: narrow), CGRect(x: 16, y: 8, width: 70, height: 14))
        XCTAssertEqual(hints.frame(for: 1, in: narrow), CGRect(x: 100, y: 6, width: 45, height: 18))
        XCTAssertEqual(hints.frame(for: 2, in: narrow), CGRect(origin: narrow.origin, size: .zero))
        let wide = CGRect(origin: narrow.origin, size: hints.size(fitting: 183))
        XCTAssertEqual(hints.frame(for: 2, in: wide), CGRect(x: 159, y: 7, width: 40, height: 16))
    }

    func testGridDocumentChargesNestedWorkOnceAndSplitsActiveCallsAtMount() throws {
        var tick: UInt64 = 0
        let work = OpeningWork<VaporDocumentWork> {
            tick += 1_000_000
            return tick
        }
        work.begin(.root)
        work.begin(.fit)
        work.sample("mount")
        work.end()
        work.begin(.layout)
        work.sample("narrow")
        work.end()
        work.end()
        work.sample("editor")
        work.begin(.root)
        work.end()
        let trace = work.receipt
        XCTAssertEqual(trace["mount"]?["root"]?["cpuMs"] as? Double, 1)
        XCTAssertEqual(trace["mount"]?["fit"]?["cpuMs"] as? Double, 1)
        XCTAssertEqual(trace["mount"]?["layout"]?["calls"] as? Int, 0)
        XCTAssertEqual(trace["narrow"]?["layout"]?["cpuMs"] as? Double, 1)
        let editor = try XCTUnwrap(trace["editor"])
        XCTAssertEqual(editor["root"]?["cpuMs"] as? Double, 3)
        XCTAssertEqual(editor["fit"]?["cpuMs"] as? Double, 2)
        XCTAssertEqual(editor["layout"]?["cpuMs"] as? Double, 2)
        XCTAssertEqual(editor["root"]?["calls"] as? Int, 1)
    }

    func testReaderOpeningRetainsFirstFrameAndRequiresTheCurrentVisitAndField() throws {
        var trace = ReaderOpening()
        trace.start = 10
        trace.mount(at: 11)
        trace.applied(2, response: true, editor: nil, at: 12)
        XCTAssertNil(trace.receipt(visit: 2, field: 3, at: 15))
        trace.read(2, at: 13)
        trace.applied(2, response: true, editor: 3, at: 14)
        let times = try XCTUnwrap(trace.receipt(visit: 2, field: 3, at: 15))
        XCTAssertEqual(times["responseAppliedMs"], 2_000)
        XCTAssertEqual(times["editorInstalledMs"], 4_000)
        XCTAssertNil(times["gridNarrowedMs"])
        XCTAssertNil(trace.receipt(visit: 3, field: 3, at: 15))
        XCTAssertNil(trace.receipt(visit: 2, field: 4, at: 15))
        XCTAssertNil(trace.receipt(visit: 2, field: 3, at: 13))
        trace.mount(at: 14)
        XCTAssertNil(trace.receipt(visit: 2, field: 3, at: 15))
    }

    func testReaderOpeningRejectsALateOrStaleOfferAndAMissingReply() {
        var trace = ReaderOpening()
        trace.start = 10
        trace.narrowed = 11
        trace.mount(at: 12)
        trace.read(2, at: 13)
        var early = trace
        early.applied(2, response: true, editor: 3, at: 12.5)
        XCTAssertNil(early.receipt(visit: 2, field: 3, at: 16))
        var stale = trace
        stale.applied(3, response: true, editor: 3, at: 14)
        XCTAssertNil(stale.receipt(visit: 3, field: 3, at: 16))
        trace.applied(2, response: false, editor: 3, at: 14)
        XCTAssertNil(trace.receipt(visit: 2, field: 3, at: 16))
        trace.applied(2, response: true, editor: 3, at: 15)
        XCTAssertEqual(trace.receipt(visit: 2, field: 3, at: 16)?["gridNarrowedMs"], 1_000)
    }

    func testWindowObservesRequestsDuringTheSweepIncludingLateOutcomes() throws {
        let clip = SessionSceneClip(frame: .zero)
        let reader = VaporSceneView(frame: .zero)
        let recorder = WindowPresentations()
        clip.viewport.drawsOnDisplay = true
        let decoration = VaporSceneView(frame: .zero)
        decoration.isDecoration = true
        recorder.observe(decoration)
        XCTAssertNil(decoration.didPresent)
        for view in [clip.viewport, reader] {
            recorder.observe(view)
            recorder.observe(view)
            XCTAssertTrue(view.drawsOnDisplay)
        }
        let start = CACurrentMediaTime() + 1
        recorder.start = start
        recorder.end = start + 0.5
        for offset in [-0.1, 0.4, 0.6] {
            clip.viewport.didPresent?(.init(requested: start + offset, drawn: start + offset + 0.01,
                                            displayed: 0, target: 0, revision: 7, outcome: .native))
        }
        var receipt = [String: Any]()
        recorder.add(to: &receipt, at: start + 0.75)
        XCTAssertEqual(receipt["presentationMeasured"] as? Bool, false)
        reader.didPresent?(.init(requested: start + 0.49, drawn: start + 0.51, displayed: start + 0.52,
                                 target: start + 0.50, revision: 7, outcome: .displayed))
        recorder.add(to: &receipt, at: start + 0.75)
        recorder.detach()
        XCTAssertNil(clip.viewport.didPresent)
        XCTAssertNil(reader.didPresent)
        XCTAssertTrue(clip.viewport.drawsOnDisplay)
        XCTAssertFalse(reader.drawsOnDisplay)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(receipt))
        XCTAssertEqual(receipt["presentationMeasured"] as? Bool, true)
        let trace = try XCTUnwrap(receipt["presentations"] as? [String: Any])
        let surfaces = try XCTUnwrap(trace["surfaces"] as? [[String: Any]])
        XCTAssertEqual(surfaces.compactMap { $0["role"] as? String }, ["grid", "reader"])
        let frames = surfaces.flatMap { $0["frames"] as? [[String: Any]] ?? [] }
        XCTAssertEqual(frames.compactMap { $0["outcome"] as? String }, ["native", "displayed"])
        XCTAssertEqual(frames.compactMap { $0["revision"] as? UInt64 }, [7, 7])
        let times = frames.compactMap { $0["displayedAtMs"] as? Double }
        XCTAssertEqual(times.count, 1)
        XCTAssertEqual(try XCTUnwrap(times.first), 520, accuracy: 0.001)
        let targets = frames.compactMap { $0["targetAtMs"] as? Double }
        XCTAssertEqual(targets.count, 1)
        XCTAssertEqual(try XCTUnwrap(targets.first), 500, accuracy: 0.001)
    }

#if DEBUG
    func testNestedCardWorkIsChargedOnceAcrossTheDisplayBoundary() {
        let work = SessionOpenWork()
        let first = work.begin(.viewport, at: 30)
        let grid = work.begin(.gridBuild, at: 60)
        let card = work.begin(.card, at: 70)
        let boundary = work.sample(at: 80)
        work.end(card, at: 100)
        work.end(grid, at: 120)
        work.end(first, at: 145)
        let throughEditor = work.sample(at: 160)
        XCTAssertEqual(boundary.nanos, ["viewport": 30, "gridBuild": 10, "card": 10])
        XCTAssertEqual(throughEditor.nanos, ["viewport": 55, "gridBuild": 30, "card": 30])
        XCTAssertEqual(throughEditor.calls, ["viewport": 1, "gridBuild": 1, "card": 1])
        XCTAssertEqual(throughEditor.calls, boundary.calls)
    }
#endif

    func testMountedReplyUsesOneRealInputOfferThroughTheSplitGridReversal() async throws {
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
        let pass = try VaporSceneWindowPass(window: window, cadence: rate)
        defer { pass.detach() }
        let receipt = try await pass.hiddenRun()
        try pass.checkSplitAfterTyping()
        let times = try XCTUnwrap(receipt["readerOpening"] as? [String: Double])
        XCTAssertNotNil(times["offerReadMs"])
        XCTAssertNotNil(times["responseAppliedMs"])
        XCTAssertNotNil(times["editorInstalledMs"])
        let trace = try XCTUnwrap(receipt["layoutTrace"] as? [String: Any])
        let events = try XCTUnwrap(trace["events"] as? [[String: Any]])
        XCTAssertEqual(events.first?["name"] as? String, "select")
        XCTAssertEqual(events.last?["name"] as? String, "editor")
        let names = events.compactMap { $0["name"] as? String }
        // The existing sidebar can narrow without rebuilding its outer body.
        for part in ["headerBody", "sidebarContent"] {
            let first = try XCTUnwrap(names.firstIndex(of: part + "Begin"))
            let last = try XCTUnwrap(names.firstIndex(of: part + "End"))
            XCTAssertLessThan(first, last)
        }
        let cpu = events.compactMap { $0["cpuMs"] as? Double }
        XCTAssertEqual(cpu.count, events.count)
        XCTAssertEqual(cpu, cpu.sorted())
        let samples = try XCTUnwrap(receipt["gridDocument"] as? [String: [String: [String: Any]]])
        let host = try XCTUnwrap(receipt["windowHost"] as? [String: [String: [String: Any]]])
        XCTAssertEqual(Set(host.keys), Set(samples.keys))
        for sample in host.values {
            XCTAssertEqual(Set(sample.keys), ["constraints", "layout"])
        }
        XCTAssertNotNil(samples["mount"])
        let editor = try XCTUnwrap(samples["editor"])
        for stage in VaporDocumentWork.allCases {
            XCTAssertGreaterThan(try XCTUnwrap(editor[stage.rawValue]?["calls"] as? Int), 0)
        }
        XCTAssertEqual(receipt["visibleThroughout"] as? Bool, false)
        XCTAssertEqual(receipt["presentationMeasured"] as? Bool, false)
        XCTAssertNil(receipt["presentations"])
        XCTAssertEqual(receipt["deadlineStatus"] as? String, "unscored")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(receipt))
#if DEBUG
        let opening = try XCTUnwrap(receipt["openWork"] as? [String: Any])
        let ready = try XCTUnwrap(opening["throughEditor"] as? [String: Any])
        let calls = try XCTUnwrap(ready["calls"] as? [String: Int])
        XCTAssertGreaterThan(calls["readerApply"] ?? 0, 0)
        XCTAssertGreaterThan(calls["gridApply"] ?? 0, 0)
        let stages = try XCTUnwrap(ready["stagesMs"] as? [String: Double])
        let accounted = try XCTUnwrap(ready["cpuMs"] as? Double)
        let remainder = try XCTUnwrap(ready["otherMs"] as? Double)
        XCTAssertGreaterThanOrEqual(remainder, -0.0001)
        XCTAssertEqual(stages.values.reduce(0, +) + remainder, accounted, accuracy: 0.0001)
        XCTAssertNil(SessionGridMeasurement.active)
#endif
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }
}
