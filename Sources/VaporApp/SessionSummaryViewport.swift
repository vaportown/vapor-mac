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
    @ObservationIgnored private let grids = NSHashTable<SessionGridBand>.weakObjects()
    // History can grow with every page. Keep its geometry separate from
    // the tracked sessions that drive live summary requests.
    @ObservationIgnored private let history = NSHashTable<OlderSessionBand>.weakObjects()
    @ObservationIgnored private var lastList: SessionListRevision?
    @ObservationIgnored private var historyClip = CGRect.zero
    @ObservationIgnored private var coverage = CGRect.zero
    @ObservationIgnored private var heights: [String: CGFloat] = [:]

    private let keyboardNavigation: @MainActor () -> Bool

    init(keyboardNavigation: @escaping @MainActor () -> Bool = { NSApp?.isFullKeyboardAccessEnabled == true }) {
        self.keyboardNavigation = keyboardNavigation
    }

    var fullKeyboardAccess: Bool { keyboardNavigation() }

    private subscript(row id: String) -> CGFloat? { heights[id] }

    func placeholder(_ id: String) -> CGFloat? {
        access(keyPath: \.[row: id])
        return heights[id]
    }

    func attach(_ grid: SessionGridBand, document: SessionGridBand.Document) {
        grids.add(grid)
        grid.set(document, keyboard: keyboardNavigation(), pressed: NSEvent.pressedMouseButtons & 1 != 0)
    }

    func detach(_ grid: SessionGridBand) {
        grids.remove(grid)
    }

    func attach(_ band: OlderSessionBand, section: OlderSessionBand.Section) {
        history.add(band)
        band.section = section
        band.update(clip: historyClip, keyboard: keyboardNavigation(), pressed: NSEvent.pressedMouseButtons & 1 != 0)
    }

    func detach(_ band: OlderSessionBand) {
        history.remove(band)
    }

    func finishDrag() {
        for grid in grids.allObjects { grid.finishDrag() }
        for band in history.allObjects {
            band.update(clip: historyClip, keyboard: keyboardNavigation(), pressed: false)
        }
    }

    /// Each list in the menu scrolls past the other sections. A normal row
    /// buffer spans three viewports. Keep a list that fits in two such buffers
    /// intact, and stop a longer list's buffer at its own first and last rows.
    static func menuClip(_ clip: CGRect, in section: CGRect, viewportHeight: CGFloat = 0) -> CGRect {
        guard !clip.isEmpty, !section.isEmpty else { return clip }
        // visibleRect can be a sliver as this section enters or leaves.
        // Size the buffer from the viewport even at a section boundary.
        let height = max(clip.height, viewportHeight)
        if section.height <= 6 * height { return section }
        var result = clip
        result.size.height = height
        result.origin.y = max(section.minY, min(clip.minY, section.maxY - height))
        return result
    }

    /// Sections with more pages start recycling on their first page.
    /// Menu placeholders would rebuild a group of fixed cards on one scroll.
    func updateGrid(frames: [String: CGRect], clip: CGRect, revision: SessionListRevision? = nil) {
        let edited = lastList != nil && revision != nil && lastList !== revision
        lastList = clip.isEmpty ? nil : revision
        if !clip.isEmpty { historyClip = clip }
        guard grids.count > 0 || history.count > 0 else { return }
        let keyboard = keyboardNavigation()
        let pressed = NSEvent.pressedMouseButtons & 1 != 0
        for grid in grids.allObjects {
            grid.report(frames: frames, clip: clip, keyboard: keyboard, pressed: pressed, edited: edited)
        }
        for band in history.allObjects {
            band.update(clip: historyClip, keyboard: keyboard, pressed: pressed)
        }
    }

    func update(frames: [String: CGRect], clip: CGRect, changed: Bool) {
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
        guard !clip.isEmpty, changed || coverage.height != 2 * clip.height || !coverage.contains(clip) else { return }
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
struct SessionFrames: PreferenceKey {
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
            let updateMonitor = view.renderWindow !== renderWindow || (view.grid == nil) != (grid == nil)
            view.renderWindow = renderWindow
            view.changedGeometry = true
            view.grid = grid
            if updateMonitor { view.observeDrags() }
            view.frames = frames
#if DEBUG
            if grid != nil { SessionGridMeasurement.active?.summaryFrames = frames }
#endif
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
        private var mouseMonitor: Any?
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            observeDrags()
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
            // Only the actual clip below can request summaries.
            if grid != nil {
                renderWindow?.updateGrid(frames: frames, clip: clip, revision: store.state.sessionListRevision)
            } else if let renderWindow, !clip.isEmpty {
                let height = enclosingScrollView?.contentView.bounds.height ?? clip.height
                let renderClip = SessionRenderWindow.menuClip(clip, in: bounds, viewportHeight: height)
                renderWindow.update(frames: frames, clip: renderClip, changed: changedGeometry)
            }
            if !clip.isEmpty { changedGeometry = false }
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

        func observeDrags() {
            stopObservingDrags()
            guard grid != nil, let window, let renderWindow else { return }
            // A drag's tracking loop can consume mouse-up. The next down
            // must also release the previous drag, even if nothing scrolled.
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak window, weak renderWindow] event in
                if let window, event.window === window { renderWindow?.finishDrag() }
                return event
            }
        }

        private func stopObservingDrags() {
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
        }

        func detach() {
            stopObservingDrags()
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

#if DEBUG
/// Active only during a synthetic session-list measurement.
@MainActor
final class SessionGridMeasurement {
    static var active: SessionGridMeasurement?
    var avatarMounts = 0
    var rebinds = 0
    var membershipScans = 0
    var mappedFrames = 0
    var summaryFrames: [String: CGRect] = [:]
    var placements = 0
    var gridTime: UInt64?
    var cellBodies = 0
    var observeCard: ((String, Bool) -> Void)?
    var lastEditedBodies = 0
    var lastEdited: String?

    var mapControlsBodies = 0
    var composerBodies = 0
    var harnessStatusBodies = 0

    func recordFrames(_ count: Int) { mappedFrames += count }
    func recordPlacement() { placements += 1 }
    func recordClock(_ time: UInt64) { gridTime = time }
    func recordMapControls() { mapControlsBodies += 1 }
    func recordComposer() { composerBodies += 1 }
    func recordHarnessStatus() { harnessStatusBodies += 1 }

    func recordBody(_ key: String) {
        cellBodies += 1
        if let lastEdited, lastEdited.utf8.elementsEqual(key.utf8) { lastEditedBodies += 1 }
    }
}
#endif

#if !DEBUG
// Draft diagnostic only. Remove this commit before shipping.
@MainActor
final class SessionGridWidthProbe {
    static var active: SessionGridWidthProbe?
    let project: Bool
    var candidates = 0
    var eligible = 0
    var oldCount = 0
    var nextCount = 0
    var clip: CGFloat = 0
    var proposed: CGFloat = 0
    var placements = 0
    var bodies = 0
    var snapshots = [[Int]]()

    init(project: Bool) { self.project = project }
    func place() { placements += 1 }
    func body() { bodies += 1 }
    func record(_ interval: Int) { snapshots.append([interval, placements, bodies]) }
}
#endif

/// Observe viewport changes without rebuilding the document itself. A session
/// stays mounted during a drag, even if the list scrolls beyond it.
@MainActor @Observable
final class SessionGridBand {
    struct Document: Equatable {
        let ids: [String]
        let columns: Int
        let size: CGSize
        let gap: CGFloat
        let keep: Set<String>

        var step: CGFloat { size.height + gap }

        // The first page and a later clip use the same reservation.
        fileprivate func capacity(height: CGFloat) -> (rows: Int, buffer: Int, count: Int) {
            // Reserve a partial row and at least half a row of prefetch
            // above and below the visible cards.
            let buffer = 5 * columns
            let rows = Int(ceil((height > 0 ? height : 640) / step))
            let budget = min(ids.count, rows * columns + buffer)
            // Keep the last row or two when a small section nearly fits.
            // Otherwise reversing can repeatedly replace the same cards.
            let tail = min(2 * columns, budget / 5, 12)
            let count = ids.count <= 100 && ids.count - budget <= tail ? ids.count : budget
            return (rows, buffer, count)
        }

        var extent: CGSize {
            guard !ids.isEmpty else { return .zero }
            let rows = (ids.count + columns - 1) / columns
            let used = min(ids.count, columns)
            return CGSize(width: CGFloat(used) * (size.width + gap) - gap, height: CGFloat(rows) * step - gap)
        }

        /// AppKit uses physical coordinates. The cells start at the
        /// leading edge, with gaps and unoccupied places left empty.
        func key(at point: CGPoint, direction: LayoutDirection) -> String? {
            cell(at: point, direction: direction)?.key
        }

        func cell(at point: CGPoint, direction: LayoutDirection) -> (key: String, frame: CGRect)? {
            let width = extent.width
            for index in ids.indices {
                var frame = rect(index, origin: .zero)
                if direction == .rightToLeft { frame.origin.x = width - frame.maxX }
                if frame.contains(point) { return (ids[index], frame) }
            }
            return nil
        }

        func rect(_ index: Int, origin: CGPoint) -> CGRect {
            let x = origin.x + CGFloat(index % columns) * (size.width + gap)
            let y = origin.y + CGFloat(index / columns) * step
            return CGRect(origin: CGPoint(x: x, y: y), size: size)
        }
    }

    @MainActor @Observable
    final class Position: Identifiable {
        let group: Int
        fileprivate(set) var key: String
        init(_ key: String, group: Int) {
            self.key = key
            self.group = group
        }
    }

    struct PositionGroup: Identifiable {
        static let capacity = 4
        let id: Int
        let positions: [Position]
    }

    private(set) var positions: [Position] = []
    private(set) var groups: [PositionGroup] = []
    @ObservationIgnored private var vacancies: [Int] = []
    private(set) var keyboard = false
    @ObservationIgnored private var document: Document?
    @ObservationIgnored private var members: Set<String> = []
    @ObservationIgnored private var lastClip = CGRect.zero
    @ObservationIgnored private var held: [String]?
    @ObservationIgnored private var previous: Range<Int>?
    @ObservationIgnored private var keepEnds = false
    @ObservationIgnored private var pageCapacity: Int?

    struct Narrowing {
        let groups: [PositionGroup]
        fileprivate let keys: Set<String>
    }

    // spec[impl session.grid.layout]
    // During a split, SwiftUI can ask the old positions to lay out at the
    // new width before the document change reaches set(). Only the first
    // page has a predictable prefix. Keep every other transition unchanged.
    func narrowing(to next: Document, viewportHeight: CGFloat, canLimit: (Set<String>) -> Bool) -> Narrowing? {
        guard let old = document, next.columns < old.columns, next.extent.width < old.extent.width,
              next.size.height == old.size.height, next.gap == old.gap,
              !keyboard, held == nil, pageCapacity == nil, lastClip.minY <= 0,
              previous?.lowerBound == 0, next.ids == old.ids else { return nil }
        let count = next.capacity(height: lastClip.height).count
#if !DEBUG
        if let probe = SessionGridWidthProbe.active {
            probe.candidates += 1
            probe.oldCount = positions.count
            probe.nextCount = count
            probe.clip = lastClip.height
            probe.proposed = viewportHeight
        }
#endif
        // The incoming viewport can grow before the next AppKit clip report.
        guard count < positions.count, next.capacity(height: viewportHeight).count <= count else { return nil }
        let prefix = Set(next.ids.prefix(count))
        guard old.keep.isSubset(of: prefix), next.keep.isSubset(of: prefix), canLimit(prefix) else { return nil }
        let projected = groups.compactMap { group -> PositionGroup? in
            let retained = group.positions.filter { prefix.contains($0.key) }
            return retained.isEmpty ? nil : PositionGroup(id: group.id, positions: retained)
        }
        guard projected.reduce(0, { $0 + $1.positions.count }) == count else { return nil }
#if !DEBUG
        // Use the same real window and selection. Compare only the final
        // decision to remove outgoing rows from this pass through layout.
        if let probe = SessionGridWidthProbe.active {
            probe.eligible += 1
            if !probe.project { return nil }
        }
#endif
        return Narrowing(groups: projected, keys: prefix)
    }

    // A drag can enter before set() has retired the outgoing positions.
    func mounted(_ id: String, during narrowing: Narrowing?) -> Bool {
        narrowing?.keys.contains(id) != false && positions.contains { $0.key == id }
    }

    func set(_ document: Document, keyboard: Bool? = nil, pressed: Bool = false) {
        let changedRows = self.document?.ids != document.ids
        let resized = self.document?.size != document.size || self.document?.columns != document.columns
            || self.document?.gap != document.gap
        if changedRows || resized {
            keepEnds = false
            if !resized, let old = self.document, !old.ids.isEmpty, let previous,
               pageCapacity != nil || previous == 0..<old.ids.count,
               document.ids.count > old.ids.count, document.ids.starts(with: old.ids) {
                pageCapacity = previous.count
            } else {
                pageCapacity = nil
            }
        }
        if changedRows { members = Set(document.ids) }
        self.document = document
        // A selection, menu or new ordering can change membership without
        // moving the viewport. Keep its anchor and refresh the occupants.
        update(clip: lastClip, keyboard: keyboard ?? self.keyboard, pressed: pressed, refresh: true)
    }

    func report(frames: [String: CGRect], clip: CGRect, keyboard: Bool, pressed: Bool, edited: Bool = false) {
        // Focus can move between geometry reports. Restore Tab targets at
        // once and keep the last visible rows when navigation switches back.
        guard !clip.isEmpty, let id = document?.ids.first, let origin = frames[id]?.origin else {
            if self.keyboard != keyboard { update(clip: lastClip, keyboard: keyboard, pressed: pressed) }
            return
        }
        update(clip: clip.offsetBy(dx: -origin.x, dy: -origin.y), keyboard: keyboard, pressed: pressed, edited: edited)
    }

    func finishDrag() {
        if held != nil { update(clip: lastClip, keyboard: keyboard, pressed: false) }
    }

    func update(clip: CGRect, keyboard: Bool, pressed: Bool, refresh: Bool = false, edited: Bool = false) {
        guard let d = document else { return }
        let oldClip = lastClip
        lastClip = clip
        let jump = !clip.isEmpty && abs(clip.minY - oldClip.minY) >= clip.height
        let resized = clip.size != oldClip.size
        if keyboard || resized { pageCapacity = nil }
        if pressed || keyboard || resized {
            keepEnds = false
        } else if jump, let first = d.ids.first, let last = d.ids.last {
            let bottom = d.extent.height
            keepEnds = (oldClip.minY <= 0 && clip.maxY >= bottom && d.keep.contains(last))
                || (oldClip.maxY >= bottom && clip.minY <= 0 && d.keep.contains(first))
        }
        if self.keyboard != keyboard {
            self.keyboard = keyboard
            previous = nil
        }
        guard !keyboard else {
            held = nil
            return
        }
        // AppKit may start a drag before the grid sees its first clip change.
        // Preserve that one set of rows until release, even over a long drag.
        if pressed && held == nil { held = positions.map(\.key) }
        let released = !pressed && held != nil
        if released { held = nil }
        let count = d.ids.count
        let per = d.columns
        let capacity = d.capacity(height: clip.height)
        var length = capacity.count
        // spec[impl session.grid.layout]
        // A wide grid can fit its whole first page. Fill the spare positions
        // as the clip advances, then recycle rows that have left the clip.
        // One partial row and half a row above and below cover the clip.
        var through = 0
        var centered: Int?
        if let previousCapacity = pageCapacity {
            let advance = max(0, Int(ceil((clip.maxY - oldClip.maxY) * CGFloat(per) / d.step)))
            let target = max(previousCapacity, (capacity.rows + 2) * per)
            let begin = max(0, Int(floor(clip.minY / d.step - 0.5)) * per)
            through = min(count, Int(ceil(clip.maxY / d.step + 0.5)) * per)
            let needed = max(through - begin, min(target, previousCapacity + advance))
            pageCapacity = needed < length ? needed : nil
            length = min(length, needed)
            if pageCapacity != nil {
                // With less room to spare, center the cards on the clip
                // without dropping either half-row at a column boundary.
                let middle = clip.midY * CGFloat(per) / d.step - CGFloat(length) / 2
                centered = min(begin, Int(middle.rounded()))
            }
        }
        let margin = per - 1 + (per + 1) / 2
        let top = Int(floor(clip.minY / d.step * CGFloat(per)))
        let start = previous?.lowerBound ?? (top - 2 * per)
        // Let the grid travel back two rows before replacing cards. When
        // the first and last sets overlap, start recycling one row sooner
        // to spread the remaining replacements over more scroll steps.
        let reversal = length <= count / 2 ? 2 * per : per
        let adjusted = max(top - margin - reversal, min(start, top - margin))
        var first = min(count - length, max(0, centered ?? adjusted, through - length))
        // spec[impl session.grid.layout]
        // The selection arrives before the clip moves. Reuse one spare cell
        // for that target, then keep the other end in the unused part of the
        // buffer. Scrolling back into the grid returns one row at a time.
        if length < count && !pressed && !clip.isEmpty {
            // A direct jump can spend the spare rows on the opposite end.
            // Once the clip moves back into the grid, protect the next half
            // row before lending a position to a distant selection or menu.
            let atEnd = keepEnds && (clip.minY <= 0 || clip.maxY >= d.extent.height)
            let prefetch = atEnd ? d.gap : d.step / 2
            // A jump can pass the whole section. Even when no row is
            // visible, only mounted positions can wrap to the other end.
            let endBuffer = min(capacity.buffer, length)
            if first == 0 {
                let end = Int(ceil((clip.maxY + prefetch) / d.step)) * per
                let spare = keepEnds ? endBuffer : (d.keep.contains(d.ids[count - 1]) ? 1 : 0)
                first -= max(0, min(spare, length - end))
            } else if first + length == count {
                let begin = Int(floor((clip.minY - prefetch) / d.step)) * per
                let spare = keepEnds ? endBuffer : (d.keep.contains(d.ids[0]) ? 1 : 0)
                first += max(0, min(spare, begin - first))
            } else {
                keepEnds = false
            }
        }
        var range = first..<(first + length)
        // A shorter viewport can need exactly the range from the last
        // jump, with fewer positions left over for distant cards.
        guard refresh || released || resized || range != previous else { return }
        // spec[impl session.grid.layout]
        // A page jump can replace every mounted card. Cover the clip plus
        // half a row on either side, then grow the contiguous buffer as
        // scrolling needs more rows. Endpoints keep their selection rules.
        if per == 1, let previous, jump ? !edited : previous.count < length,
           first > 0, range.upperBound < count, !refresh, !pressed, !released,
           !clip.isEmpty, !resized {
            let start = Int(floor(clip.minY / d.step - 0.5))
            let end = Int(ceil(clip.maxY / d.step + 0.5))
            if jump {
                range = start..<end
            } else {
                range = (min(start, previous.lowerBound)..<max(end, previous.upperBound)).clamped(to: range)
            }
            if range == previous { return }
        }
        // spec[impl session.grid.activity] spec[impl session.grid.layout]
        // Paint the edit immediately. Defer a spare card only while both
        // edges have half a row to spare and another move at this speed
        // would stay in the same slot. Otherwise continuous edits can
        // leave two replacements for the next frame.
        if edited, !refresh, !pressed, !released, !keepEnds, let previous,
           !resized, abs(range.lowerBound - previous.lowerBound) == 1,
           abs(clip.minY - oldClip.minY) * CGFloat(per) <= d.step / 2 {
            let firstNeeded = max(0, Int(floor(clip.minY / d.step - 0.5)) * per)
            let endNeeded = min(count, Int(ceil(clip.maxY / d.step + 0.5)) * per)
            let nextY = clip.minY + (clip.minY - oldClip.minY)
            if previous.lowerBound <= firstNeeded, previous.upperBound >= endNeeded,
               floor(nextY / d.step * CGFloat(per)) == CGFloat(top) { return }
        }
        previous = range
        var ids = Array(d.ids[max(0, range.lowerBound)..<min(count, range.upperBound)])
        if first < 0 { ids += d.ids.suffix(-first) }
        if range.upperBound > count { ids += d.ids.prefix(range.upperBound - count) }
        if let held { ids += held.filter { members.contains($0) && !ids.contains($0) } }
        ids += d.keep.filter { members.contains($0) && !ids.contains($0) }
        // Count the selection and open menu before lending any spare
        // positions to the rows left behind by a jump.
        if ids.count < length {
            for position in positions where !ids.contains(position.key) {
                ids.append(position.key)
                if ids.count == length { break }
            }
        }
        let wanted = Set(ids)
        let current = Set(positions.map(\.key))
        var available = positions.filter { !wanted.contains($0.key) }
        var next = positions
        // A new occupant must appear at its own frame without sliding
        // through the intervening rows, even during a pin animation.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            for key in ids where !current.contains(key) {
                if let recycled = available.popLast() {
#if DEBUG
                    SessionGridMeasurement.active?.rebinds += 1
#endif
                    recycled.key = key
                } else {
                    // A selected card or a drag can hold an extra position.
                    // Refill gaps without moving surviving views between groups.
                    let group = vacancies.popLast() ?? next.count / PositionGroup.capacity
                    next.append(Position(key, group: group))
                }
            }
            if !available.isEmpty {
                vacancies.append(contentsOf: available.map(\.group))
                next.removeAll { !wanted.contains($0.key) }
            }
            if next.count != positions.count {
                positions = next
                groups = Dictionary(grouping: next, by: \.group)
                    .map { PositionGroup(id: $0.key, positions: $0.value) }
                    .sorted { $0.id < $1.id }
            }
        }
    }
}
