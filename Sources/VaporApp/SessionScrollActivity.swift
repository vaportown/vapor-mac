// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

extension EnvironmentValues {
    @Entry var sessionScroll: SessionScrollActivity? = nil
}

/// Each viewport has its own clock and pending action. Only those two states
/// need to catch up after scrolling. Session data stays live.
@MainActor @Observable
final class SessionScrollActivity {
    let controller = VaporScrollController(wheelTargetsViewport: true)
    private(set) var displayTime: UInt64?
    @ObservationIgnored private var scrolling = false
    @ObservationIgnored private var latestTime: UInt64?
    @ObservationIgnored private var pending: (id: String, target: Binding<Bool>)?

    func tick(_ time: UInt64) {
        latestTime = time
        if !scrolling { displayTime = time }
    }

    func begin() {
        scrolling = true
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

    var body: some View {
        Color.clear
            .onChange(of: store.nowSecs, initial: true) { _, time in activity.tick(time) }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { note in
                if let scroll = note.object as? NSScrollView, scroll === activity.controller.scrollView { activity.begin() }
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
