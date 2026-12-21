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
    private let plane = CAMetalLayer()
    private let pass: SceneMetalPass
    private weak var owner: VaporSceneView?
    private var clock: CAMetalDisplayLink?
    private var drawable: CAMetalDrawable?
    private var visible: [ObjectIdentifier: CATextLayer] = [:]
    private var requested: CFTimeInterval?
    private var inTick: CFTimeInterval?
    private var rescue: DispatchSourceTimer?
    private var cooldown: CFTimeInterval = 0

    struct Receipt: Sendable {
        let requested: CFTimeInterval
        let drawn: CFTimeInterval
        let displayed: CFTimeInterval
        let target: CFTimeInterval
        let revision: UInt64
    }
    var presented: (@Sendable (Receipt) -> Void)?
    private var target: CFTimeInterval = 0
    var cost: SceneMetalPass.Cost? { pass.latest }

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
    func request(on window: NSWindow) -> Bool {
        guard let owner, let root = owner.layer,
              window.isVisible, window.occlusionState.contains(.visible),
              !owner.isHiddenOrHasHiddenAncestor, !owner.visibleRect.isEmpty,
              CACurrentMediaTime() >= cooldown else { return false }
        let scale = window.backingScaleFactor
        let size = CGSize(width: (owner.bounds.width * scale).rounded(),
                          height: (owner.bounds.height * scale).rounded())
        guard size.width >= 1, size.height >= 1, size.width <= 8192, size.height <= 8192,
              size.width * size.height <= 12_000_000 else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if plane.superlayer !== root {
            plane.opacity = 0
            root.addSublayer(plane)
        }
        if plane.frame != owner.bounds || plane.contentsScale != scale {
            restore()
            plane.frame = owner.bounds
            plane.contentsScale = scale
        }
        if plane.drawableSize != size { plane.drawableSize = size }
        if clock == nil {
            let link = CAMetalDisplayLink(metalLayer: plane)
            link.delegate = self
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            clock = link
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let requested = self.requested,
                          CACurrentMediaTime() - requested >= 0.060 else { return }
                    self.recover()
                }
            }
            timer.schedule(deadline: .distantFuture)
            timer.resume()
            rescue = timer
        }
        let fps = Float(max(1, min(120, window.screen?.maximumFramesPerSecond ?? 60)))
        if clock?.preferredFrameRateRange.maximum != fps {
            clock?.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        }
        requested = CACurrentMediaTime()
        rescue?.schedule(deadline: .now() + .milliseconds(80))
        clock?.isPaused = false
        return true
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        link.isPaused = true
        guard link === clock, let owner, owner.frameRequested, let requested else { return }
        self.requested = nil
        rescue?.schedule(deadline: .distantFuture)
        drawable = update.drawable
        target = update.targetPresentationTimestamp
        inTick = requested
        owner.flushFrame()
        inTick = nil
        drawable = nil
    }

    /// The control and accessibility graph remains in native order. Only
    /// unobscured text can move to the upper ink plane. A title behind a
    /// floating control must stay under that control, even during a resize.
    func paint(order: [VaporScene.ID], revision: UInt64) {
        guard let owner, let drawable, let inTick, let window = owner.window,
              CGFloat(drawable.texture.width) == (owner.bounds.width * window.backingScaleFactor).rounded(),
              CGFloat(drawable.texture.height) == (owner.bounds.height * window.backingScaleFactor).rounded()
        else { restore(); return }
        var lines: [SceneMetalLine] = []
        lines.reserveCapacity(order.count)
        var covered = SceneCoverage()
        let scale = window.backingScaleFactor
        for id in order.reversed() {
            guard let slot = owner.slots[id] else { continue }
            let area = slot.clip.frame
            if !slot.lines.isEmpty, !covered.intersects(area) {
                for line in slot.lines.values {
                    guard let run = SceneMetalLine(line: line, origin: slot.node.rect.origin, clip: area,
                                                  scale: scale, opacity: slot.node.enabled ? 1 : 0.52) else {
                        restore()
                        return
                    }
                    lines.append(run)
                }
            }
            covered.cover(area)
        }
        let drawn = CACurrentMediaTime()
        let target = self.target
        let callback = presented
        let record: @Sendable (CFTimeInterval) -> Void = { time in
            callback?(.init(requested: inTick, drawn: drawn, displayed: time, target: target, revision: revision))
        }
        guard pass.submit(lines, to: drawable.texture, drawable: drawable,
                          presented: callback == nil ? nil : record) != nil else {
            restore()
            return
        }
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

    func restore() {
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
        requested = nil
        inTick = nil
        drawable = nil
        restore()
        plane.removeFromSuperlayer()
        pass.discard()
    }
}
