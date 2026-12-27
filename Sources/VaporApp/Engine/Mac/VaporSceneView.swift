// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import VaporUI

/// A single native surface owns presentation, input and accessibility.
/// Never derive hit targets from layers in flight or from a second layout.
@MainActor
final class VaporSceneView: NSView {
    var onInput: ((VaporScene.Input) -> Void)?
    var onFrame: (() -> Void)?
    /// A compact list can tick all its row surfaces from the same display link.
    var enqueueFrame: ((VaporSceneView) -> Void)?
    var permitsCopy: ((VaporScene.Node, VaporScene.Target) -> Bool)?
    var cancelReview: (() -> Void)?
    var onTextFocus: (() -> Void)?
    var passesWheelToViewport = false
    var onHover: ((VaporScene.Target?) -> Void)? {
        didSet { updateTrackingAreas() }
    }
    var onDrag: ((VaporScene.Target, CGRect, NSEvent) -> Bool)?
    var onHoverDrop: ((VaporScene.Target?, CGRect, CGPoint) -> Bool)?
    var onDrop: ((VaporScene.Target, CGRect, CGPoint) -> Bool)?
    var onExternalDrag: ((CGPoint, Bool) -> Bool)?
    var onCancelDrag: (() -> Void)?
    var makeArtwork: ((VaporScene.Ornament, CGSize, CGFloat, Bool) -> VaporSceneArtwork?)?
    private var awaitingFontMetrics = false
    var palette = VaporSceneAppearance() {
        didSet {
            typesetLines.removeAll(keepingCapacity: true)
            measuredRequest = nil
            // A font change can wrap a clipped caption back into view.
            // Keep its paragraph and hit regions together until layout.
            if scene?.nodes.contains(where: { $0.passage != nil || $0.link != nil }) == true,
               oldValue.reading != palette.reading || oldValue.interface != palette.interface ||
               oldValue.source != palette.source {
                awaitingFontMetrics = true
                cancelCapture()
                cancelReview?()
                requestFrame()
            } else {
                refresh()
            }
        }
    }
    let selection = VaporSceneSelection()
    private(set) var scene: VaporScene.Frame?
    private(set) var slots = [VaporScene.ID: VaporSceneLayer]()
    private(set) var editor: VaporSceneEditor?
    private(set) var frameRequested = false
    private var entryFrame: Task<Void, Never>?
    private(set) var textLayouts = 0
    private(set) var reducedMotion = true
    // spec[impl ui.motion.reduced]
    var sessionMotionSuspended = false {
        didSet {
            if sessionMotionSuspended != oldValue { updateMotion(allowed: allowsSessionMotion) }
        }
    }

    var allowsSessionMotion: Bool {
        guard !sessionMotionSuspended, !reducedMotion, !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
              let app = NSApp, app.activationPolicy() != .prohibited, let window,
              !inLiveResize, !isHiddenOrHasHiddenAncestor else { return false }
        return VaporMotion.acceptsActivity(in: window, appActive: app.isActive)
    }

    private static let motionNotifications = [
        NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification,
        NSWindow.willStartLiveResizeNotification, NSWindow.didEndLiveResizeNotification
    ]
    private let surface = CALayer()
    private var order = [VaporScene.ID]()
    private var tracking: NSTrackingArea?
    private var hoverTarget: VaporScene.Target?
    private var hoverRect: CGRect?
    private var pressed: VaporScene.Target?
    private var pressPoint = NSPoint.zero
    private var pressedFragment: CGRect?
    private(set) var activatedFragment: CGRect?
    private var dragging: VaporScene.Target?
    private(set) var clock: CADisplayLink?
    private var latest: UInt64?
    private var rejected: VaporScene.Target?
    private var reading: VaporSceneReading?
    var drawsOnDisplay = false
    var pendingSize: (() -> CGSize?)?
    private var placingSize: CGSize?
    private var requestedAt: CFTimeInterval?
    private var drawingAt: CFTimeInterval?
    private var preparing: Task<Void, Never>?
    private var attemptedMetal = false
    private(set) var display: SceneMetalDisplay?
    var didPresent: (@MainActor (SceneMetalDisplay.Receipt) -> Void)?
    // A completed result and a pending answer can share the same typeface.
    // Keep one layout per passage, bounded even when publication is skipped.
    private var typesetLines = [ObjectIdentifier: (VaporScene.Passage, VaporScene.Style, VaporSceneText)]()
    // Plain request bubbles have no passage identity. Keep just the last
    // measurement until this frame is painted, including a skipped revision.
    private var measuredRequest: (text: String, layout: VaporSceneText)?

