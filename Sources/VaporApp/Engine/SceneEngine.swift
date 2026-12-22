// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation

extension VaporScene {
    enum Command: Equatable {
        case select(Card)
        case menu(Card, CGPoint)
        case close(Reader)
        case inspect(Reader)
        case summaries(Reader)
        case original(Reader, Original)
        case earlier(Reader, Earlier)
        case review(Target)
        case edit(Reader, String)
        case submit(Reader)
        case steer(Reader)
        case moveOutside(backwards: Bool)
    }

    typealias Measure = (String, Style, CGFloat) -> CGFloat

    /// One simulation per window. Feed it changes as they happen and draw at
    /// most once per display callback. It owns no timers or provider clients.
    @MainActor
    final class Engine {
        private(set) var order: [ID] = []
        private var index: [ID: Int] = [:]
        private(set) var layout = Layout(size: .zero, count: 0, surface: .workspace, reading: false)
        private var surface = Surface.workspace
        private var split: CGFloat?
        private var columns: Int?
        private var height: CGFloat?
        private(set) var offset: CGFloat = 0
        private(set) var selected: ID?
        private(set) var reader: Reader?
        private(set) var focus: ID?
        private(set) var selection: NSRange?
        private(set) var needsFrame = true
        private(set) var visible: [ID: Card] = [:]
        var last: Frame? { paint.last }
        private var pendingReveal = false
        private(set) var hovered: ID?

        func hover(_ id: ID?) {
            guard hovered != id else { return }
            hovered = id
            gridDirty = true
            needsFrame = true
        }

        private var sent = false
        private var paint = FrameBuilder()
        private var document = Conversation()
        private var repaint = true
        private var gridDirty = true
        private var gridNodes: [Node] = []
        private var missing: Set<ID> = []

        func resize(_ size: CGSize, surface: Surface = .workspace, split: CGFloat? = nil,
                    columns: Int? = nil, height: CGFloat? = nil) {
            self.surface = surface
            self.split = split
            self.columns = columns
            self.height = height
            reflow(size)
        }

        /// When several sections share a smooth scroll view, the clip owns the
        /// physical position. Never integrate the same wheel delta twice.
        func viewport(_ size: CGSize, at top: CGFloat, columns: Int, height: CGFloat) {
            resize(size, surface: .section, columns: columns, height: height)
            guard top.isFinite else { return }
            let next = min(layout.gridLimit, max(0, top))
            guard offset != next else { return }
            offset = next
            pendingReveal = false
            gridDirty = true
            needsFrame = true
        }

        private func reflow(_ size: CGSize) {
            let next = Layout(size: size, count: order.count, surface: surface, reading: reader != nil,
                              split: split, columns: columns, height: height)
            guard next != layout else { return }
            if layout.columns != next.columns || layout.cell.height != next.cell.height {
                let anchor = layout.visible(offset).lowerBound
                let within = layout.rect(anchor, offset: offset).minY
                offset = next.rect(anchor, offset: 0).minY - within
            }
            offset = max(0, min(next.gridLimit, offset))
            layout = next
            gridDirty = true
            needsFrame = true
        }

        /// The host calls this for a changed membership or order, never for
        /// a wheel tick. Reject ambiguous keys instead of picking a row.
        @discardableResult
        func replaceOrder(_ ids: [ID]) -> Bool {
            var positions: [ID: Int] = [:]
            positions.reserveCapacity(ids.count)
            for (slot, id) in ids.enumerated() {
                guard !id.isEmpty, positions.updateValue(slot, forKey: id) == nil else {
                    clearRows()
                    return false
                }
            }
            let previous = layout.visible(offset).lowerBound
            if order.indices.contains(previous), let next = positions[order[previous]] {
                offset += layout.rect(next, offset: 0).minY - layout.rect(previous, offset: 0).minY
            }
            order = ids
            index = positions
            if let selected, positions[selected] == nil { select(nil) }
            reflow(layout.size)
            offset = min(layout.gridLimit, max(0, offset))
            invalidateCards()
            return true
        }

