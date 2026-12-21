// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

/// A review lives at one glyph fragment in one reader. Never open the URL
/// sent by a stale SwiftUI button, an accessibility object or a new turn.
@MainActor
final class SessionLinkReview {
    private weak var view: VaporSceneView?
    private weak var overlays: VaporOverlayCoordinator?
    private weak var bindings: SessionBindings?
    private weak var slot: VaporSceneLayer?
    private let id = UUID().uuidString
    private let target: VaporScene.Target
    private let fragment: CGRect
    private let anchor: CGRect

    private init(_ target: VaporScene.Target, slot: VaporSceneLayer, fragment: CGRect, anchor: CGRect,
                 view: VaporSceneView, overlays: VaporOverlayCoordinator, bindings: SessionBindings) {
        self.target = target
        self.fragment = fragment
        self.anchor = anchor
        self.slot = slot
        self.view = view
        self.overlays = overlays
        self.bindings = bindings
    }

    private static func anchor(_ part: CGRect, slot: VaporSceneLayer, in view: VaporSceneView,
                               overlays: VaporOverlayCoordinator) -> CGRect? {
        guard let host = overlays.hostHandle.view, let window = view.window, window === host.window,
              !view.isHiddenOrHasHiddenAncestor,
              view.linkFragment(in: slot, at: .init(x: part.midX, y: part.midY)) == part else { return nil }
        let rect = view.convert(part, to: host)
        return CGRect(x: rect.minX - host.bounds.minX,
                      y: host.isFlipped ? rect.minY - host.bounds.minY : host.bounds.maxY - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    static func present(_ target: VaporScene.Target, in view: VaporSceneView, bindings: SessionBindings,
                        overlays: VaporOverlayCoordinator, open: OpenURLAction) -> SessionLinkReview? {
        guard !overlays.isMenuOpen, let host = overlays.hostHandle.view,
              let slot = view.slots[target.id], slot.node.target == target, slot.node.role == .link,
              let link = slot.node.link, let address = link.address, bindings.permits(link.passage, target: target),
              let fragment = view.activatedFragment ?? view.linkFragment(in: slot),
              let anchor = anchor(fragment, slot: slot, in: view, overlays: overlays) else { return nil }
        let review = SessionLinkReview(target, slot: slot, fragment: fragment, anchor: anchor,
                                       view: view, overlays: overlays, bindings: bindings)
        guard let card = ReaderMarkdown.review(address, available: host.bounds.size,
                                               open: review.action(open),
                                               current: { [weak review] in review?.current == true },
                                               dismiss: { [weak review] in review?.dismiss() }) else { return nil }
        overlays.showHoverCard(id: review.id, anchorRect: anchor, prefersAbove: false, interactive: true, content: card)
        return review
    }

    var current: Bool {
        guard let overlays, overlays.hoverCard?.id == id, let view, let slot, view.slots[target.id] === slot,
              slot.node.target == target, let link = slot.node.link,
              Self.anchor(fragment, slot: slot, in: view, overlays: overlays) == anchor else { return false }
        return bindings?.permits(link.passage, target: target) == true
    }

    /// Assistive activation can leave the native editor as first responder.
    /// Keep any composition bytes but do not submit or activate a control
    /// underneath the review, even if its paragraph has just been withdrawn.
    func intercepts(_ input: VaporScene.Input) -> Bool {
        guard overlays?.hoverCard?.id == id else { return false }
        switch input {
        case .draft, .focus: return false
        case .scroll:
            dismiss()
            return false
        case .key(.escape):
            dismiss()
            return true
        default: return true
        }
    }

    func action(_ open: OpenURLAction) -> OpenURLAction {
        OpenURLAction { [weak self] url in
            guard let self, self.current,
                  self.slot?.node.link?.address == url.absoluteString else { return .discarded }
            self.dismiss()
            open(url)
            return .handled
        }
    }

    func dismiss() {
        overlays?.hideHoverCard(id: id)
    }
}