    override var isFlipped: Bool { true }
    var isDecoration = false {
        didSet { setAccessibilityElement(!isDecoration) }
    }

    override var acceptsFirstResponder: Bool { !isDecoration }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isDecoration ? nil : super.hitTest(point)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        surface.masksToBounds = true
        layer?.addSublayer(surface)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func measure(_ text: String, style: VaporScene.Style, width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return 0 }
        guard style == .request else {
            return VaporSceneText(text, style: style, width: width, limit: 0, appearance: palette).height
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            measuredRequest = (text, VaporSceneText(text, style: style, width: width, limit: 0, appearance: palette))
        }
        return measuredRequest?.layout.height ?? 0
    }

    /// Share shaped lines between measurement and paint in this transaction.
    func typeset(_ passage: VaporScene.Passage, style: VaporScene.Style, width: CGFloat) -> VaporScene.Typeset {
        var measured: VaporSceneText?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            measured = VaporSceneText(passage.text, style: style, width: width, limit: 0,
                                      appearance: palette, passage: passage)
        }
        guard let value = measured else { return .init(height: 0) }
        let key = ObjectIdentifier(passage)
        // The title, chapter, latest turn and both pending originals can
        // share a frame. Keep all five layouts until apply consumes them.
        if typesetLines.count >= 5, typesetLines[key] == nil { typesetLines.removeAll(keepingCapacity: true) }
        typesetLines[key] = (passage, style, value)
        return value.geometry(for: passage)
    }

    func prepared(_ node: VaporScene.Node) -> VaporSceneText? {
        if node.style == .request, node.passage == nil, node.role == .text,
           node.maxLines == 0, node.ornament == nil, let request = measuredRequest,
           request.layout.width == node.rect.width, request.text.utf8.elementsEqual(node.text.utf8) {
            return request.layout
        }
        guard let passage = node.passage, let entry = typesetLines[ObjectIdentifier(passage)],
              entry.0 === passage, entry.1 == node.style, entry.2.width == node.rect.width else { return nil }
        return entry.2
    }

    // A paused display link schedules no callbacks. Requests during a callback
    // belong to the next tick, including a second wheel or application edit.
    private func beginFrameRequest() {
        frameRequested = true
        if didPresent != nil { requestedAt = CACurrentMediaTime() }
    }

    func requestFrameNow() {
        if !frameRequested { beginFrameRequest() }
        flushFrame()
    }

    func requestFrame(entering: Bool = false) {
        if !frameRequested {
            beginFrameRequest()
            if !entering { arm() }
        }
        // Fill newly exposed rows after the bounds change even if the
        // display link is asleep. Read the latest clip when the task runs.
        guard entering, entryFrame == nil else { return }
        entryFrame = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.entryFrame = nil
            self.flushFrame()
        }
    }

    private final class Tick: NSObject {
        weak var owner: VaporSceneView?
        @MainActor @objc func fire(_ sender: CADisplayLink) {
            guard let owner, owner.clock === sender else { sender.invalidate(); return }
            guard !sender.isPaused else { return }
            owner.flushFrame()
        }
    }

    // The link follows the view, but a 60 Hz preference also follows it
    // when moving to a faster display with the same backing scale.
    static func frameRates(maximum: Int?) -> CAFrameRateRange {
        guard let maximum, maximum > 0 else { return .default }
        let limit = Float(min(120, maximum))
        return CAFrameRateRange(minimum: min(60, limit), maximum: limit, preferred: limit)
    }

    @objc private func screenChanged(_ note: Notification) {
        guard let clock else { return }
        let rates = Self.frameRates(maximum: window?.screen?.maximumFramesPerSecond)
        if clock.preferredFrameRateRange.maximum != rates.maximum {
            clock.preferredFrameRateRange = rates
        }
    }

    private func retireClock() {
        guard let clock else { return }
        clock.invalidate()
        self.clock = nil
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window)
        center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func arm() {
        guard frameRequested, let host = window else { return }
        if let enqueueFrame { enqueueFrame(self); return }
        if drawsOnDisplay, host.isVisible, host.occlusionState.contains(.visible) {
            if let display, display.request(on: host, size: pendingSize?() ?? bounds.size) {
                clock?.isPaused = true
                return
            }
            if !attemptedMetal {
                attemptedMetal = true
                preparing = Task { [weak self, weak host] in
                    let program = await SceneMetalProgram.shared.value
                    guard !Task.isCancelled, let self, let host, host === self.window, let program else { return }
                    self.display = SceneMetalDisplay(owner: self, program: program)
                    self.preparing = nil
                    // The native first frame may already be idle.
                    self.requestFrame()
                }
            }
        }
        if clock == nil {
            let proxy = Tick()
            proxy.owner = self
            let link = displayLink(target: proxy, selector: #selector(Tick.fire))
            // Rows that borrow a shared clock need no observers of their own.
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(screenChanged(_:)),
                               name: NSWindow.didChangeScreenNotification, object: host)
            center.addObserver(self, selector: #selector(screenChanged(_:)),
                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
            link.preferredFrameRateRange = Self.frameRates(maximum: host.screen?.maximumFramesPerSecond)
            link.add(to: .main, forMode: .common)
            clock = link
        }
        clock?.isPaused = false
    }

    func flushFrame() {
        entryFrame?.cancel()
        entryFrame = nil
        clock?.isPaused = true
        guard frameRequested else { return }
        display?.cancelPendingRequest()
        frameRequested = false
        drawingAt = requestedAt
        requestedAt = nil
        defer { drawingAt = nil }
        onFrame?()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window, newWindow !== window {
            NSWorkspace.shared.notificationCenter.removeObserver(
                self, name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
            )
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
            for name in Self.motionNotifications {
                NotificationCenter.default.removeObserver(self, name: name, object: window)
            }
            reset()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previous = frame.size
        super.setFrameSize(newSize)
        if newSize != previous && newSize != placingSize { requestFrame() }
    }

    /// The grid draws this clip in the current tick. Requesting it again
    /// would reserve a drawable at this size before the next wheel event.
    func placeViewport(_ rect: CGRect) {
        let previous = placingSize
        placingSize = rect.size
        defer { placingSize = previous }
        frame = rect
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        let workspace = NSWorkspace.shared
        reducedMotion = workspace.accessibilityDisplayShouldReduceMotion
        workspace.notificationCenter.addObserver(self, selector: #selector(motionChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(lostCapture(_:)), name: name, object: window)
        }
        for name in Self.motionNotifications {
            NotificationCenter.default.addObserver(self, selector: #selector(motionChanged(_:)), name: name, object: window)
        }
        refresh()
        // An unattached view can already have a pending request. Arm the
        // new window once regardless of whether layout came first.
        frameRequested = true
        arm()
    }

    @objc private func motionChanged(_ note: Notification) {
        reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        updateMotion(allowed: note.name != NSWindow.willStartLiveResizeNotification && allowsSessionMotion)
    }

    private func updateMotion(allowed: Bool) {
        for slot in slots.values {
            if !allowed, slot.node.motion == .switching { slot.stopSwitch() }
            if !allowed, slot.node.id == "reader.status" { slot.stopConfirmation() }
            guard let artwork = slot.artwork else { continue }
            if artwork.shimmer != nil || artwork.sweep != nil {
                artwork.setReducedMotion(!allowed)
            } else if artwork.pulse != nil {
                artwork.setReducedMotion(reducedMotion)
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        retireClock()
        display?.invalidate()
        refresh()
        arm()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        measuredRequest = nil
        // Scale and color changes can arrive between font selection and
        // layout. Never redraw the previous link positions with new glyphs.
        guard !awaitingFontMetrics else { return }
        if let scene { present(scene, rebuild: true) }
    }

    func reset() {
        entryFrame?.cancel()
        entryFrame = nil
        requestedAt = nil
        drawingAt = nil
        preparing?.cancel()
        preparing = nil
        attemptedMetal = false
        display?.invalidate()
        display = nil
        retireClock()
        frameRequested = false
        awaitingFontMetrics = false
        latest = nil
        rejected = nil
        cancelReview?()
        let hadReader = reading != nil
        reading = nil
        typesetLines.removeAll()
        measuredRequest = nil
        setAccessibilityCustomActions(nil)
        scene = nil
        selection.clear()
        clearHover()
        cancelCapture()
        editor?.retire()
        editor = nil
        slots.values.forEach { $0.retire() }
        slots.removeAll()
        if hadReader { window?.invalidateCursorRects(for: self) }
        order.removeAll()
        setAccessibilityChildren([])
    }

    /// Call inside the draft callback when the model rejects an edit. Sever the
    /// old input client synchronously, even if Return arrives before the tick.
    func rejectDraft(_ target: VaporScene.Target) {
        guard let editor, editor.target == target else { return }
        rejected = target
        self.editor = nil
        editor.retire()
        setAccessibilityChildren(order.compactMap { slots[$0]?.element })
        requestFrame()
    }

    // Every frame is complete. A skipped revision needs the full snapshot
    // because its predecessor's changed IDs may never have been presented.
    func apply(_ frame: VaporScene.Frame) {
        defer {
            typesetLines.removeAll(keepingCapacity: true)
            measuredRequest = nil
        }
        if !awaitingFontMetrics, rejected != nil, frame.revision == latest, let scene {
            rejected = nil
            present(scene, rebuild: false)
            return
        }
        guard latest.map({ frame.revision > $0 }) ?? true else {
            // A resized drawable can catch up after the content has settled.
            // Reuse the accepted layers without rebuilding the scene.
            if let display, display.needsReplay, let scene, scene.revision == frame.revision {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                display.paint(order: order, revision: scene.revision, requestedAt: drawingAt)
                CATransaction.commit()
            }
            return
        }
        rejected = nil
        let consecutive = latest.map { frame.revision - $0 == 1 } ?? false
        guard frame.size.width.isFinite, frame.size.height.isFinite,
              Set(frame.nodes.map(\.id)).count == frame.nodes.count else {
            reset()
            latest = frame.revision
            return
        }
        latest = frame.revision
        // A scrolling section can gain or lose visible height every step.
        // The node's own size controls wrapping. Update clips independently.
        // Changing a face can move a caption without changing the height
        // or text of its paragraph. Replace the painted runs as well.
        let rebuild = !consecutive || awaitingFontMetrics
        awaitingFontMetrics = false
        present(frame, rebuild: rebuild)
    }

    private func present(_ frame: VaporScene.Frame, rebuild: Bool) {
        let priorFocus = scene?.focus
        scene = frame
        textLayouts = 0
        let scale = window?.backingScaleFactor ?? 1
        let viewport = CGRect(origin: .zero, size: frame.size).intersection(bounds)
        var incoming = [VaporScene.ID]()
        var children = [NSObject]()
        var input: VaporScene.Node?
        var editorIndex = 0
        var changedChildren = false
        var movedLinks = false
        let panel = frame.nodes.first { $0.style == .panel && $0.target?.intent == .action("read") }
        let priorReceipt = panel.flatMap { slots[$0.id]?.node.motion }
        let switched = reading?.target != panel?.target
        if switched {
            reading = panel?.target.map { VaporSceneReading(owner: self, target: $0) }
            setAccessibilityCustomActions(reading?.actions)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        surface.frame = bounds
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for node in frame.nodes {
                let visible = node.visibleRect.intersection(viewport)
                guard !visible.isEmpty, !visible.isInfinite, node.rect.width.isFinite, node.rect.height.isFinite else { continue }
                let old = slots[node.id]
                let slot = old ?? VaporSceneLayer(node)
                if old == nil { slots[node.id] = slot }
                let focusChanged = priorFocus != frame.focus && (priorFocus == node.id || frame.focus == node.id)
                let force = rebuild || old == nil
                if force || switched && node.role == .text || frame.changed.contains(node.id) || focusChanged || slot.clip.frame != visible {
                    if node.role == .link { movedLinks = true }
                    let element = slot.element
                    let readerText = node.role == .text && panel?.visibleRect.intersects(visible) == true
                    if slot.update(node, visible: visible, host: self, reading: readerText ? reading : nil, scale: scale,
                                   force: force, focused: frame.focus == node.id) { textLayouts += 1 }
                    if element !== slot.element { changedChildren = true }
                }
                incoming.append(node.id)
                if let element = slot.element { children.append(element) }
                if node.role == .editor, node.enabled, node.target?.intent == .edit {
                    input = node
                    editorIndex = children.count
                }
            }
            // The panel stays mounted when the status line is too small.
            // Growing the window must not replay a receipt that arrived then.
            if let panel, let status = slots["reader.status"], priorReceipt != nil || panel.motion != nil {
                let allowed = !switched && !rebuild && allowsSessionMotion && visibleRect.intersects(status.clip.frame)
                status.updateConfirmation(from: priorReceipt, to: panel.motion, allowed: allowed)
            }
        }
        if incoming != order {
            let visible = Set(incoming)
            if let id = selection.slot?.node.id, !visible.contains(id) { selection.clear() }
            for key in order where !visible.contains(key) {
                if slots[key]?.node.role == .link { movedLinks = true }
                slots.removeValue(forKey: key)?.retire()
            }
            order = incoming
            surface.sublayers = order.compactMap { slots[$0]?.clip }
            changedChildren = true
        }
        if let display {
            display.paint(order: order, revision: frame.revision, requestedAt: drawingAt)
        } else if let didPresent, let drawingAt {
            didPresent(.init(requested: drawingAt, drawn: CACurrentMediaTime(), displayed: 0,
                             target: 0, revision: frame.revision, outcome: .native))
        }
        if movedLinks {
            window?.invalidateCursorRects(for: self)
            if let pressedFragment, let pressed,
               slots[pressed.id]?.node.link?.fragments.contains(pressedFragment) != true { cancelCapture() }
        }
        if let held = dragging ?? pressed, !isLive(held) { cancelCapture() }
        if let hoverTarget, !isLive(hoverTarget) || slots[hoverTarget.id]?.clip.frame != hoverRect { clearHover() }
        if editor?.target != input?.target {
            editor?.retire()
            editor = nil
            changedChildren = true
        }
        if let input, let target = input.target, let slot = slots[input.id], target != rejected {
            if editor == nil { changedChildren = true }
            let live = editor ?? VaporSceneEditor(owner: self, target: target)
            editor = live
            live.update(input, visible: slot.clip.frame, focused: frame.focus == input.id,
                        selection: frame.selection, palette: palette)
            children.insert(live.textView, at: editorIndex)
        }
        if changedChildren, !isDecoration {
            setAccessibilityChildren(children)
            if window != nil { NSAccessibility.post(element: self, notification: .layoutChanged) }
        }
    }

    func page(_ anchor: VaporSceneReading, direction: CGFloat) -> Bool {
        guard window != nil, reading === anchor, let scene, let onInput,
              let panel = slots[anchor.target.id], panel.node.target == anchor.target else { return false }
        let area = panel.clip.frame
        let rect = scene.nodes.first {
            ($0.role == .text || $0.target?.intent == .inspect) && area.contains($0.clip) && $0.clip != area
        }?.clip ?? area
        guard !rect.isEmpty else { return false }
        // Leave at least one line of overlap, even with a short reading pane.
        onInput(.scroll(CGPoint(x: rect.midX, y: rect.midY), direction * max(1, rect.height - 20)))
        return true
    }

    func press(_ element: VaporSceneElement, id: VaporScene.ID, target: VaporScene.Target) -> Bool {
        guard window != nil, let slot = slots[id], slot.element === element,
              slot.node.role == .button || slot.node.role == .link,
              slot.node.enabled, slot.node.target == target, let onInput else { return false }
        let rect = slot.node.role == .link ? linkFragment(in: slot) ?? .zero : slot.clip.frame
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard !rect.isEmpty, acceptsScenePoint(center), scene?.hit(center) == target,
              acceptsAction(target) else { return false }
        onInput(.activate(target))
        return true
    }

    /// The accessibility action takes the first visible piece. A pointer
    /// action belongs to the exact piece the person pressed, even after wrap.
    func linkFragment(in slot: VaporSceneLayer, at point: CGPoint? = nil) -> CGRect? {
        guard let link = slot.node.link, let target = slot.node.target, isLive(target) else { return nil }
        let visible = visibleRect.intersection(bounds).intersection(slot.clip.frame)
        for fragment in link.fragments {
            let part = fragment.intersection(visible)
            guard !part.isEmpty, point.map(part.contains) ?? true,
                  scene?.hit(CGPoint(x: part.midX, y: part.midY)) == target else { continue }
            return part
        }
        return nil
    }

    private func activateLink(_ target: VaporScene.Target, at point: CGPoint) {
        guard acceptsScenePoint(point), let slot = slots[target.id],
              let part = linkFragment(in: slot, at: point) else { return }
        activatedFragment = part
        defer { activatedFragment = nil }
        onInput?(.activate(target))
    }

    private func acceptsAction(_ target: VaporScene.Target) -> Bool {
        if target.intent == .action("summaries"), editor?.textView.hasMarkedText() == true { return false }
        guard target.intent == .send || target.intent == .action("steer") else { return true }
        guard let editor, editor.target.epoch == target.epoch, editor.target.session == target.session,
              let field = slots[editor.target.id]?.node, field.target == editor.target else { return false }
        return editor.containsCommittedText(field.text)
    }

    private func point(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // A parent can allow drawing outside the view. Only the part inside
    // both the viewport and this surface can accept a click or a drop.
    func acceptsScenePoint(_ point: CGPoint) -> Bool {
        bounds.contains(point) && visibleRect.contains(point)
    }

    private func isLive(_ target: VaporScene.Target) -> Bool {
        guard let node = slots[target.id]?.node else { return false }
        return node.enabled && node.target == target
    }

    @objc private func lostCapture(_ note: Notification) {
        updateMotion(allowed: false)
        cancelReview?()
        clearHover()
        cancelCapture()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if onHover == nil {
            if let tracking { removeTrackingArea(tracking) }
            tracking = nil
            clearHover()
        } else if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                                             .mouseMoved, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            tracking = area
            addTrackingArea(area)
        }
    }

    func clearHover() {
        guard hoverTarget != nil else { return }
        hoverTarget = nil
        hoverRect = nil
        onHover?(nil)
    }

    override func mouseMoved(with event: NSEvent) {
        guard onHover != nil, pressed == nil, dragging == nil, !selection.extending else { return }
        let at = point(event)
        guard acceptsScenePoint(at), let target = scene?.hit(at), isLive(target) else { clearHover(); return }
        switch target.intent {
        case .select, .action("menu"):
            guard target != hoverTarget else { return }
            hoverTarget = target
            hoverRect = slots[target.id]?.clip.frame
            onHover?(target)
        default: clearHover()
        }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { clearHover() }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard reading != nil else { return }
        for id in order {
            guard let fragments = slots[id]?.node.link?.fragments else { continue }
            for fragment in fragments { addCursorRect(fragment, cursor: .pointingHand) }
        }
    }

    private func cancelCapture() {
        pressedFragment = nil
        selection.stop()
        pressed = nil
        if dragging != nil {
            dragging = nil
            onCancelDrag?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        cancelCapture()
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        let at = point(event)
        if acceptsScenePoint(at), let front = scene?.nodes.last(where: {
            $0.role != .link && ($0.role != nil || $0.style == .panel) && $0.visibleRect.contains(at)
        }), front.role == .text, front.enabled, let layer = slots[front.id], layer.layout != nil {
            guard window?.makeFirstResponder(self) == true else { return }
            selection.begin(layer, at: at, count: event.clickCount, shift: event.modifierFlags.contains(.shift))
            if event.clickCount == 1, event.modifierFlags.intersection([.shift, .option, .command]).isEmpty,
               let target = scene?.hit(at), let link = slots[target.id]?.node.link,
               link.passage === layer.node.passage, let fragment = link.fragments.first(where: { $0.contains(at) }) {
                pressPoint = at
                pressed = target
                pressedFragment = fragment
            }
            if selection.slot != nil { onTextFocus?() }
            return
        }
        selection.clear()
        // Check before changing responders, which can commit marked text.
        guard acceptsScenePoint(at), let target = scene?.hit(at), acceptsAction(target) else { return }
        if editor?.target == target, let editor { window?.makeFirstResponder(editor.textView); return }
        // Reading in place leaves the native draft and its input method
        // alone until the person explicitly moves focus.
        if target.intent == .action("toSummary") || target.intent == .action("toLatest") ||
           target.intent == .action("original") || target.intent == .action("earlier"),
           let editor, window?.firstResponder === editor.textView {
            pressed = target
            pressPoint = at
            return
        }
        window?.makeFirstResponder(self)
        pressed = target
        pressPoint = at
        onInput?(.focus(target))
    }

    // This is a local gesture. No pasteboard, drag image or system session
    // can keep a session identity alive after access is lost.
    override func mouseDragged(with event: NSEvent) {
        let at = point(event)
        if selection.extending {
            if let fragment = pressedFragment, fragment.contains(at),
               hypot(at.x - pressPoint.x, at.y - pressPoint.y) <= 3 { return }
            pressed = nil
            pressedFragment = nil
            selection.drag(to: at)
            return
        }
        if let source = pressed, case .select = source.intent {
            guard hypot(at.x - pressPoint.x, at.y - pressPoint.y) >= 4 else { return }
            pressed = nil
            clearHover()
            guard isLive(source), let layer = slots[source.id],
                  onDrag?(source, layer.clip.frame, event) == true else { return }
            dragging = source
        }
        if dragging != nil { _ = hover(at) }
    }

    /// An ellipsis is a separate keyboard button, but it still belongs to the
    /// card under the pointer for menus and drops. Only the same epoch counts.
    private func contextTarget(at point: CGPoint) -> VaporScene.Target? {
        guard acceptsScenePoint(point), let target = scene?.hit(point), isLive(target) else { return nil }
        guard target.intent == .action("menu") else { return target }
        guard let id = target.session else { return nil }
        return scene?.nodes.last { node in
            guard node.visibleRect.contains(point), let card = node.target,
                  card.epoch == target.epoch, case .select(let identity) = card.intent else { return false }
            return id.utf8.elementsEqual(identity.utf8) && isLive(card)
        }?.target
    }

    private enum Destination {
        case card(VaporScene.Target, CGRect)
        case peer
    }

    private func hover(_ at: NSPoint) -> Destination? {
        guard let source = dragging, isLive(source) else { cancelCapture(); return nil }
        if let target = contextTarget(at: at), case .select = target.intent, let layer = slots[target.id] {
            let rect = layer.clip.frame
            guard onHoverDrop?(target, rect, at) == true, dragging == source,
                  isLive(source), contextTarget(at: at) == target, layer.clip.frame == rect else { return nil }
            return .card(target, rect)
        }
        guard let onExternalDrag else { _ = onHoverDrop?(nil, .zero, at); return nil }
        // A disabled row, a reader panel or a covered control must never
        // deliver a drop through the local surface to another section.
        let occupied = acceptsScenePoint(at) && scene?.nodes.contains { node in
            (node.role != nil || node.style == .panel) && node.visibleRect.contains(at)
        } == true
        guard !occupied, let root = window?.contentView, root.bounds.contains(convert(at, to: root)),
              onExternalDrag(at, false), dragging == source, isLive(source) else {
            cancelCapture()
            return nil
        }
        return .peer
    }

    override func mouseUp(with event: NSEvent) {
        if selection.extending {
            let target = pressed, fragment = pressedFragment
            cancelCapture()
            let at = point(event)
            guard let target, let fragment, fragment.contains(at), acceptsScenePoint(at),
                  hypot(at.x - pressPoint.x, at.y - pressPoint.y) <= 3, scene?.hit(at) == target,
                  let link = slots[target.id]?.node.link, link.passage === selection.slot?.node.passage,
                  selection.slot?.selectedRange?.length == 0 else { return }
            activateLink(target, at: at)
            return
        }
        if pressedFragment != nil { cancelCapture(); return }
        if dragging != nil {
            let at = point(event)
            guard let destination = hover(at) else { cancelCapture(); return }
            dragging = nil
            let accepted: Bool? = switch destination {
            case let .card(target, rect): onDrop?(target, rect, at)
            case .peer: onExternalDrag?(at, true)
            }
            if accepted != true { onCancelDrag?() }
            return
        }
        let down = pressed
        pressed = nil
        let at = point(event)
        guard let down, acceptsScenePoint(at), scene?.hit(at) == down, acceptsAction(down) else { return }
        onInput?(.activate(down))
    }

    override func rightMouseDown(with event: NSEvent) {
        cancelCapture()
        let at = point(event)
        if let target = scene?.hit(at), slots[target.id]?.node.role == .link {
            activateLink(target, at: at)
            return
        }
        guard let target = contextTarget(at: at) else { return }
        onInput?(.context(target, at))
    }

    override func scrollWheel(with event: NSEvent) {
        if pressedFragment != nil { cancelCapture() }
        clearHover()
        if passesWheelToViewport {
            if let enclosingScrollView { enclosingScrollView.scrollWheel(with: event) }
            else { super.scrollWheel(with: event) }
            return
        }
        let at = point(event)
        let delta = -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 24)
        guard acceptsScenePoint(at), delta.isFinite, delta != 0 else { return }
        onInput?(.scroll(at, delta))
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            if pressedFragment != nil { cancelCapture() }
            selection.clear()
        }
        return resigned
    }

    override func selectAll(_ sender: Any?) {
        guard window?.firstResponder === self, selection.slot != nil else { return super.selectAll(sender) }
        selection.all()
    }

    @objc func copy(_ sender: Any?) {
        guard window?.firstResponder === self else { return }
        copySelection { text in
            let board = NSPasteboard.general
            board.clearContents()
            board.setString(text, forType: .string)
        }
    }

    @discardableResult
    func copySelection(_ write: (String) -> Void) -> Bool {
        if let node = selection.slot?.node, reading != nil || node.passage != nil {
            guard let target = reading?.target, permitsCopy?(node, target) == true else {
                selection.clear()
                return false
            }
        }
        return selection.copy(write)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, selection.slot != nil,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a": selectAll(nil); return true
            case "c" where selection.value != nil: copy(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// The window's grid shortcuts must leave focused controls and links alone.
    func handlesActivation(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self, let id = scene?.focus,
              let role = slots[id]?.node.role, role == .button || role == .link,
              event.modifierFlags.intersection([.shift, .control, .command, .option]).isEmpty else { return false }
        return event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49
    }

    /// Skip the scene's own native text client when leaving a virtual
    /// control. A key view loop can contain only this scene and its editor.
    func moveOutside(backwards: Bool) {
        guard let window, window.firstResponder === self || window.firstResponder === editor?.textView else { return }
        var visited = Set([ObjectIdentifier(self)])
        var cursor: NSView = self
        while let next = backwards ? cursor.previousValidKeyView : cursor.nextValidKeyView,
              visited.insert(ObjectIdentifier(next)).inserted {
            if !next.isDescendant(of: self), next.window === window, window.makeFirstResponder(next) { return }
            cursor = next
        }
        window.makeFirstResponder(nil)
    }

    override func keyDown(with event: NSEvent) {
        if handlesActivation(event) {
            if !event.isARepeat, let id = scene?.focus, let slot = slots[id],
               let element = slot.element, let target = slot.node.target {
                _ = press(element, id: id, target: target)
            }
            return
        }
        if event.keyCode == 53, selection.slot != nil { cancelCapture(); selection.clear(); return }
        if event.keyCode == 53, dragging != nil || pressed != nil { cancelCapture(); return }
        guard event.modifierFlags.intersection([.control, .command, .option]).isEmpty else {
            return super.keyDown(with: event)
        }
        let key: VaporScene.Key
        switch event.keyCode {
        case 126: key = .up
        case 125: key = .down
        case 123: key = .left
        case 124: key = .right
        case 115: key = .home
        case 119: key = .end
        case 116: key = .pageUp
        case 121: key = .pageDown
        case 36, 76: key = .enter
        case 53: key = .escape
        case 48: key = event.modifierFlags.contains(.shift) ? .backTab : .tab
        default: return super.keyDown(with: event)
        }
        if let reading, scene?.nodes.contains(where: { $0.style == .background }) != true {
            if key == .pageUp || key == .pageDown {
                if page(reading, direction: key == .pageUp ? -1 : 1) { return }
            }
        }
        onInput?(.key(key))
    }
}