        private func clearRows() {
            order = []
            index = [:]
            select(nil)
            offset = 0
            reflow(layout.size)
            invalidateCards()
        }

        func invalidateCards(_ ids: Set<ID>? = nil) {
            if let ids {
                var changed = false
                for id in ids {
                    if visible.removeValue(forKey: id) != nil || missing.remove(id) != nil { changed = true }
                }
                guard changed else { return }
            } else {
                visible.removeAll(keepingCapacity: true)
                missing.removeAll(keepingCapacity: true)
            }
            gridDirty = true
            needsFrame = true
        }

        func appearanceChanged() {
            document.clearMeasurements()
            repaint = true
            needsFrame = true
        }

        func select(_ id: ID?, reveal: Bool = false) {
            guard selected != id || reveal else { return }
            if selected != id, let focus, case .select = paint[focus]?.target?.intent {
                self.focus = nil
            }
            selected = id
            pendingReveal = reveal
            gridDirty = true
            needsFrame = true
        }

        func releaseFocus() {
            guard focus != nil else { return }
            focus = nil
            needsFrame = true
        }

        func show(_ next: Reader?) {
            let revised = reader?.composer?.edit != next?.composer?.edit ||
                !(reader?.composer?.draft ?? "").utf8.elementsEqual((next?.composer?.draft ?? "").utf8)
            if !revised, reader == next {
                guard let reader, let next, !reader.sameBytes(as: next) else { return }
            }
            let switched = reader?.id != next?.id || reader?.epoch != next?.epoch
            let editingChanged = switched || reader?.composer?.epoch != next?.composer?.epoch
            if switched {
                document = Conversation()
            } else {
                // A new grant, revision or text can arrive at the same size.
                document.readerChanged()
            }
            // Return may follow a disclosure through loading and retry.
            // A renewed grant can show the same paragraph and turn number.
            if let key = focus, let previous = reader?.disclosure(at: key) {
                let replacement = next?.disclosure(at: key)
                if switched || previous.parent !== replacement?.parent || previous.binding != replacement?.binding {
                    focus = nil
                }
            } else if focus == Earlier.key {
                if switched || reader?.earlier?.binding != next?.earlier?.binding ||
                    reader?.earlier?.first != next?.earlier?.first ||
                    reader?.earlier?.last != next?.earlier?.last || reader?.chapterAnchor !== next?.chapterAnchor {
                    focus = nil
                }
            } else if focus == "composer.steer", editingChanged || revised || next?.composer?.steers != true {
                focus = nil
            } else if editingChanged {
                // Preserve an eligible summary action across a late editor offer.
                if switched || next?.canCheckSummaries != true ||
                    focus.flatMap({ paint[$0]?.target?.intent }) != .action("summaries") {
                    focus = nil
                }
            }
            if editingChanged {
                selection = nil
                sent = false
            } else if revised {
                sent = false
                if let selection, selection.upperBound > (next?.composer?.draft.utf16.count ?? 0) {
                    self.selection = nil
                }
            }
            reader = next
            reflow(layout.size)
            needsFrame = true
        }

