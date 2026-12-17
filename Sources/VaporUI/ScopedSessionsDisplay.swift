// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

public typealias ScopedSessionsOpener = @Sendable (String) async throws -> any ScopedSessionsReading

struct ScopedSessionRow: Decodable, Equatable, Identifiable {
    enum Mode: String, Decodable { case live, saved }
    let id: String
    let revision: String
    let name: String
    let project: String?
    let status: TaskState
    let mode: Mode
}

@MainActor @Observable
final class ScopedSessionsDisplay {
    enum State: Equatable { case loading, page, offline, unavailable }
    struct Reference: Equatable {
        let scope: UUID
        let rowID: String
        let revision: String
    }

    private struct Frame: Decodable {
        enum Kind: String, Decodable { case loading, snapshot, offline, unavailable }
        let kind: Kind
        let rows: [ScopedSessionRow]?
        let offset: UInt16?
        let total: UInt16?
    }

    /// The SDK authorizes only one 50-row window at a time. Keep numeric
    /// positions during a scroll, never row values from a previous grant.
    struct Window: Equatable, Hashable {
        /// Explicit jumps start a fresh viewport. Scrolling keeps the old one.
        let navigation: Int
        let range: Range<Int>
        let extent: Int
        let total: Int

        /// The direction comes from a moving viewport. Only the incoming
        /// edge can request a grant, even when both edges fit on screen.
        func destination(visible: CGRect, height: CGFloat, forward: Bool, heights: [Int: CGFloat]) -> Int? {
            let lead = min(100, visible.height / 3)
            let overlap = Int(ceil((visible.height + lead) / 47)) + 1
            let step = min(25, max(1, 50 - overlap))
            let start = range.lowerBound, end = range.upperBound
            if forward {
                guard end < total, visible.maxY + lead >= height - Self.space(end..<extent, heights) else { return nil }
                // A thumb drag can cross several windows between frames.
                var row = extent, y = height
                while row > end, y > visible.maxY {
                    y -= (heights[row - 1] ?? 44) + 3
                    row -= 1
                }
                return min(total - 50, max(start + step, row + 1 - 50))
            }
            guard start > 0, visible.minY <= Self.space(0..<start, heights) + lead else { return nil }
            var row = 0, y: CGFloat = 0
            while row < start, y + (heights[row] ?? 44) + 3 <= visible.minY {
                y += (heights[row] ?? 44) + 3
                row += 1
            }
            return max(0, min(start - step, row))
        }

        static func space(_ range: Range<Int>, _ heights: [Int: CGFloat]) -> CGFloat {
            range.reduce(CGFloat(0)) { $0 + (heights[$1] ?? 44) + 3 }
        }
    }

    private(set) var window: Window?
    private(set) var state = State.loading
    private(set) var rows: [ScopedSessionRow] = []
    private(set) var offset: UInt16 = 0
    private(set) var total: UInt16 = 0
    private(set) var selected: String?
    private(set) var reference: Reference?
    private(set) var statusMessage: String?
    let scope: UUID

    @ObservationIgnored private var reader: (any ScopedSessionsReading)?
    @ObservationIgnored private var generation: UUID?
    @ObservationIgnored private var navigation = 0
    @ObservationIgnored private var locating: Reference?
    private struct Motion {
        let visible: CGRect
        let height: CGFloat
        let forward: Bool
        let heights: [Int: CGFloat]
        let extent: Int
    }
    @ObservationIgnored private var motion: Motion?
    @ObservationIgnored private var scheduled = false

    init(scope: UUID) { self.scope = scope }

    func read(using open: ScopedSessionsOpener) async {
        guard !Task.isCancelled else { return }
        stop()
        let token = UUID()
        generation = token
        state = .loading
        let handle: any ScopedSessionsReading
        do {
            let mount = "view-" + token.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            handle = try await open(mount)
        } catch {
            if generation == token && !Task.isCancelled { clear(.unavailable) }
            return
        }
        guard generation == token, !Task.isCancelled else {
            handle.stop()
            return
        }
        reader = handle
        await withTaskCancellationHandler {
            while generation == token && !Task.isCancelled {
                let before = navigation
                guard let message = await handle.nextMessage() else { break }
                guard generation == token, !Task.isCancelled else { break }
                // A returned event can already be queued on the main actor when a button
                // starts a new page. Ask this handle for its current display in that case.
                consume(before == navigation ? message : handle.currentMessage())
            }
        } onCancel: {
            handle.stop()
        }
        guard generation == token else { return }
        stop()
    }

