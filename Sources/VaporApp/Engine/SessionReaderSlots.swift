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
            && model.panelSelection == task.hostIdentity && model.selection == task.hostIdentity
            && !state.subscriptionRequired && !store.pendingDispatches.hides(task)
            && (state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, task.hostId))
            && (!store.allowConnections || (model.workspaceConnected(store) && store.sessionsCurrent
                && !store.selectionNeedsSessionList && store.wakeHosts == nil))
    }

    /// A retained action must still belong to the exact control that offered it.
    func slot(_ id: VaporSlotId, in projection: VaporSessionSlotProjection) -> VaporSessionSlot<EmptyView>? {
        let node = projection.node(id, task: task)
        guard node != .defaultSlot else { return nil }
        let revision = projection.actionRevision(id, task: task)
        let visit = store.windowToolVisit
        let connection = store.connectionGeneration
        let access = store.sessionApprovalRevision
        let handle = SessionActions.slotHandler(for: task, store: store)
        return VaporSessionSlot(id, task: task, onAction: { action in
            guard current, visit == store.windowToolVisit, connection == store.connectionGeneration,
                  access == store.sessionApprovalRevision, projection.actionRevision(id, task: task) == revision,
                  projection.node(id, task: task) == node else { return }
            handle(action)
        })
    }

    private struct Cards: View {
        let reader: SessionReaderSlots
        @Environment(\.vaporSessionSlotProjection) private var slots

        var body: some View {
            let cards = reader.slot(.sessionDetailBodyCards, in: slots)
            let footer = reader.slot(.sessionDetailFooter, in: slots)
            if cards != nil || footer != nil, reader.current {
                CardDocument(cards: cards, footer: footer)
            }
        }
    }

    private struct CardDocument: View {
        let cards: VaporSessionSlot<EmptyView>?
        let footer: VaporSessionSlot<EmptyView>?
        @State private var measured: CGFloat = 64

        var body: some View {
            // A short window must remove the controls from keyboard and
            // accessibility navigation, even while the editor stays mounted.
            let ideal = min(measured, SessionReaderLayout.minimumCardHeight)
            ViewThatFits(in: .vertical) {
                VaporSmoothScrollView(wheelTargetsViewport: true) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let cards { cards }
                        if let footer { footer }
                    }
                    .padding(.horizontal, MainWindowMetrics.detailPadding)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { measured = $0 }
                }
                .frame(minHeight: ideal, idealHeight: ideal)
                .privacySensitive()
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
            .layoutValue(key: SessionReaderLayout.DocumentHeight.self, value: measured)
        }
    }
}
