// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

extension EnvironmentValues {
    @Entry var sessionScroll: SessionScrollActivity? = nil
}

/// Each viewport catches up its clock and hover after scrolling. In
/// Latest the grid also keeps sessions under the pointer as updates arrive.
@MainActor @Observable
final class SessionScrollActivity {
    let controller = VaporScrollController(wheelTargetsViewport: true)
    private(set) var displayTime: UInt64?
    @ObservationIgnored private var scrolling = false
    @ObservationIgnored private weak var latestGrid: MainWindowModel.GridArrangement?
    @ObservationIgnored private var latestTime: UInt64?
    @ObservationIgnored private var pending: (id: String, target: Binding<Bool>)?

    func tick(_ time: UInt64) {
        latestTime = time
        if !scrolling { displayTime = time }
    }

    func begin(grid: MainWindowModel.GridArrangement? = nil) {
        scrolling = true
        follow(grid)
    }

    func follow(_ grid: MainWindowModel.GridArrangement?) {
        guard scrolling, grid !== latestGrid else { return }
        latestGrid?.setScrollingLatest(false)
        latestGrid = grid
        grid?.setScrollingLatest(true)
    }

    // spec[impl ui.row.context-actions]
    func hover(_ inside: Bool, id: String, target: Binding<Bool>) {
        if scrolling && inside {
            pending = (id, target)
        } else {
            if pending?.id == id { pending = nil }
            if target.wrappedValue != inside { target.wrappedValue = inside }
        }
    }

    func cancelHover(id: String) {
        if pending?.id == id { pending = nil }
    }

    func finish(cancelled: Bool = false) {
        follow(nil)
        scrolling = false
        displayTime = latestTime
        if !cancelled { pending?.target.wrappedValue = true }
        pending = nil
    }
}

/// Observe ticks in a leaf so they don't invalidate the scroll document.
struct SessionScrollObserver: View {
    let store: PoolStore
    let activity: SessionScrollActivity
    let isOpen: Bool
    var latestGrid: MainWindowModel.GridArrangement?

    var body: some View {
        Color.clear
            .onChange(of: store.nowSecs, initial: true) { _, time in activity.tick(time) }
            .onChange(of: latestGrid.map(ObjectIdentifier.init)) { _, _ in activity.follow(latestGrid) }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { note in
                if let scroll = note.object as? NSScrollView, scroll === activity.controller.scrollView { activity.begin(grid: latestGrid) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { note in
                if let scroll = note.object as? NSScrollView, scroll === activity.controller.scrollView { activity.finish() }
            }
            .onChange(of: isOpen) { _, open in
                if !open { activity.finish(cancelled: true) }
            }
            .onDisappear { activity.finish(cancelled: true) }
    }
}