    func stop() {
        generation = nil
        let old = reader
        reader = nil
        clear(.offline)
        old?.stop()
    }

    private func clear(_ next: State) {
        if next != .loading || window == nil { motion = nil }
        rows = []
        offset = 0
        total = 0
        selected = nil
        state = next
        if next != .loading {
            window = nil
            reference = nil
            locating = nil
            statusMessage = nil
        }
    }

    func select(_ id: String?) {
        selected = id.flatMap { value in rows.contains(where: { $0.id == value }) ? value : nil }
        statusMessage = nil
    }

    func save() {
        guard state == .page, let row = rows.first(where: { $0.id == selected }) else { return }
        reference = Reference(scope: scope, rowID: row.id, revision: row.revision)
        statusMessage = "Row reference saved."
    }

    func reopen() {
        guard state == .page, let ref = reference, ref.scope == scope,
              reader?.locate(id: ref.rowID, revision: ref.revision) == true else { return }
        locating = ref
        window = nil
        navigation += 1
        statusMessage = nil
        clear(.loading)
    }

    func page(_ destination: UInt16, scrolling: Bool = false) {
        guard state == .page, destination < total, reader?.page(offset: destination) == true else { return }
        if !scrolling { window = nil }
        navigation += 1
        locating = nil
        statusMessage = nil
        clear(.loading)
    }

    func moved(visible: CGRect, height: CGFloat, forward: Bool, heights: [Int: CGFloat]) {
        guard let window else { return }
        motion = Motion(visible: visible, height: height, forward: forward, heights: heights, extent: window.extent)
        followMotion()
    }

    // Coalesce native bounds notifications. If the thumb moves during a
    // read, follow its latest position after the new grant arrives.
    private func followMotion() {
        guard motion != nil, state == .page, !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            guard state == .page, let window, let move = motion else { return }
            motion = nil
            let added = min(move.extent, window.extent)..<window.extent
            let height = move.height + Window.space(added, move.heights)
            if let next = window.destination(visible: move.visible, height: height, forward: move.forward, heights: move.heights) {
                page(UInt16(next), scrolling: true)
            }
        }
    }

    private func consume(_ message: String) {
        guard message.utf8.count <= 65_536, let frame = try? JSONDecoder().decode(Frame.self, from: Data(message.utf8)) else {
            clear(.unavailable)
            return
        }
        switch frame.kind {
        case .loading: clear(.loading)
        case .offline: clear(.offline)
        case .unavailable: clear(.unavailable)
        case .snapshot:
            guard let items = frame.rows, let start = frame.offset, let count = frame.total, count <= 256,
                  start == 0 || start < count, items.count == min(50, Int(count - start)),
                  Set(items.map(\.id)).count == items.count else {
                clear(.unavailable)
                return
            }
            if let expected = locating {
                guard let row = items.first(where: { $0.id == expected.rowID && $0.revision == expected.revision }) else {
                    clear(.unavailable)
                    return
                }
                locating = nil
                selected = row.id
                statusMessage = "Saved row selected."
            } else if let id = selected, !items.contains(where: { $0.id == id }) {
                selected = nil
            }
            if let ref = reference {
                let current = items.first(where: { $0.id == ref.rowID })
                let withdrawn = current == nil && start == 0 && Int(count) == items.count
                if withdrawn || current.map({ $0.revision != ref.revision }) == true {
                    reference = nil
                    statusMessage = withdrawn ? "Saved row unavailable." : "Saved row changed."
                }
            }
            let range = Int(start)..<(Int(start) + items.count)
            window = Window(navigation: window?.navigation ?? navigation, range: range,
                            extent: min(Int(count), max(window?.extent ?? 0, range.upperBound)), total: Int(count))
            rows = items
            offset = start
            total = count
            state = .page
            followMotion()
        }
    }
}

@MainActor @Observable
final class ScopedSessionsPresentation {
    private(set) var layout: ScopedSessionsLayout?
    private(set) var isShipped = false
    private(set) var rejected = false
    @ObservationIgnored private var generation = UUID()

    func replace(with source: ScopedSessionsLayoutSource) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        generation = token
        do {
            let candidate = try await source.load()
            guard generation == token, !Task.isCancelled else { return }
            layout = candidate
            isShipped = source == .shipped
            rejected = false
        } catch {
            if generation == token && !Task.isCancelled { rejected = true }
        }
    }
}
