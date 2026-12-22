// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

// spec[impl plugin.region.compose-data] spec[impl session.timeline.composer]
/// A plug-in can arrive or go away during input composition. Keep the
/// reader at the same structural position for the entire conversation.
struct SessionReaderSlots: ViewModifier {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel

    func body(content: Content) -> some View {
        GeometryReader { bounds in
            VStack(spacing: 0) {
                Cards(reader: self, height: bounds.size.height)
                content
            }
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
        let height: CGFloat
        @Environment(\.vaporSessionSlotProjection) private var slots
        @State private var measured: CGFloat = 64

        var body: some View {
            let cards = reader.slot(.sessionDetailBodyCards, in: slots)
            let footer = reader.slot(.sessionDetailFooter, in: slots)
            // The complete record remains available in short windows. Never
            // let a tall card push the live editor below its mounting limit.
            let limit = min(height / 3, height - VaporScene.ReplyLayout.minimumReaderHeight).rounded(.down)
            if limit >= 40, cards != nil || footer != nil, reader.current {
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
                .frame(height: min(limit, measured))
                .privacySensitive()
            }
        }
    }
}
