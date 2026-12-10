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
        VaporComposerHistory(records: rows, menus: menus, slot: store.marks.slot(for:), close: close,
                             load: local && store.allowConnections ? Self.load : nil)
            .id(SessionHistoryScope(client: store.client, hostID: host, hosts: store.state.hosts))
    }

    /// The installed CLI authenticates the read against its own local daemon.
    private static func load(_ filter: ComposerHistoryFilter, _ cursor: String?) async throws -> ComposerHistoryPage {
        let request = try ComposerHistoryRequest(filter: filter, cursor: cursor)
        let page = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "prompts", "--query-stdin"],
            input: try JSONEncoder().encode(request), endpoint: .defaultLocal)
        return try request.decodePage(page)
    }
}
