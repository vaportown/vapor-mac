// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Metal
import QuartzCore

/// A window-backed viewport takes its drawable from the display callback.
/// It never calls nextDrawable on the event thread. A paused link draws
/// nothing while the person reads. A late or inaccessible display restores
/// the original line layers in the same transaction as the other controls.
@MainActor
final class SceneMetalDisplay: NSObject, @preconcurrency CAMetalDisplayLinkDelegate {
    static let optedIn = ProcessInfo.processInfo.environment["VAPOR_METAL_SCENE"] == "1"
    private let plane = CAMetalLayer()
    private let pass: SceneMetalPass
    private weak var owner: VaporSceneView?
    private var clock: CAMetalDisplayLink?
    private var drawable: CAMetalDrawable?
    private var visible: [ObjectIdentifier: CATextLayer] = [:]
    private var inTick: CFTimeInterval?
    private var rescue: DispatchSourceTimer?
    private var cooldown: CFTimeInterval = 0
    private var flights = Flights()

    enum Outcome: String, Sendable { case displayed, dropped, expired, native }

    struct Receipt: Sendable {
        let requested: CFTimeInterval
        let drawn: CFTimeInterval
        let displayed: CFTimeInterval
        let target: CFTimeInterval
        let revision: UInt64
        let outcome: Outcome
    }

    /// A resize may submit the same revision twice. Only the last submitted
    /// drawable can invalidate the ink the person is currently reading.
    struct Flights {
        struct Frame {
            let ticket: UInt64
            let requested, drawn, target: CFTimeInterval
            let revision: UInt64
        }

        static let timeout: CFTimeInterval = 0.080
        private var counter: UInt64 = 0
        private var last: UInt64?
        private var pending: [Frame] = []
        private(set) var requested: CFTimeInterval?
        var deadline: CFTimeInterval? { pending.first.map { $0.drawn + Self.timeout } }

        mutating func request(at time: CFTimeInterval) {
            if requested == nil { requested = time }
        }

        mutating func takeRequest() -> CFTimeInterval? {
            defer { requested = nil }
            return requested
        }

        mutating func begin(requested: CFTimeInterval, drawn: CFTimeInterval,
                            target: CFTimeInterval, revision: UInt64) -> UInt64? {
            guard pending.count < 3 else { return nil }
            counter &+= 1
            last = counter
            pending.append(Frame(ticket: counter, requested: requested, drawn: drawn,
                                 target: target, revision: revision))
            return counter
        }

        mutating func finish(_ ticket: UInt64, at time: CFTimeInterval?) -> (receipt: Receipt, recover: Bool)? {
            guard let index = pending.firstIndex(where: { $0.ticket == ticket }) else { return nil }
            let frame = pending.remove(at: index)
            let displayed = time.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let outcome: Outcome = time == nil ? .expired : displayed == nil ? .dropped : .displayed
            let receipt = Receipt(requested: frame.requested, drawn: frame.drawn, displayed: displayed ?? 0,
                                  target: frame.target, revision: frame.revision, outcome: outcome)
            return (receipt, ticket == last && displayed == nil)
        }

        mutating func expire(at time: CFTimeInterval) -> (receipt: Receipt, recover: Bool)? {
            guard let deadline, time >= deadline, let oldest = pending.first else { return nil }
            return finish(oldest.ticket, at: nil)
        }

        mutating func withdraw() {
            last = nil
            pending.removeAll(keepingCapacity: true)
        }
    }

    private var target: CFTimeInterval = 0
    var cost: SceneMetalPass.Cost? { pass.latest }
    var needsReplay: Bool {
        drawable != nil && (visible.isEmpty || plane.frame != owner?.bounds)
    }

    init(owner: VaporSceneView, program: SceneMetalProgram) {
        self.owner = owner
        pass = SceneMetalPass(program: program)
        super.init()
        plane.device = program.device
        plane.pixelFormat = .bgra8Unorm
        plane.framebufferOnly = true
        plane.maximumDrawableCount = 3
        plane.isOpaque = false
        plane.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        plane.presentsWithTransaction = true
        plane.masksToBounds = true
        pass.onFailure = { [weak self] in self?.recover() }
    }

