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
    @ObservationIgnored private var shown: UInt64?
    @ObservationIgnored private var scrolling = false
    @ObservationIgnored private weak var latestGrid: MainWindowModel.GridArrangement?
    @ObservationIgnored private var latestTime: UInt64?
    @ObservationIgnored private weak var menu: PoolStore?
    @ObservationIgnored private weak var grid: MainWindowModel.GridArrangement?
    @ObservationIgnored private var quiet: Task<Void, Never>?

    init() {
        controller.onMovement = { [weak self] in self?.moved() }
    }

    func observe(menu: PoolStore?, grid: MainWindowModel.GridArrangement?) {
        self.menu = menu
        self.grid = grid
        follow(grid)
    }

    /// AppKit does not bracket every mouse wheel with live-scroll events.
    /// Start one sleeper per burst, even at 120 Hz. No per-frame work
    /// beyond the controller's counter while the viewport keeps moving.
    private func moved() {
        guard !scrolling else { return }
        begin(grid: grid)
        let first = controller.movement
        quiet = Task { [weak self] in
            var previous = first
            while true {
                do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let movement = self.controller.movement
                if previous == movement {
                    self.finish()
                    return
                }
                previous = movement
            }
        }
    }
    @ObservationIgnored private var pending: (id: String, target: Binding<Bool>)?

    var displayTime: UInt64? {
        access(keyPath: \.displayTime)
        return shown
    }

    // After the first minute, relative labels can change only when the
    // clock crosses the second within the minute at which the event occurred.
    private subscript(minute second: UInt64) -> UInt64? {
        access(keyPath: \.[minute: second])
        return shown
    }

    func displayTime(relativeTo timestamp: UInt64?) -> UInt64? {
        guard let timestamp, let shown, shown >= timestamp, shown - timestamp >= 60 else {
            return displayTime
        }
        return self[minute: timestamp % 60]
    }

    private func show(_ time: UInt64) {
        guard time != shown else { return }
        let previous = shown
        withMutation(keyPath: \.displayTime) { shown = time }
        guard let previous else { return }
        // Invalidate every elapsed minute boundary crossed while scrolling.
        // A clock correction or a long pause can affect all sixty groups.
        if time > previous, time - previous < 60 {
            for tick in (previous + 1)...time {
                withMutation(keyPath: \.[minute: tick % 60]) {}
            }
        } else {
            for second in UInt64(0)..<60 {
                withMutation(keyPath: \.[minute: second]) {}
            }
        }
    }

    func tick(_ time: UInt64) {
        latestTime = time
        if !scrolling { show(time) }
    }

    func begin(grid: MainWindowModel.GridArrangement? = nil) {
        quiet?.cancel()
        quiet = nil
        scrolling = true
        menu?.beginMenuScroll(self)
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
        quiet?.cancel()
        quiet = nil
        follow(nil)
        scrolling = false
        menu?.endMenuScroll(self)
        if let latestTime { show(latestTime) }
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
    var menu = false

    var body: some View {
        Color.clear
            .onChange(of: store.nowSecs, initial: true) { _, time in activity.tick(time) }
            .onChange(of: latestGrid.map(ObjectIdentifier.init), initial: true) { _, _ in
                activity.observe(menu: menu ? store : nil, grid: latestGrid)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { note in
                if let scroll = note.object as? NSScrollView, scroll === activity.controller.scrollView { activity.begin(grid: latestGrid) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { note in
                if let scroll = note.object as? NSScrollView, scroll === activity.controller.scrollView { activity.finish() }
            }
            .onChange(of: isOpen) { _, open in
                if !open { activity.finish(cancelled: true) }
            }
            .onDisappear {
                activity.finish(cancelled: true)
                activity.observe(menu: nil, grid: nil)
            }
    }
}
