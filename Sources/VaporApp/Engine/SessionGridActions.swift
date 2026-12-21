// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import VaporMacCore
import VaporUI

/// Keep the renderer out of the action and ordering policy. One press binds
/// one visible session for the lifetime of its menu or local drag.
@MainActor
final class SessionGridActions {
    private let store: PoolStore
    private let model: MainWindowModel
    private let bindings: SessionBindings
    private let overlay: VaporOverlayCoordinator

    init(store: PoolStore, model: MainWindowModel, bindings: SessionBindings, overlay: VaporOverlayCoordinator) {
        self.store = store
        self.model = model
        self.bindings = bindings
        self.overlay = overlay
    }

    private struct Target {
        let card: VaporScene.Card
        let section: GridSection
        let marks: UUID

        func matches(_ other: VaporScene.Card?) -> Bool {
            other?.epoch == card.epoch && other?.id == card.id
        }
    }

    private func target(_ card: VaporScene.Card) -> (Target, TaskRecord)? {
        guard let row = bindings.resolve(card) else { return nil }
        let sections = model.gridSections(store, rows: model.arrangement(store))
        guard sections.owner(of: row) == nil, let section = sections.layout.section(of: card.id),
              model.showsArchive == (section == .archived) else { return nil }
        return (Target(card: card, section: section, marks: store.marks.revision), row)
    }

    private func current(_ original: Target) -> TaskRecord? {
        guard original.marks == store.marks.revision, let (live, row) = target(original.card),
              original.section == live.section else { return nil }
        return row
    }

    private struct Menu {
        let token = UUID()
        let target: Target
        let node: VaporViewNode
        var instance: UUID?
        var id: String { "main.session." + target.card.id }
    }

    private var menu: Menu?

    private func dismissMenu() {
        guard let menu else { return }
        self.menu = nil
        if overlay.activeMenu?.instance == menu.instance { overlay.dismissGridActions(menu.id) }
    }

    @discardableResult
    func showMenu(_ card: VaporScene.Card, at point: CGPoint, in view: VaporSceneView,
                  slots: VaporSessionSlotProjection) -> Bool {
        cancelDrag()
        dismissMenu()
        guard view.acceptsScenePoint(point), let window = view.window, let host = overlay.hostHandle.view,
              host.window === window, let (target, row) = target(card) else { return false }
        let anchor = host.convert(point, from: view)
        guard host.bounds.contains(anchor) else { return false }
        let x = anchor.x - host.bounds.minX
        let y = host.isFlipped ? anchor.y - host.bounds.minY : host.bounds.maxY - anchor.y
        let defaults = GridMenu.items(task: row, store: store, model: model, section: target.section)
        let node = slots.node(.sessionRowContextMenu, task: row)
        let entry = Menu(target: target, node: node)
        var items = defaults
        if target.section != .archived {
            let custom = VaporSessionMenu.items(node: node, defaults: defaults, hasPrompt: !row.prompt.isEmpty,
                                                onAction: SessionActions.slotHandler(for: row, store: store))
            items = GridMenu.withTerminalActions(custom, defaults: defaults)
        }
        guard !items.isEmpty else { return false }
        // The coordinator dismisses before invoking a command. Consume the
        // original token once, even on rejection, and recheck live slot rights.
        let checked = items.map { item in
            VaporMenuItem(id: item.id, title: item.title, subtitle: item.subtitle, detail: item.detail,
                          shortcut: item.shortcut, providerIcon: item.providerIcon, dotColor: item.dotColor,
                          glyph: item.glyph, isDestructive: item.isDestructive,
                          isDividerBefore: item.isDividerBefore, accessibilityId: item.accessibilityId) { [weak self] in
                guard let self, self.menu?.token == entry.token, let instance = self.menu?.instance,
                      self.overlay.invokingMenu == instance else { return }
                self.menu = nil
                guard !self.overlay.isMenuOpen, let live = self.current(target),
                      slots.node(.sessionRowContextMenu, task: live) == node else { return }
                item.action()
            }
        }
        menu = entry
        overlay.open(id: entry.id, anchorRect: CGRect(x: x, y: y, width: 1, height: 1),
                     minWidth: 180, maxWidth: 220, items: checked)
        menu?.instance = overlay.activeMenu?.instance
        return true
    }

    private struct Hover {
        let target: Target
        let frame: CGRect
    }

    private var source: Target?
    private var destination: Hover?
    private weak var receiver: SessionGridActions?

    func beginDrag(_ card: VaporScene.Card) -> Bool {
        cancelDrag()
        dismissMenu()
        guard !overlay.isMenuOpen, !model.showsArchive, let (target, _) = target(card) else { return false }
        source = target
        return true
    }

    /// Movement inside one cell is constant work. A replacement under a
    /// stationary pointer cannot claim the last hover on mouse-up.
    func hover(_ card: VaporScene.Card?, frame: CGRect, at point: CGPoint,
               in section: SessionGridActions? = nil) -> Bool {
        let peer = section ?? self
        guard let source, source.marks == store.marks.revision, !model.showsArchive,
              peer.store === store, peer.model === model, peer.overlay === overlay,
              !model.sessionsCovered, !overlay.isMenuOpen else { cancelDrag(); return false }
        if let prior = destination, prior.frame.contains(point) {
            guard receiver === peer, prior.target.matches(card), prior.frame == frame else { cancelDrag(); return false }
            return true
        }
        destination = nil
        receiver = nil
        guard let card, source.card.id != card.id, !frame.isInfinite, !frame.isEmpty, frame.contains(point),
              let (target, _) = peer.target(card), target.section.isOrderedByPerson,
              source.section == target.section || target.section == .pinned else { return false }
        destination = Hover(target: target, frame: frame)
        receiver = peer
        return true
    }

    func drop(on card: VaporScene.Card, frame: CGRect, at point: CGPoint,
              in section: SessionGridActions? = nil) -> Bool {
        defer { cancelDrag() }
        guard let source, let destination, let receiver, receiver === (section ?? self),
              !model.showsArchive, !overlay.isMenuOpen, !model.sessionsCovered,
              destination.frame == frame, frame.contains(point), destination.target.matches(card),
              let row = receiver.current(destination.target), current(source) != nil,
              SessionGrid.drop(source.card.id, on: card.id, layout: model.layout(store), marks: store.marks.marks) != nil
        else { return false }
        return GridMenu.drop([source.card.id], on: row, store: store, model: model)
    }

    func cancelDrag() {
        source = nil
        destination = nil
        receiver = nil
    }

    func reconcile(_ visible: [String: VaporScene.Card], slots: VaporSessionSlotProjection) {
        if let source {
            if source.marks != store.marks.revision || !source.matches(visible[source.card.id]) ||
                model.showsArchive || model.sessionsCovered || overlay.isMenuOpen {
                cancelDrag()
            } else if let destination, receiver === self ?
                        !destination.target.matches(visible[destination.target.card.id]) :
                        receiver?.current(destination.target) == nil {
                cancelDrag()
            }
        }
        if let menu {
            guard overlay.activeMenu?.instance == menu.instance, menu.target.matches(visible[menu.target.card.id]),
                  let row = current(menu.target), slots.node(.sessionRowContextMenu, task: row) == menu.node
            else { dismissMenu(); return }
        }
    }

    func detach() {
        cancelDrag()
        dismissMenu()
    }
}
