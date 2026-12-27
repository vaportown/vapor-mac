// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

#if DEBUG
extension EnvironmentValues {
    @Entry var sessionSceneSnapshot: SnapshotRenderer.SceneFixture?
}
#endif

/// Keep the grid and reader on the same route. The hidden journey needs
/// SwiftUI accessibility for the surrounding panel and link review while
/// it exercises the retained views of its own synthetic store.
struct SessionSceneSupport: DynamicProperty {
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityEnabled) private var accessibility
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    #if DEBUG
    @Environment(\.sessionSceneSnapshot) private var snapshot
    #endif

    @MainActor func permits(_ store: PoolStore) -> Bool {
        guard direction == .leftToRight, !voiceOver, !switchControl else { return false }
        #if DEBUG
        if snapshot?.store === store { return true }
        #endif
        return !accessibility
    }
}

/// Keep the existing scroll document, section headers and reveal coordinates.
/// A section reserves its logical extent but owns only one viewport of artwork.
struct SessionSceneSection: ViewModifier {
    let grid: SessionGridBand.Document?
    let rows: MainWindowModel.GridArrangement
    let map: SessionMap?
    let store: PoolStore
    let model: MainWindowModel
    let overlay: VaporOverlayCoordinator

    var support = SessionSceneSupport()
    @Environment(\.vaporSessionSlotProjection) private var slots
    @State private var complete = false

    func body(content: Content) -> some View {
        // spec[impl session.grid.topics]
        // Mapped cells share their hover and outline with the named topic key.
        if let grid, !grid.ids.isEmpty, map == nil, !model.compatibilityFixture,
           support.permits(store), !complete, !model.sessionsCovered, store.isMainWindowOpen {
            let index = Dictionary(grid.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            Color.clear
                .frame(width: grid.extent.width, height: grid.extent.height)
                .background {
                    GeometryReader { geo in
                        let origin = geo.frame(in: .named("summaryDocument")).origin
                        let selected = model.pane == .sessions ? model.selection : nil
                        let frame = selected.flatMap { index[$0] }.map {
                            grid.rect($0, origin: geo.frame(in: .named("vaporSessionGrid")).origin)
                        }
                        SessionDocumentFrames(grid: grid, index: index, origin: origin)
                            .equatable()
                            .preference(key: SelectedSessionFrameKey.self, value: frame ?? .zero)
                    }
                }
                .overlay(alignment: .topLeading) {
                    SessionSceneViewport(grid: grid, rows: rows, map: map, store: store, model: model,
                                         overlay: overlay, slots: slots) { complete = true }
                }
                .privacySensitive()
        } else {
            // Queued drafts, arbitrary plug-in visuals, assistive enumeration
            // of offscreen rows and mirrored grids keep their complete views.
            content
                .onChange(of: ObjectIdentifier(rows)) { _, _ in complete = false }
                .onChange(of: slots) { _, _ in complete = false }
        }
    }
}

private struct SessionSceneViewport: NSViewRepresentable {
    let grid: SessionGridBand.Document
    let rows: MainWindowModel.GridArrangement
    let map: SessionMap?
    let store: PoolStore
    let model: MainWindowModel
    let overlay: VaporOverlayCoordinator
    let slots: VaporSessionSlotProjection
    let complete: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sessionScroll) private var activity

    func makeCoordinator() -> SessionGridDriver {
        SessionGridDriver(store: store, model: model, overlay: overlay)
    }

    func makeNSView(context: Context) -> SessionSceneClip {
        let container = SessionSceneClip(frame: .zero)
        context.coordinator.mount(container)
        return container
    }

    func updateNSView(_ host: SessionSceneClip, context: Context) {
#if DEBUG
        let meter = SessionGridMeasurement.active?.opening
        let previous = meter?.begin(.configure)
        defer { meter?.end(previous) }
#endif
        let driver = context.coordinator
        host.viewport.sessionMotionSuspended = reduceMotion || contrast == .increased
            || activity?.scrolling == true || overlay.isMenuOpen || !model.filter.isEmpty || model.showsArchive
        driver.appearance(scheme: scheme, contrast: contrast)
        driver.configure(grid: grid, rows: rows, map: map, slots: slots, activity: activity, complete: complete)
    }

    static func dismantleNSView(_ host: SessionSceneClip, coordinator: SessionGridDriver) {
        coordinator.detach()
    }
}

@MainActor
final class SessionSceneClip: NSView {
    let viewport = VaporSceneView(frame: .zero)
    weak var driver: SessionGridDriver?
    private weak var observed: NSClipView?
    private var grew = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(viewport)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observe()
        viewport.clearHover()
        viewport.requestFrame()
    }

    override func layout() {
        super.layout()
        observe()
        viewport.requestFrame()
    }

    private func observe() {
        let next = window == nil ? nil : enclosingScrollView?.contentView
        guard next !== observed else { return }
        stop()
        if let next {
            observed = next
            next.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                                   name: NSView.boundsDidChangeNotification, object: next)
        }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observed)
        observed = nil
    }

    @objc func scrolled() {
        viewport.clearHover()
        let current = viewport.frame
        let next = nextFrame
        guard next != current else { return }
        // A first shift after growth or a shrinking clip can expose a strip
        // at either end. Keep contained shrinks and steady shifts on the clock.
        let shifted = (grew || next.height < current.height) && !next.isEmpty && !current.contains(next)
        viewport.requestFrame(entering: current.isEmpty || next.height > current.height || shifted)
    }

    /// Size the next drawable for the visible part of the document, even
    /// when the clip has moved ahead of the current display callback.
    var nextFrame: CGRect {
        let clip = visibleRect.intersection(bounds)
        return clip.isEmpty ? .zero : CGRect(x: 0, y: clip.minY, width: bounds.width, height: clip.height)
    }

    /// Clip changes can race with a mouse-up. Only a view whose paint
    /// still occupies its original physical location can accept the drop.
    func align() -> CGRect {
        let next = nextFrame
        if viewport.frame != next {
            grew = !viewport.frame.isEmpty && next.height > viewport.frame.height
            viewport.clearHover()
            viewport.placeViewport(next)
        }
        return next
    }
}
