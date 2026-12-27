// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Hover state belongs to a section, but a press belongs to one visit and
/// one binding. Reusing a wrapper ID must not transfer a held click, a Rex
/// command or an accessibility action to a new conversation.
struct MenuSessionOffer: Hashable {
    private let target: GridMenu.Target
    private let selectedHost: String?
    private let generation: UInt64
    private let visit: UInt64
    private let authority: UInt64
    var menuID: String { "task." + target.task.hostIdentity }

    @MainActor
    init(_ task: TaskRecord, in store: PoolStore) {
        target = GridMenu.Target(task: task)
        selectedHost = store.menuPresentation.selectedHostId
        generation = store.connectionGeneration
        visit = store.menuToolVisit
        authority = store.sessionApprovalRevision
    }

    static func == (old: Self, new: Self) -> Bool {
        old.generation == new.generation && old.visit == new.visit && old.authority == new.authority
            && SessionIdentity.same(old.selectedHost, new.selectedHost)
            && old.target == new.target
            && SessionIdentity.same(old.target.task.id, new.target.task.id)
            && SessionIdentity.same(old.target.task.hostId, new.target.task.hostId)
            && old.target.task.attention == new.target.task.attention
            && SessionIdentity.same(old.target.task.attention?.message, new.target.task.attention?.message)
            && old.target.task.browserNeed == new.target.task.browserNeed
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(generation)
        hasher.combine(visit)
        hasher.combine(authority)
        hasher.combine(target.task.hostIdentity)
    }

    @MainActor
    func current(in store: PoolStore) -> TaskRecord? {
        guard store.sessionsCurrent, !store.browsingPromptHistory,
              !store.allowConnections || store.isPopoverOpen, !store.state.subscriptionRequired,
              let row = VaporSessionSlotProjection.actionTarget(target.task, in: store.state.filteredTasks,
                                                                selectedHost: store.state.selectedHostId),
              !store.pendingDispatches.hides(row), row.needsYou || !store.marks.isArchived(row),
              Self(row, in: store) == self else { return nil }
        return row
    }
}

/// The scroll document already decides which rows are mounted. One display
/// link services all their pending updates. A hidden or retired row is never
/// kept alive by its place in the queue.
@MainActor
final class MenuSceneFrames {
    private let waiting = NSHashTable<VaporSceneView>.weakObjects()
    private weak var clock: VaporSceneView?
    private var generation: UInt64 = 0

    func attach(_ next: VaporSceneView) {
        guard clock !== next else { return }
        if let clock { detach(clock) }
        clock = next
        generation &+= 1
        next.onFrame = { [weak self, weak next, generation] in
            guard let self, let next, self.clock === next else { return }
            self.draw(from: next, generation: generation)
        }
        if waiting.count > 0 { next.requestFrame() }
    }

    func detach(_ owner: VaporSceneView) {
        guard clock === owner else { return }
        clock = nil
        owner.onFrame = nil
        owner.reset()
    }

    func enqueue(_ view: VaporSceneView) {
        waiting.add(view)
        clock?.requestFrame()
    }

    func remove(_ view: VaporSceneView) {
        waiting.remove(view)
    }

    private func draw(from owner: VaporSceneView, generation: UInt64) {
        // A tick can retire a peer or move a row to a different queue.
        // Remove each entry before drawing so a new request survives.
        for view in waiting.allObjects {
            guard clock === owner, self.generation == generation else { return }
            guard waiting.contains(view) else { continue }
            waiting.remove(view)
            view.flushFrame()
        }
    }
}

struct MenuSceneClock: NSViewRepresentable {
    let frames: MenuSceneFrames

    @MainActor
    final class Coordinator {
        private var queue: MenuSceneFrames?

        func bind(_ view: VaporSceneView, to next: MenuSceneFrames?) {
            guard queue !== next else { return }
            queue?.detach(view)
            queue = next
            next?.attach(view)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> VaporSceneView {
        let view = VaporSceneView(frame: .zero)
        view.isDecoration = true
        context.coordinator.bind(view, to: frames)
        return view
    }

    func updateNSView(_ view: VaporSceneView, context: Context) {
        context.coordinator.bind(view, to: frames)
    }

    static func dismantleNSView(_ view: VaporSceneView, coordinator: Coordinator) {
        coordinator.bind(view, to: nil)
    }
}

extension VaporScene {
    /// Regular labels share the renderer with the main window. Native rich
    /// labels retain their own selection, disclosure and URL hit testing.
    /// A nil string reserves the corresponding band for the native content.
    struct CompactRow {
        let leading: Ornament
        let side: CGFloat
        let title: String?
        let titleMotion: Motion?
        let progress: String?
        let isSwitching: Bool
        let tools: [String]
        let working: Bool
        let detail: String?
        let provider: String