        // Replaying a frame is side effect free. Held input is resolved
        // against that frame and the current model, never the row at an
        // earlier index. The host revalidates every resulting command.
        func input(_ event: Input) -> Command? {
            switch event {
            case let .scroll(point, delta):
                guard delta.isFinite else { return nil }
                if layout.reader.contains(point) {
                    if document.scroll(delta) { needsFrame = true }
                } else if layout.grid.contains(point) {
                    let next = min(layout.gridLimit, max(0, offset + delta))
                    if next != offset {
                        offset = next
                        pendingReveal = false
                        gridDirty = true
                        needsFrame = true
                    }
                }
            case let .key(key):
                return keyboard(key)
            case let .focus(target):
                guard matches(target) else { return nil }
                if focus != target.id {
                    focus = target.id
                    needsFrame = true
                }
            case let .draft(target, text, range):
                guard target.intent == .edit, matches(target), let reader,
                      range.location >= 0, range.length >= 0, range.location <= text.utf16.count,
                      range.length <= text.utf16.count - range.location else { return nil }
                selection = range
                focus = target.id
                needsFrame = true
                if !text.utf8.elementsEqual((reader.composer?.draft ?? "").utf8) { return .edit(reader, text) }
            case let .submit(target):
                guard target.intent == .edit, matches(target) else { return nil }
                return submit()
            case let .context(target, point):
                guard matches(target), case let .select(key) = target.intent,
                      let card = visible[key] else { return nil }
                return .menu(card, point)
            case let .activate(target):
                guard matches(target) else { return nil }
                switch target.intent {
                case let .select(key):
                    guard let card = visible[key] else { return nil }
                    return .select(card)
                case .edit: focus = target.id; needsFrame = true
                case .send: return submit()
                case .action("steer"): return submit(steering: true)
                case .close: return reader.map(Command.close)
                case .inspect: return reader.map(Command.inspect)
                case .action("summaries"): return reader.map(Command.summaries)
                case .action("original"):
                    guard let reader, let offer = reader.disclosure(target) else { return nil }
                    return .original(reader, offer)
                case .action("earlier"):
                    guard let reader, let offer = reader.earlierTurns(target) else { return nil }
                    return .earlier(reader, offer)
                case .action("toSummary"), .action("toLatest"):
                    let latest = target.intent == .action("toLatest")
                    document.jump(toLatest: latest, revision: target.edit)
                    if focus == target.id { focus = latest ? "reader.toSummary" : "reader.toLatest" }
                    needsFrame = true
                case .action("review"): return .review(target)
                case .action("menu"):
                    guard let key = target.session, let card = visible[key], let button = paint[target.id] else { return nil }
                    let area = button.visibleRect
                    guard !area.isEmpty else { return nil }
                    return .menu(card, CGPoint(x: area.midX, y: area.midY))
                case .action: return nil
                }
            }
            return nil
        }

        private func submit(steering: Bool = false) -> Command? {
            guard !sent, let reader, reader.composer?.canSubmit == true,
                  !steering || reader.composer?.steers == true else { return nil }
            sent = true
            needsFrame = true
            return steering ? .steer(reader) : .submit(reader)
        }

        /// Only the owner of a rejected, never-enqueued action may rearm it.
        func refused(_ original: Reader) {
            if reader == original, original.sameBytes(as: reader) { sent = false; needsFrame = true }
        }

        func resolve(_ target: Target) -> Card? {
            guard case .select(let key) = target.intent, matches(target) else { return nil }
            return visible[key]
        }

        private func matches(_ target: Target) -> Bool {
            guard let drawn = paint[target.id], drawn.enabled, drawn.target == target else { return false }
            switch target.intent {
            case let .select(id):
                return visible[id]?.epoch == target.epoch && index[id] != nil
            case .close, .inspect: return reader?.id == target.session && reader?.epoch == target.epoch
            case .action("toSummary"), .action("toLatest"):
                return reader?.id == target.session && reader?.epoch == target.epoch &&
                    reader?.firstSummary?.revision == target.edit
            case .action("original"): return reader?.disclosure(target) != nil
            case .action("earlier"): return reader?.earlierTurns(target) != nil
            case .action("summaries"):
                return reader?.canCheckSummaries == true && reader?.id == target.session && reader?.epoch == target.epoch
            case .edit: return reader?.id == target.session && reader?.composer?.epoch == target.epoch
            case .send, .action("steer"):
                return reader?.id == target.session && reader?.composer?.epoch == target.epoch
                    && reader?.composer?.edit == target.edit
            case .action("review"):
                guard let reader, reader.id == target.session, reader.epoch == target.epoch,
                      let link = drawn.link, link.passage.revision == target.edit,
                      reader.contains(link.passage) else { return false }
                return drawn.role == .link && link.address != nil && !link.fragments.isEmpty
            case .action("menu"):
                guard let id = target.session else { return false }
                return hovered == id && visible[id]?.epoch == target.epoch
            case .action: return false
            }
        }

