// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import VaporMacCore

/// Keep one viewport of rows ready in either direction. A half-viewport
/// margin lets short scrolls run without changing the SwiftUI tree. The
/// rendering window has no bearing on which summaries can be read.
@MainActor @Observable
final class SessionRenderWindow {
    @ObservationIgnored private var coverage = CGRect.zero
    @ObservationIgnored private var heights: [String: CGFloat] = [:]

    private let keyboardNavigation: @MainActor () -> Bool

    init(keyboardNavigation: @escaping @MainActor () -> Bool = { NSApp?.isFullKeyboardAccessEnabled == true }) {
        self.keyboardNavigation = keyboardNavigation
    }

    private subscript(row id: String) -> CGFloat? { heights[id] }

    func placeholder(_ id: String) -> CGFloat? {
        access(keyPath: \.[row: id])
        return heights[id]
    }

    func update(frames: [String: CGRect], clip: CGRect, changed: Bool) {
        guard !clip.isEmpty else { return }
        // Keyboard navigation is independent of VoiceOver and Switch Control.
        // AppKit does not publish changes to this setting through KVO. Read it
        // when the window regains focus and when its visible area changes.
        if keyboardNavigation() {
            coverage = .zero
            for id in Array(heights.keys) {
                withMutation(keyPath: \.[row: id]) { heights[id] = nil }
            }
            return
        }
        guard changed || !coverage.contains(clip) else { return }
        coverage = clip.insetBy(dx: 0, dy: -clip.height * 0.5)
        let buffered = clip.insetBy(dx: 0, dy: -clip.height)
        var next: [String: CGFloat] = [:]
        for (id, frame) in frames where !frame.isEmpty && frame.intersection(buffered).isEmpty {
            next[id] = frame.height
        }
        for id in Set(heights.keys).union(next.keys) where heights[id] != next[id] {
            withMutation(keyPath: \.[row: id]) { heights[id] = next[id] }
        }
    }
}

/// Keep a measured place in the document. Assistive navigation needs every
/// control, even when it will scroll into view only after receiving focus.
struct SessionRenderSlot<Content: View>: View {
    let window: SessionRenderWindow
    let id: String
    let keep: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityEnabled) private var accessibility
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

    var body: some View {
        if !keep, !accessibility, !voiceOver, !switchControl, let height = window.placeholder(id) {
            Color.clear.frame(height: height).accessibilityHidden(true)
        } else {
            content()
        }
    }
}

/// VaporSmoothScrollView hosts a complete document. A row's onAppear fires even
/// when it's below the fold, so measure the rows against the clip view instead.
private struct SessionFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func summaryRow(_ task: TaskRecord) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: SessionFrames.self,
                    value: [task.hostIdentity: geometry.frame(in: .named("summaryDocument"))])
            }
        }
    }

    func summaryDocument(_ store: PoolStore, grid: SessionSummaryCache.Grid? = nil) -> some View {
        summaryDocument(store, grid: grid, renderWindow: nil)
    }

    func summaryDocument(_ store: PoolStore, grid: SessionSummaryCache.Grid? = nil, renderWindow: SessionRenderWindow?) -> some View {
        coordinateSpace(name: "summaryDocument")
            .backgroundPreferenceValue(SessionFrames.self) { frames in
                // Offline displays and the synthetic scroll runner use the same
                // rendering window. Only live stores can request summaries.
                if store.allowConnections || renderWindow != nil {
                    SessionSummaryViewport(store: store, frames: frames, grid: grid, renderWindow: renderWindow)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

private struct SessionSummaryViewport: NSViewRepresentable {
    let store: PoolStore
    let frames: [String: CGRect]
    let grid: SessionSummaryCache.Grid?
    let renderWindow: SessionRenderWindow?

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.store = store
        if view.frames != frames || view.grid != grid || view.renderWindow !== renderWindow {
            view.renderWindow = renderWindow
            view.changedGeometry = true
            view.grid = grid
            view.frames = frames
            view.schedule()
        }
    }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.detach() }

    final class Probe: NSView {
        weak var store: PoolStore?
        var frames: [String: CGRect] = [:]
        var grid: SessionSummaryCache.Grid?
        weak var renderWindow: SessionRenderWindow?
        var changedGeometry = true
        private var lastGrid: SessionSummaryCache.Grid?
        private let surface = UUID()
        private var last: Set<String> = []
        private var scheduled = false
        private var force = false
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            if let window {
                notifications.addObserver(self, selector: #selector(focused), name: NSWindow.didBecomeKeyNotification, object: window)
                notifications.addObserver(self, selector: #selector(changed), name: NSApplication.didBecomeActiveNotification, object: nil)
                notifications.addObserver(self, selector: #selector(changed), name: NSWindow.didChangeOcclusionStateNotification, object: window)
                notifications.addObserver(self, selector: #selector(changed), name: NSWindow.didResizeNotification, object: window)
                if let clip = enclosingScrollView?.contentView {
                    clip.postsBoundsChangedNotifications = true
                    notifications.addObserver(self, selector: #selector(changed), name: NSView.boundsDidChangeNotification, object: clip)
                }
            }
            schedule()
        }

        @objc private func focused() { force = true; schedule() }
        @objc private func changed() { schedule() }

        func schedule() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        private func report() {
            scheduled = false
            guard let store else { return }
            let clip = window?.occlusionState.contains(.visible) == true ? visibleRect : .zero
            if !clip.isEmpty {
                renderWindow?.update(frames: frames, clip: clip, changed: changedGeometry)
                changedGeometry = false
            }
            guard store.allowConnections else { return }
            let ids: Set<String> = clip.isEmpty ? [] : Set(frames.compactMap { id, rect in
                rect.intersection(clip).isEmpty ? nil : id
            })
            let active = clip.isEmpty ? nil : grid
            guard last != ids || lastGrid != active || force else { return }
            last = ids
            lastGrid = active
            store.summaries.setVisible(ids, in: surface, grid: active)
            store.summaries.update(store: store, force: force)
            force = false
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            guard let store else { return }
            self.store = nil
            guard store.allowConnections else { return }
            let id = surface
            DispatchQueue.main.async { [weak store] in
                guard let store else { return }
                store.summaries.setVisible([], in: id)
                store.summaries.update(store: store)
            }
        }
    }
}