        static let height: CGFloat = 31
        static let secondLine: CGFloat = 17
        var indent: CGFloat { side + 8 }

        @MainActor
        init?(task: TaskRecord, display: SessionDisplay, slots: VaporSessionSlotProjection,
              detail: String, plainDetail: Bool, plainTitle: Bool, recent: [VaporGlyph] = [],
              active: Bool = false) {
            let mark = TaskPresentation.mark(for: task)
            switch slots.node(.sessionRowLeadingVisual, task: task) {
            case .defaultSlot:
                leading = .mark(mark.rawValue)
                side = 14
            case .sessionAvatar(let id, let size, let status):
                guard size.isFinite, size > 0, size <= 25 else { return nil }
                leading = .avatar(id: id, status: status.rawValue, topic: nil, slot: nil)
                side = CGFloat(size)
            default:
                // A plug-in supplied its own layout or action.
                return nil
            }
            if plainTitle, case .defaultSlot = slots.node(.sessionRowTitle, task: task) {
                title = VaporMarkdownPreview.literalTitle(display.titleSource)
            } else { title = nil }
            // The offer resets the whole scene on a new visit or binding.
            titleMotion = active && title != nil && !task.needsYou && !display.isSwitching && !display.showingPreview
                ? .activity(.init(task: task, active: true), epoch: 0) : nil
            progress = title != nil ? display.progress : nil
            isSwitching = display.isSwitching
            tools = title == nil ? [] : recent.suffix(3).map(\.rawValue)
            working = mark == .working
            if title != nil, plainDetail, case .defaultSlot = slots.node(.sessionRowMeta, task: task) {
                self.detail = detail
            } else { self.detail = nil }
            provider = task.provider.rawValue
        }

        func matches(_ other: Self) -> Bool {
            guard leading == other.leading, side == other.side, working == other.working, tools == other.tools,
                  titleMotion == other.titleMotion, isSwitching == other.isSwitching,
                  SessionIdentity.same(title, other.title), SessionIdentity.same(progress, other.progress),
                  SessionIdentity.same(detail, other.detail), SessionIdentity.same(provider, other.provider) else {
                return false
            }
            if case .avatar(let id, _, _, _) = leading, case .avatar(let otherID, _, _, _) = other.leading {
                return SessionIdentity.same(id, otherID)
            }
            return true
        }

        /// Keep only the rendered values. A gesture and the accessibility
        /// custom actions stay with the surrounding Rex button.
        func nodes(size: CGSize, measure: (String, Style) -> CGFloat) -> [Node] {
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return [] }
            let clip = CGRect(origin: .zero, size: size)
            let art = if case .avatar = leading { side + 1.5 } else { side }
            var result = [Node(id: "menu.mark", rect: CGRect(x: 0, y: 0, width: art, height: art),
                               clip: clip, style: .label, ornament: leading)]
            let available = max(0, size.width - indent)
            guard let title, available > 0 else { return result }
            let gap: CGFloat = 6
            let active: Style = working ? .menuStatus : .menuMeta
            let label: String? = progress.flatMap { $0.isEmpty ? nil : $0 }
            var nameWidth = available
            if !tools.isEmpty || label != nil {
                // Reserve at least half the line or 64 points for an identifying
                // prefix. On a narrow row shed old icons and clip activity first.
                let natural = measure(title, .menuTitle)
                let reserved = min(available, natural, max(64, floor(available / 2)))
                let rest = available - reserved
                var icons = tools[...]
                let minimumLabel: CGFloat = label == nil ? 0 : 24 + gap
                while !icons.isEmpty && gap + CGFloat(icons.count) * 13 - 3 + minimumLabel > rest {
                    icons = icons.dropFirst()
                }
                let iconSpace: CGFloat = icons.isEmpty ? 0 : gap + CGFloat(icons.count) * 13 - 3
                let room = rest - iconSpace - gap
                let width = room >= 24 ? label.map { min(room, measure($0, active)) } ?? 0 : 0
                // Give a short title a stable width while its activity changes.
                nameWidth = min(natural, available - iconSpace - (width > 0 ? width + gap : 0))
                let x = indent + nameWidth + gap
                for (index, glyph) in icons.enumerated() {
                    let box = CGRect(x: x + CGFloat(index) * 13, y: 0, width: 10, height: 15)
                    result.append(Node(id: "menu.tool.\(index)", rect: box, clip: clip, style: .menuTool, text: glyph))
                }
                if let label, width > 0 {
                    let box = CGRect(x: x + iconSpace, y: 0, width: width, height: 15)
                    result.append(Node(id: "menu.progress", rect: box, clip: clip, style: active, text: label,
                                       motion: isSwitching ? .switching : nil))
                }
            }
            result.append(Node(id: "menu.title", rect: CGRect(x: indent, y: 0, width: nameWidth, height: 15),
                               clip: clip, style: .menuTitle, text: title, motion: titleMotion))
            if let detail {
                result.append(Node(id: "menu.provider", rect: CGRect(x: indent, y: Self.secondLine + 2, width: 10, height: 10),
                                   clip: clip, style: .label, ornament: .provider(provider)))
                let text = CGRect(x: indent + 15, y: Self.secondLine, width: max(0, available - 15), height: 14)
                result.append(Node(id: "menu.detail", rect: text, clip: clip, style: .menuMeta, text: detail))
            }
            return result
        }
    }
}

/// The surrounding button remains the only focus and accessibility element.
/// This view owns the visual nodes, never the request, input field or menu.
struct MenuSceneSurface: NSViewRepresentable {
    let row: VaporScene.CompactRow
    let offer: MenuSessionOffer
    let frames: MenuSceneFrames?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> Driver { Driver() }