        private func keyboard(_ key: Key) -> Command? {
            if key == .escape { return reader.map(Command.close) }
            let controls = last?.nodes.compactMap { node in
                node.enabled && !node.visibleRect.isEmpty && node.role != nil ? node.target : nil
            } ?? []
            if key == .tab || key == .backTab {
                let backwards = key == .backTab
                let from = controls.firstIndex { $0.id == focus } ?? (backwards ? controls.count : -1)
                let next = from + (backwards ? -1 : 1)
                guard controls.indices.contains(next) else {
                    releaseFocus()
                    return .moveOutside(backwards: backwards)
                }
                return input(.focus(controls[next]))
            }
            if key == .enter {
                if let focus, let target = paint[focus]?.target { return input(.activate(target)) }
                if let selected, let card = visible[selected] { return .select(card) }
                return nil
            }
            guard !layout.grid.isEmpty, !order.isEmpty, focus != Conversation.editorID else { return nil }
            let i = selected.flatMap { index[$0] }
            let lines = max(1, Int(layout.grid.height / layout.stride))
            let step: Int
            switch key {
            case .left: step = -1
            case .right: step = 1
            case .up: step = -layout.columns
            case .down: step = layout.columns
            case .home: step = -order.count
            case .end: step = order.count
            case .pageUp: step = -lines * layout.columns
            case .pageDown: step = lines * layout.columns
            default: return nil
            }
            let start = key == .home || (step > 0 && key != .end) ? 0 : order.count - 1
            let next = max(0, min(order.count - 1, i.map { $0 + step } ?? start))
            select(order[next], reveal: true)
            focus = Card.key(order[next])
            return nil
        }

        /// The host supplies only visible rows. Editing the reply never
        /// resolves another card or traverses the list of sessions.
        func draw(card: (ID) -> Card?, typeset: SetPassage? = nil, measure: Measure) -> Frame? {
            guard needsFrame else { return nil }
            needsFrame = false
            if pendingReveal, let selected, let idx = index[selected], !layout.grid.isEmpty {
                offset = layout.reveal(idx, from: offset)
                pendingReveal = false
            }
            if gridDirty { buildGrid(card) }
            var next = gridNodes
            if let reader, !layout.reader.isEmpty {
                document.place(reader, in: layout.reader, submitted: sent, mounted: paint[Conversation.editorID]?.target,
                               typeset: typeset, measure: measure, into: &next)
            }
            let frame = paint.publish(next, size: layout.size, focus: focus, selection: selection, repaint: repaint)
            repaint = false
            focus = paint.last?.focus
            return frame
        }

        private func buildGrid(_ resolve: (ID) -> Card?) {
            gridDirty = false
            gridNodes.removeAll(keepingCapacity: true)
            var resolved: [ID: Card] = [:]
            var rejected: Set<ID> = []
            if !layout.grid.isEmpty {
                gridNodes.append(Node(id: "grid", rect: layout.grid, clip: layout.grid, style: .background))
                for idx in layout.visible(offset) {
                    let id = order[idx]
                    let rect = layout.rect(idx, offset: offset)
                    guard rect.intersects(layout.grid) else { continue }
                    guard !missing.contains(id), let value = visible[id] ?? resolve(id),
                          id.utf8.elementsEqual(value.id.utf8) else { rejected.insert(id); continue }
                    resolved[id] = value
                    value.place(rect, clip: layout.grid, selected: id == selected, hovered: id == hovered, into: &gridNodes)
                }
            }
            visible = resolved
            missing = rejected
        }
    }
}
