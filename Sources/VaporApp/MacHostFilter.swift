// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

extension PoolState {
    /// Count offline rows too. An online row cannot speak for a second Mac with the same ID.
    var currentMacChoices: [HostSummary] {
        hasCurrentHosts ? Self.uniqueMacChoices(hosts) : []
    }

    static func uniqueMacChoices(_ hosts: [HostSummary]) -> [HostSummary] {
        if hosts.count < 2 { return hosts.first?.hostId.isEmpty == false ? hosts : [] }
        var seen = Set<String>(), repeated = Set<String>()
        for host in hosts where !seen.insert(host.identityKey).inserted { repeated.insert(host.identityKey) }
        return hosts.filter { !$0.hostId.isEmpty && (repeated.isEmpty || !repeated.contains($0.identityKey)) }
    }
}

/// Offline Macs remain filters. Cached availability and ambiguous IDs cannot authorize a change.
// spec[impl ui.action.primary]
struct MacHostFilter: Equatable {
    private struct Choice: Equatable {
        let key, id, name: String
        let online: Bool
    }

    private let choices: [Choice]
    private let selection: String?
    let showsFilter: Bool
    var canChange: Bool { !choices.isEmpty || selection != nil }
    let title: String
    let status: String

    init(_ state: PoolState) {
        let selected = state.selectedHostId.map(SessionIdentity.component)
        selection = selected
        showsFilter = state.hosts.count > 1 || selected != nil
        let rows = state.currentMacChoices.map { host in
            Choice(key: host.identityKey, id: host.hostId, name: host.name.isEmpty ? host.hostId : host.name, online: host.online)
        }
        choices = rows
        if let selected {
            title = rows.first { $0.key == selected }?.name ?? "Mac unavailable"
        } else {
            title = "All Macs"
        }
        if !state.hasCurrentHosts { status = "Checking Macs…" }
        else if rows.count != state.hosts.count { status = "Some Macs unavailable" }
        else { status = "\(rows.filter(\.online).count) online" }
    }

    @MainActor
    func items(in store: PoolStore) -> [VaporMenuItem] {
        let generation = store.connectionGeneration
        func select(_ id: String?) {
            guard store.connectionGeneration == generation, store.canSelectHost(id) else { return }
            store.onNavigate?(.host(id))
        }
        let all = VaporMenuItem(id: "hosts.all", title: "All Macs", isSelected: selection == nil) { select(nil) }
        return [all] + choices.map { row in
            VaporMenuItem(id: "hosts.id." + row.key, title: row.name,
                          dotColor: row.online ? VaporTheme.ok : VaporTheme.inactiveInk,
                          isSelected: selection == row.key) { select(row.id) }
        }
    }
}
