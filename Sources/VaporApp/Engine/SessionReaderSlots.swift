// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

// The split pane already offers the final size. Pass it straight through to
// the reader without measuring either child during the window's size probes.
struct SessionReaderLayout: Layout {
    struct DocumentHeight: LayoutValueKey {
        static let defaultValue: CGFloat = 0
    }

    static let minimumCardHeight: CGFloat = 40
    static let foldedHeight: CGFloat = 28

    static func canFold(_ visibleHeight: CGFloat) -> Bool {
        visibleHeight >= 2 * foldedHeight
    }

    static func cardHeight(in height: CGFloat, document: CGFloat) -> CGFloat {
        let limit = min(height / 3, height - VaporScene.ReplyLayout.minimumReaderHeight).rounded(.down)
        guard document > 0, limit >= minimumCardHeight else { return 0 }
        return min(limit, document)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let reader = subviews.last else { return }
        var body = bounds
        if subviews.count > 1 {
            let cards = subviews[0]
            let height = Self.cardHeight(in: bounds.height, document: cards[DocumentHeight.self])
            let split = bounds.divided(atDistance: height, from: .minYEdge)
            cards.place(at: split.slice.origin, proposal: ProposedViewSize(split.slice.size))
            body = split.remainder
        }
        reader.place(at: body.origin, proposal: ProposedViewSize(body.size))
    }
}

// spec[impl plugin.region.compose-data] spec[impl session.timeline.composer]
/// A plug-in can arrive or go away during input composition. Keep the
/// reader at the same structural position for the entire conversation.
struct SessionReaderSlots: ViewModifier {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel

    func body(content: Content) -> some View {
        SessionReaderLayout {
            Cards(reader: self)
            content
        }
    }

    private var current: Bool {
        let state = store.gridPresentation
        return store.isMainWindowOpen && model.pane == .sessions && !model.sessionsCovered
            && SessionIdentity.same(model.panelSelection, task.hostIdentity)
            && SessionIdentity.same(model.selection, task.hostIdentity)
            && !state.subscriptionRequired && !store.pendingDispatches.hides(task)
            && (state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, task.hostId))
            && (!store.allowConnections || (model.workspaceConnected(store) && store.sessionsCurrent
                && !store.selectionNeedsSessionList && store.wakeHosts == nil))
    }

    struct Visit: Hashable {
        let window, selection, connection, access: UInt64
    }

    var visit: Visit {
        Visit(window: store.windowToolVisit, selection: model.forumImageVisit,
              connection: store.connectionGeneration, access: store.sessionApprovalRevision)
    }

    // Hiding and reopening the same document must retire any press in flight.
    @Observable @MainActor final class Fold {
        private(set) var revision: UInt64 = 0
        var collapsed: Bool { !revision.isMultiple(of: 2) }
        func toggle() { revision &+= 1 }
    }

    struct CardVisit: Hashable {
        let visit: Visit
        let controls: ObjectIdentifier?
    }

    func cardVisit(in slots: VaporSessionSlotProjection) -> CardVisit? {
        guard slots.node(.sessionDetailAttentionCard, task: task) != .defaultSlot ||
            slots.node(.sessionDetailBodyCards, task: task) != .defaultSlot ||
            slots.node(.sessionDetailFooter, task: task) != .defaultSlot, current else { return nil }
        return CardVisit(visit: visit, controls: slots.controlIdentity(for: task))
    }

    func disclosureAction(in slots: VaporSessionSlotProjection, fold: Fold) -> @MainActor () -> Void {
        let offered = cardVisit(in: slots)
        let revision = fold.revision
        return {
            guard let offered, fold.revision == revision, cardVisit(in: slots) == offered else { return }
            fold.toggle()
        }
    }

    /// A retained action must still belong to the exact control that offered it.
    func slot(_ id: VaporSlotId, in projection: VaporSessionSlotProjection,
              fold: Fold? = nil) -> VaporSessionSlot<EmptyView>? {
        let node = projection.node(id, task: task)
        guard node != .defaultSlot, fold?.collapsed != true else { return nil }
        let revision = projection.actionRevision(id, task: task)
        let offered = visit
        let visible = fold?.revision
        let handle = SessionActions.slotHandler(for: task, store: store)
        return VaporSessionSlot(id, task: task, onAction: { action in
            guard current, visit == offered, fold?.revision == visible,
                  projection.actionRevision(id, task: task) == revision,
                  projection.node(id, task: task) == node else { return }
            handle(action)
        })
    }

    private struct Cards: View {
        let reader: SessionReaderSlots
        @Environment(\.vaporSessionSlotProjection) private var slots

        var body: some View {
            if let visit = reader.cardVisit(in: slots) {
                CardDocument(reader: reader, slots: slots).id(visit)
            }
        }
    }

    private struct CardDocument: View {
        let reader: SessionReaderSlots
        let slots: VaporSessionSlotProjection
        @State private var fold = Fold()
        @State private var canFold = false
        // The provisional height must not offer a fold before measurement.
        @State private var measured = SessionReaderLayout.minimumCardHeight

        var body: some View {
            // A short window must remove the controls from keyboard and
            // accessibility navigation, even while the editor stays mounted.
            let height = fold.collapsed ? SessionReaderLayout.foldedHeight : measured
            let ideal = min(height, SessionReaderLayout.minimumCardHeight)
            ViewThatFits(in: .vertical) {
                ZStack(alignment: .topLeading) {
                    if !fold.collapsed {
                        document.onGeometryChange(for: Bool.self) {
                            SessionReaderLayout.canFold($0.size.height)
                        } action: { canFold = $0 }
                    }
                    if fold.collapsed || canFold { disclosure }
                }
                .frame(maxWidth: .infinity, minHeight: ideal, idealHeight: ideal, alignment: .topLeading)
                .privacySensitive()
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
            .layoutValue(key: SessionReaderLayout.DocumentHeight.self, value: height)
        }

        private var document: some View {
            // Observe all offers here, outside the hosted scroll document.
            let attention = reader.slot(.sessionDetailAttentionCard, in: slots, fold: fold)
            let cards = reader.slot(.sessionDetailBodyCards, in: slots, fold: fold)
            let footer = reader.slot(.sessionDetailFooter, in: slots, fold: fold)
            return VaporSmoothScrollView(wheelTargetsViewport: true) {
                VStack(alignment: .leading, spacing: 8) {
                    if let attention { attention }
                    if let cards { cards }
                    if let footer { footer }
                }
                .padding(.horizontal, MainWindowMetrics.detailPadding)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { measured = $0 }
            }
        }

        // The chevron fits in the existing inset. It takes no height from
        // the open document and leaves the shared Apps panel alone.
        private var disclosure: some View {
            let collapsed = fold.collapsed
            let label = collapsed ? "Show app cards" : "Hide app cards"
            return Button(action: reader.disclosureAction(in: slots, fold: fold)) {
                HStack(spacing: 0) {
                    VaporGlyphIcon(glyph: collapsed ? .chevronRight : .chevronDown, size: 12)
                        .frame(width: MainWindowMetrics.detailPadding)
                    if collapsed { Text("App cards").font(VaporFont.regular(11)) }
                }
                .foregroundStyle(VaporTheme.inkMuted)
                .frame(height: SessionReaderLayout.foldedHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vapor.reader.appCards")
            .accessibilityLabel(label)
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            .help(label)
        }
    }
}
