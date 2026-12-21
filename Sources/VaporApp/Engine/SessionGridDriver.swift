// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import VaporMacCore
import VaporUI

/// One viewport consumes a slice of the ordinary session document. Keep
/// presentation invalidation independent of updates to the scrolling clip.
@MainActor
final class SessionGridDriver: SessionSurfaceDriver {
    private weak var host: SessionSceneClip?
    let overlay: VaporOverlayCoordinator
    let actions: SessionGridActions
    private var grid: SessionGridBand.Document?
    private var rows: MainWindowModel.GridArrangement?
    private var map: SessionMap?
    private var slots: VaporSessionSlotProjection?
    private weak var activity: SessionScrollActivity?
    private var complete: (() -> Void)?
    private var watch: [String: UInt64] = [:]
    private var version: UInt64 = 0
    private var updates = Set<String>()
    private var chrome: UInt64?
    private var unsupported = false
    private var exposed = false

    init(store: PoolStore, model: MainWindowModel, overlay: VaporOverlayCoordinator) {
        self.overlay = overlay
        let owner = SessionBindings(store: store, model: model)
        actions = SessionGridActions(store: store, model: model, bindings: owner, overlay: overlay)
        super.init(store: store, model: model, bindings: owner)
    }

    func mount(_ host: SessionSceneClip) {
        self.host = host
        host.driver = self
        let view = host.viewport
        view.pendingSize = { [weak host] in host?.nextFrame.size }
        attach(view)
        view.passesWheelToViewport = true
        view.onHover = { [weak self] target in
            guard let self else { return }
            let key = target.flatMap { engine.resolve($0)?.id ?? $0.session }
            engine.hover(key)
            if engine.needsFrame { self.view?.requestFrame() }
        }
        view.onDrag = { [weak self] target, _, _ in
            guard let self, let card = engine.resolve(target) else { return false }
            return actions.beginDrag(card)
        }
        view.onHoverDrop = { [weak self] target, frame, at in
            guard let self else { return false }
            return actions.hover(target.flatMap { engine.resolve($0) }, frame: frame, at: at)
        }
        view.onDrop = { [weak self] target, frame, at in
            guard let self, let card = engine.resolve(target) else { return false }
            return actions.drop(on: card, frame: frame, at: at)
        }
        view.onExternalDrag = { [weak self] point, commit in
            self?.cross(point, release: commit) == true
        }
        view.onCancelDrag = { [weak self] in self?.actions.cancelDrag() }
    }

    func configure(grid: SessionGridBand.Document, rows: MainWindowModel.GridArrangement, map: SessionMap?,
                   slots: VaporSessionSlotProjection, activity: SessionScrollActivity?, complete: @escaping () -> Void) {
        guard let view else { return }
        self.complete = complete
        if self.grid?.ids != grid.ids {
            unsupported = !engine.replaceOrder(grid.ids)
            watch.removeAll(keepingCapacity: true)
        } else if self.rows !== rows || self.slots != slots || self.map != map || self.activity !== activity {
            engine.invalidateCards()
            watch.removeAll(keepingCapacity: true)
        }
        self.grid = grid
        self.rows = rows
        self.map = map
        self.slots = slots
        self.activity = activity
        view.requestFrame()
    }

    override func detach() {
        host?.driver = nil
        host?.stop()
        host = nil
        view?.pendingSize = nil
        view?.onHover = nil
        view?.onDrag = nil
        view?.onHoverDrop = nil
        view?.onDrop = nil
        view?.onExternalDrag = nil
        view?.onCancelDrag = nil
        actions.detach()
        super.detach()
        watch.removeAll()
        updates.removeAll()
        chrome = nil
        grid = nil
        rows = nil
        slots = nil
        map = nil
        activity = nil
        complete = nil
        unsupported = false
        exposed = false
    }

