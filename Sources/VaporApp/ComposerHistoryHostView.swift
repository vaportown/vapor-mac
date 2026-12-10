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
        VaporComposerHistory(records: rows, menus: menus, slot: store.marks.slot(for:), close: close,
                             prepare: supportsMeaningSearch ? CloudHostLinker.prepareHistoryBatch : nil,
                             load: local && store.allowConnections ? Self.load : nil)
            .id(SessionHistoryScope(client: store.client, hostID: host, hosts: store.state.hosts))
    }

    /// The installed CLI authenticates the read against its own local daemon.
    private static func load(_ filter: ComposerHistoryFilter, _ cursor: String?) async throws -> ComposerHistoryPage {
        let request = try ComposerHistoryRequest(filter: filter, cursor: cursor)
        return try await CloudHostLinker.queryPromptHistory(request)
    }
}
