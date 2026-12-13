// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore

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
        coordinateSpace(name: "summaryDocument")
            .backgroundPreferenceValue(SessionFrames.self) { frames in
                if store.allowConnections {
                    SessionSummaryViewport(store: store, frames: frames, grid: grid)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

private struct SessionSummaryViewport: NSViewRepresentable {
    let store: PoolStore
    let frames: [String: CGRect]
    let grid: SessionSummaryCache.Grid?

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.store = store
        if view.frames != frames || view.grid != grid {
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
            let id = surface
            DispatchQueue.main.async { [weak store] in
                guard let store else { return }
                store.summaries.setVisible([], in: id)
                store.summaries.update(store: store)
            }
        }
    }
}
