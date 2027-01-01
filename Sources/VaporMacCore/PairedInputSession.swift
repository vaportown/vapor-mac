// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation

/// Mount the authorized Sessions view only while the person is using the code.
/// Never substitute a workspace row with a similar name or a saved conversation.
@MainActor @Observable
public final class PairedInputSession {
    struct Row: Decodable, Equatable {
        let id, revision, name, mode, status: String
        let project: String?

        func matches(_ other: Row) -> Bool {
            id == other.id && name.utf8.elementsEqual(other.name.utf8)
                && (revision != other.revision || status == other.status)
                && project.map { Data($0.utf8) } == other.project.map { Data($0.utf8) }
        }
    }
    private struct Frame: Decodable {
        let kind: String
        let rows: [Row]?
        let offset, total: UInt16?
    }
    enum Match { case loading, offline, page(UInt16), selected(Row), unavailable }

    private let locator: PairedInputLocator
    private let reader: any ScopedSessionsReading
    private let current: @MainActor () -> Bool
    private let makeEditor: @MainActor (@escaping @MainActor () -> Bool) throws -> PairedInputEditor
    private var selected: Row?
    public var name: String? { selected?.name }
    public var project: String? { selected?.project }
    public private(set) var editor: PairedInputEditor?
    public private(set) var stopped = false

    init(locator: PairedInputLocator, reader: any ScopedSessionsReading,
         current: @escaping @MainActor () -> Bool,
         makeEditor: @escaping @MainActor (@escaping @MainActor () -> Bool) throws -> PairedInputEditor) {
        self.locator = locator
        self.reader = reader
        self.current = current
        self.makeEditor = makeEditor
    }

    static func resolve(_ raw: String, row: String) -> Match {
        guard raw.utf8.count <= 65_536,
              let frame = try? JSONDecoder().decode(Frame.self, from: Data(raw.utf8)) else { return .unavailable }
        if frame.kind == "loading" { return .loading }
        if frame.kind == "offline", frame.rows == nil, frame.offset == nil, frame.total == nil { return .offline }
        guard frame.kind == "snapshot", let offset = frame.offset, let count = frame.total,
              count <= 256, offset < count, let items = frame.rows,
              items.count == min(50, Int(count - offset)), Set(items.map(\.id)).count == items.count
        else { return .unavailable }
        if let item = items.first(where: { $0.id == row }) {
            guard item.mode == "live", ["idle", "working", "waiting"].contains(item.status),
                  PairedInputLocator.valid(item.revision, "v-"), !item.name.isEmpty else { return .unavailable }
            return .selected(item)
        }
        let next = offset + UInt16(items.count)
        return next < count ? .page(next) : .unavailable
    }

    // spec[impl session.live.revocation]
    // An offline reader can reconnect within this visit. Keep its expiry,
    // but invalidate the pending action even before the observer wakes up.
    private func valid() -> Bool {
        guard !stopped, current(), let selected else { return false }
        switch Self.resolve(reader.currentMessage(), row: locator.row_id) {
        case .selected(let live): return accept(live, following: selected)
        case .offline:
            guard let editor, editor.expiresAt != nil else { return false }
            editor.disconnect()
            return true
        default: return false
        }
    }

    // The host rotates the revision when live status changes, even when the
    // same reviewed row comes back to its previous status between frames.
    // Check the latest frame on each operation as well as on observer wakeup.
    private func accept(_ live: Row, following previous: Row) -> Bool {
        guard previous.matches(live) else { return false }
        let changed = previous.revision != live.revision
        if changed || editor?.waitingForRow == true {
            selected = live
            editor?.requireReview(turnChanged: changed)
        }
        return true
    }

    public func observe() async {
        guard !stopped else { return }
        let source = reader
        await withTaskCancellationHandler {
            var next: UInt16 = 0
            while !Task.isCancelled, !stopped, current(), await source.nextMessage() != nil {
                guard !Task.isCancelled, !stopped, current() else { break }
                switch Self.resolve(source.currentMessage(), row: locator.row_id) {
                case .loading where selected == nil: continue
                case .offline where editor?.expiresAt != nil: editor?.disconnect()
                case .page(let offset) where selected == nil && offset > next:
                    next = offset
                    guard source.page(offset: offset) else { stop(); return }
                case .selected(let row):
                    if let selected {
                        guard accept(row, following: selected) else { stop(); return }
                    } else {
                        selected = row
                        guard valid(), let item = try? makeEditor({ [weak self] in self?.valid() == true })
                        else { stop(); return }
                        editor = item
                    }
                default: stop(); return
                }
            }
            stop()
        } onCancel: { source.stop() }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        editor?.stop()
        editor = nil
        selected = nil
        reader.stop()
    }
}