    func makeNSView(context: Context) -> VaporSceneView {
        let view = VaporSceneView(frame: .zero)
        context.coordinator.attach(view, frames: frames)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: VaporSceneView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: max(0, width), height: VaporScene.CompactRow.height)
    }

    func updateNSView(_ view: VaporSceneView, context: Context) {
        view.sessionMotionSuspended = reduceMotion || contrast == .increased
        context.coordinator.bind(to: frames)
        context.coordinator.offer(row, for: offer, scheme: scheme, contrast: contrast, enabled: isEnabled)
    }

    static func dismantleNSView(_ view: VaporSceneView, coordinator: Driver) {
        coordinator.detach()
    }

    @MainActor
    final class Driver {
        private weak var view: VaporSceneView?
        private var queue: MenuSceneFrames?
        private var row: VaporScene.CompactRow?
        private var binding: MenuSessionOffer?
        private var enabled = true
        private var palette: Palette?
        private var builder = VaporScene.FrameBuilder()
        private var widths = [VaporScene.Style: (String, CGFloat)]()

        private struct Palette: Equatable {
            var scheme: ColorScheme
            var contrast: ColorSchemeContrast
            var preference: VaporAppearancePreference
            var interface: String
        }

        func attach(_ view: VaporSceneView, frames: MenuSceneFrames?) {
            self.view = view
            view.isDecoration = true
            view.passesWheelToViewport = true
            bind(to: frames)
            view.onFrame = { [weak self] in self?.draw() }
        }

        func bind(to next: MenuSceneFrames?) {
            guard queue !== next, let view else { return }
            queue?.remove(view)
            view.enqueueFrame = nil
            // A previously standalone row might already have its own running
            // display link. Drop it and re-enqueue only on the new owner.
            view.reset()
            queue = next
            if let next { view.enqueueFrame = { [weak next] in next?.enqueue($0) } }
            if row != nil { view.requestFrame() }
        }

        func offer(_ next: VaporScene.CompactRow, for binding: MenuSessionOffer,
                   scheme: ColorScheme, contrast: ColorSchemeContrast, enabled: Bool = true) {
            guard let view else { return }
            if self.binding != binding {
                // A recycled row can receive a second offer before its tick.
                // Retire the previous pixels and pending data immediately.
                if self.binding != nil { view.reset() }
                self.binding = binding
                row = nil
                builder = VaporScene.FrameBuilder()
                widths.removeAll(keepingCapacity: true)
            }
            let theme = VaporAppearanceModel.shared
            let key = Palette(scheme: scheme, contrast: contrast, preference: theme.preference,
                              interface: theme.interfaceFontName)
            if palette != key {
                palette = key
                widths.removeAll(keepingCapacity: true)
                view.useVaporAppearance(scheme: scheme, contrast: contrast)
            } else if self.enabled == enabled, row?.matches(next) == true, view.scene != nil {
                return
            }
            if next.progress == nil { widths.removeAll(keepingCapacity: true) }
            self.enabled = enabled
            row = next
            view.requestFrame()
        }

        func detach() {
            if let view { queue?.remove(view) }
            queue = nil
            view?.onFrame = nil
            view?.enqueueFrame = nil
            view?.reset()
            view = nil
            row = nil
            binding = nil
            palette = nil
            builder = VaporScene.FrameBuilder()
            widths.removeAll()
        }

        private func draw() {
            guard let view, let row else { return }
            let size = view.bounds.size
            var nodes = row.nodes(size: size) { text, style in
                if let (old, width) = widths[style], old.utf8.elementsEqual(text.utf8) { return width }
                let font = view.palette.type(style).font
                let width = ceil((text as NSString).size(withAttributes: [.font: font]).width)
                widths[style] = (text, width)
                return width
            }
            if !enabled {
                for index in nodes.indices { nodes[index].enabled = false }
            }
            if let frame = builder.publish(nodes, size: size) ?? builder.last { view.apply(frame) }
        }
    }
}