    /// Every live row subscribes to its own record, summary, minute and slot.
    /// A batch of changes invalidates each entry at most once per frame.
    private func card(_ key: String) -> VaporScene.Card? {
#if DEBUG
        let meter = SessionGridMeasurement.active?.opening
        let previous = meter?.begin(.card)
        defer { meter?.end(previous) }
#endif
        version &+= 1
        let stamp = version
        watch[key] = stamp
        return withObservationTracking {
            guard let row = rows?[key], let slots,
                  let value = bindings.decoratedCard(row, slots: slots, map: map, activity: activity) else {
                unsupported = true
                return nil
            }
            return value
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.watch[key] == stamp else { return }
                self.updates.insert(key)
                self.view?.requestFrame()
            }
        }
    }

    private func observeWindow() {
        guard chrome == nil else { return }
        version &+= 1
        let stamp = version
        chrome = stamp
        withObservationTracking {
            engine.select(model.pane == .sessions ? model.selection : nil)
            _ = overlay.keyboardContextMenuID
            _ = overlay.activeMenu?.instance
            _ = store.marks.revision
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.chrome == stamp else { return }
                self.chrome = nil
                self.view?.requestFrame()
            }
        }
    }

    override func tick() {
#if DEBUG
        let meter = SessionGridMeasurement.active?.opening
        let previous = meter?.begin(.viewport)
        defer { meter?.end(previous) }
#endif
        guard let host, let view, let grid, let slots else { return }
        let clip = host.align()
        guard !clip.isEmpty else {
            guard exposed else { return }
            exposed = false
            actions.detach()
            bindings.trim(to: [])
            watch.removeAll()
            engine.invalidateCards()
            view.reset()
            return
        }
        exposed = true
        observeWindow()
        if !updates.isEmpty {
            engine.invalidateCards(updates)
            updates.removeAll(keepingCapacity: true)
        }
        engine.viewport(clip.size, at: clip.minY, columns: min(grid.columns, grid.ids.count), height: grid.size.height)
        paint { self.card($0) }
        if unsupported {
            actions.detach()
            view.reset()
            complete?()
            return
        }
        let visible = engine.visible
        watch = watch.filter { visible[$0.key] != nil }
        bindings.trim(to: Set(visible.keys))
        actions.reconcile(visible, slots: slots)
        if let key = model.selection, overlay.keyboardContextMenuID == "main.session." + key,
           let card = visible[key], let area = view.slots[VaporScene.Card.key(key)]?.clip.frame, !area.isEmpty {
            overlay.keyboardContextMenuID = nil
            _ = actions.showMenu(card, at: CGPoint(x: area.midX, y: area.midY), in: view, slots: slots)
        }
    }

    override func receive(_ event: VaporScene.Input) {
        guard exposed, let view, let slots, !model.sessionsCovered, !overlay.isMenuOpen else { return }
        if case .key(let key) = event, navigate(key, in: view) { return }
        switch engine.input(event) {
        case .moveOutside(let backwards):
            view.moveOutside(backwards: backwards)
        case .select(let card):
            _ = bindings.select(card)
        case .menu(let card, let point):
            _ = actions.showMenu(card, at: point, in: view, slots: slots)
        default: break
        }
        if engine.needsFrame { view.requestFrame() }
    }

    /// Local drags stay inside one window. Use the frontmost view to find
    /// the destination and translate its clipped cell into the source
    /// coordinates. A covered, detached or replaced cell cannot take a drop.
    private func cross(_ point: CGPoint, release: Bool) -> Bool {
        guard let view, exposed, let root = view.window?.contentView,
              let scroll = view.enclosingScrollView, let parent = root.superview else { return false }
        let at = view.convert(point, to: parent)
        guard let other = root.hitTest(at) as? VaporSceneView, other !== view,
              other.enclosingScrollView === scroll, let section = other.superview as? SessionSceneClip,
              let peer = section.driver, peer.exposed, peer.view === other else {
            _ = actions.hover(nil, frame: .zero, at: point)
            return !release
        }
        let local = view.convert(point, to: other)
        guard other.acceptsScenePoint(local), let target = other.scene?.hit(local),
              let card = peer.engine.resolve(target), let slot = other.slots[target.id] else {
            _ = actions.hover(nil, frame: .zero, at: point)
            return !release
        }
        let rect = other.convert(slot.clip.frame, to: view)
        if release { return actions.drop(on: card, frame: rect, at: point, in: peer.actions) }
        return actions.hover(card, frame: rect, at: point, in: peer.actions)
    }

    /// The window knows about Missions, pending prompts and adjacent sections.
    /// A physical arrow must never be trapped inside the current clip.
    private func navigate(_ key: VaporScene.Key, in view: VaporSceneView) -> Bool {
        switch key {
        case .left, .right, .up, .down:
            engine.releaseFocus()
            model.moveSelection(by: key == .up || key == .left ? -1 : 1, store: store,
                                across: key == .left || key == .right)
        case .home, .end:
            engine.releaseFocus()
            model.moveToBoundary(last: key == .end, store: store)
        case .pageUp, .pageDown:
            guard let scroll = view.enclosingScrollView else { return false }
            if key == .pageUp { scroll.pageUp(nil) } else { scroll.pageDown(nil) }
        case .enter where model.selection != nil && (engine.focus == nil || model.selection != engine.selected):
            model.openPanelNow(focus: true)
        default: return false
        }
        view.requestFrame()
        return true
    }
}