    /// Called on demand only. A window can leave a display without receiving
    /// another callback. A one-shot timer keeps the first input from stalling.
    func request(on window: NSWindow, size points: CGSize) -> Bool {
        guard let owner, let root = owner.layer,
              window.isVisible, window.occlusionState.contains(.visible),
              !owner.isHiddenOrHasHiddenAncestor,
              CACurrentMediaTime() >= cooldown else { return false }
        let scale = window.backingScaleFactor
        let size = CGSize(width: (points.width * scale).rounded(),
                          height: (points.height * scale).rounded())
        guard size.width >= 1, size.height >= 1, size.width <= 8192, size.height <= 8192,
              size.width * size.height <= 12_000_000 else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if plane.superlayer !== root {
            plane.opacity = 0
            root.addSublayer(plane)
        }
        if plane.contentsScale != scale { plane.contentsScale = scale }
        if plane.frame.isEmpty { plane.frame = CGRect(origin: .zero, size: points) }
        if plane.drawableSize != size { plane.drawableSize = size }
        if clock == nil {
            let link = CAMetalDisplayLink(metalLayer: plane)
            link.delegate = self
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            clock = link
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.rescueIfLate() }
            }
            timer.schedule(deadline: .distantFuture)
            timer.resume()
            rescue = timer
        }
        let fps = Float(max(1, min(120, window.screen?.maximumFramesPerSecond ?? 60)))
        if clock?.preferredFrameRateRange.maximum != fps {
            clock?.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        }
        flights.request(at: CACurrentMediaTime())
        setDeadline()
        clock?.isPaused = false
        return true
    }

    // A native first frame can satisfy the request before the Metal tick.
    // Keep the deadlines for drawables that have already been submitted.
    func cancelPendingRequest() {
        guard flights.takeRequest() != nil else { return }
        clock?.isPaused = true
        setDeadline()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard link === clock, !link.isPaused else { return }
        link.isPaused = true
        let start = flights.takeRequest()
        defer { setDeadline() }
        guard let owner, owner.frameRequested, let start else { return }
        drawable = update.drawable
        target = update.targetPresentationTimestamp
        inTick = start
        owner.flushFrame()
        inTick = nil
        drawable = nil
    }

    private func setDeadline() {
        let waiting = flights.requested.map { $0 + Flights.timeout }
        let limit = min(waiting ?? .infinity, flights.deadline ?? .infinity)
        rescue?.schedule(deadline: limit.isFinite ? .now() + max(0, limit - CACurrentMediaTime()) : .distantFuture)
    }

    private func rescueIfLate() {
        let now = CACurrentMediaTime()
        while let result = flights.expire(at: now) {
            owner?.didPresent?(result.receipt)
            if result.recover { recover(); return }
        }
        if let requested = flights.requested, now >= requested + Flights.timeout { recover() }
        else { setDeadline() }
    }

    private func completed(_ ticket: UInt64, at time: CFTimeInterval) {
        guard let result = flights.finish(ticket, at: time) else { return }
        owner?.didPresent?(result.receipt)
        if result.recover { recover() }
        else { setDeadline() }
    }

    /// The control and accessibility graph remains in native order. Only
    /// unobscured text can move to the upper ink plane. A title behind a
    /// floating control must stay under that control, even during a resize.
    func paint(order: [VaporScene.ID], revision: UInt64, requestedAt: CFTimeInterval?) {
        func useNative() {
            restore()
            if let callback = owner?.didPresent, let start = inTick ?? requestedAt {
                callback(.init(requested: start, drawn: CACurrentMediaTime(), displayed: 0,
                               target: 0, revision: revision, outcome: .native))
            }
        }
        guard let owner, let drawable, let inTick, let window = owner.window,
              CGFloat(drawable.texture.width) == (owner.bounds.width * window.backingScaleFactor).rounded(),
              CGFloat(drawable.texture.height) == (owner.bounds.height * window.backingScaleFactor).rounded()
        else { useNative(); return }
        var lines: [SceneMetalLine] = []
        lines.reserveCapacity(order.count)
        var covered = SceneCoverage()
        let scale = window.backingScaleFactor
        for id in order.reversed() {
            guard let slot = owner.slots[id] else { continue }
            let area = slot.clip.frame
            // Native text owns the same underlines, strikes and run offsets
            // that supply a formatted paragraph's link hit regions.
            if slot.node.passage == nil, !slot.lines.isEmpty, !covered.intersects(area) {
                for line in slot.lines.values {
                    guard let run = SceneMetalLine(line: line, origin: slot.node.rect.origin, clip: area,
                                                  scale: scale, opacity: slot.node.enabled ? 1 : 0.52) else {
                        useNative()
                        return
                    }
                    lines.append(run)
                }
            }
            covered.cover(area)
        }
        guard let ticket = flights.begin(requested: inTick, drawn: CACurrentMediaTime(),
                                         target: target, revision: revision) else {
            useNative()
            return
        }
        // Watch the final drawable even with no benchmark installed. An idle
        // scene cannot rely on a later input to reveal its missing text.
        let record: @Sendable (CFTimeInterval) -> Void = { [weak self] time in
            Task { @MainActor [weak self] in self?.completed(ticket, at: time) }
        }
        guard pass.submit(lines, to: drawable.texture, drawable: drawable, presented: record) != nil else {
            useNative()
            return
        }
        if plane.frame != owner.bounds { plane.frame = owner.bounds }
        var incoming: [ObjectIdentifier: CATextLayer] = [:]
        incoming.reserveCapacity(lines.count)
        for run in lines {
            incoming[run.key] = run.line
            if !run.line.isHidden { run.line.isHidden = true }
        }
        for (key, line) in visible where incoming[key] == nil { line.isHidden = false }
        visible = incoming
        plane.opacity = 1
    }

    private func restore() {
        flights.withdraw()
        guard !visible.isEmpty || plane.opacity != 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for line in visible.values { line.isHidden = false }
        visible.removeAll()
        plane.opacity = 0
        pass.discard()
        CATransaction.commit()
    }

    private func recover() {
        invalidate()
        cooldown = CACurrentMediaTime() + 1
        if let owner, owner.frameRequested { owner.flushFrame() }
    }

    func invalidate() {
        clock?.invalidate()
        clock = nil
        rescue?.cancel()
        rescue = nil
        _ = flights.takeRequest()
        inTick = nil
        drawable = nil
        restore()
        plane.removeFromSuperlayer()
        pass.discard()
    }
}
