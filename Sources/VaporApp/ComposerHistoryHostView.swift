// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct ComposerHistoryHostView: View {
    @Bindable var store: PoolStore
    let menus: VaporOverlayCoordinator
    var close: (() -> Void)?

    var body: some View {
        let host = store.state.selectedHostId
        let local = store.connectionMode == .local(.defaultLocal)
        let rows = store.state.filteredTasks.filter { local || (host != nil && $0.hostId == host) }
        let supportsMeaningSearch = local && store.daemonFeatures?.features.contains("history-hybrid-v1") == true
        let draft = store.currentDraft
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recent prompts").font(VaporFont.regular(14))
                Spacer()
                if let close {
                    Button("Close", action: close)
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityLabel("Close recent prompts")
                }
            }
            VaporDraftHistory(draft: draft, canEdit: { store.currentDraft === draft && DispatchBar.canRecoverDraft(store) })
                .id(ObjectIdentifier(draft))
            VaporComposerHistory(records: rows, menus: menus, slot: store.marks.slot(for:),
                                 prepare: supportsMeaningSearch ? CloudHostLinker.prepareHistoryBatch : nil,
                                 load: local && store.allowConnections && store.isConnected ? Self.load : nil, showsHeading: false)
                .id(SessionHistoryScope(client: store.client, hostID: host, hosts: store.state.hosts))
        }
    }

    /// The installed CLI authenticates the read against its own local daemon.
    private static func load(_ filter: ComposerHistoryFilter, _ cursor: String?) async throws -> ComposerHistoryPage {
        let request = try ComposerHistoryRequest(filter: filter, cursor: cursor)
        return try await CloudHostLinker.queryPromptHistory(request)
    }
}
