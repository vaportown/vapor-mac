// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

struct MissionGridKey: Hashable {
    let host: String
    let id: String

    init(_ mission: VaporMission) {
        host = mission.host
        id = mission.id
    }
}

extension VaporMission {
    var gridKey: MissionGridKey { MissionGridKey(self) }
}

/// One account, endpoint and set of reachable hosts. Host activity timestamps do
/// not change the scope or make a new request.
struct MissionGridScope: Hashable {
    let mode: RelayConnectionMode
    let targets: [String?]

    init(mode: RelayConnectionMode, host: String?, hosts: [HostSummary], online: Bool) {
        self.mode = mode
        guard online else { targets = []; return }
        if mode.isCloudRelay {
            let live = Set(hosts.filter(\.online).map(\.hostId))
            targets = host.map { live.contains($0) ? [$0] : [] } ?? live.sorted().map(Optional.some)
        } else {
            targets = [host]
        }
    }

    func includes(_ host: String) -> Bool {
        targets.contains(host) || (!mode.isCloudRelay && targets.contains(nil))
    }

    @MainActor init(_ store: PoolStore) {
        self.init(mode: store.connectionMode, host: store.state.selectedHostId, hosts: store.state.hosts,
                  online: store.isConnected && !store.state.subscriptionRequired)
    }
}

struct MissionGridRead: Equatable {
    let scope: MissionGridScope
    let refresh: UInt
    let workspaceOpen: Bool
}

@MainActor @Observable
final class MissionGrid {
    typealias Read = @Sendable (String?, String?) async throws -> MissionPage
    private(set) var scope: MissionGridScope?
    private(set) var rows: [VaporMission] = []
    private(set) var more: [String: String] = [:]
    private(set) var failed = false
    private(set) var busy = false
    private var request = UUID()

    func load(_ source: MissionGridScope, nextPage: Bool = false, read: @escaping Read) async {
        if nextPage && (busy || source != scope || more.isEmpty) { return }
        let id = UUID()
        request = id
        if source != scope {
            rows = []
            more = [:]
        }
        scope = source
        let queries: [(String?, String?)] = nextPage ? more.keys.sorted().map { ($0, more[$0]) } : source.targets.map { ($0, nil) }
        if !nextPage { more = [:] }
        var hadFailure = nextPage && failed
        failed = false
        busy = true
        defer { if request == id { busy = false } }
        var combined = nextPage ? rows : []
        var pending = nextPage ? more : [:]
        // Each host owns its cursor. A failed host leaves its peers' results usable.
        for start in stride(from: 0, to: queries.count, by: 4) {
            let batch = queries[start..<min(start + 4, queries.count)]
            let pages = await withTaskGroup(of: MissionPage?.self, returning: [MissionPage?].self) { group in
                for (host, cursor) in batch { group.addTask { try? await read(host, cursor) } }
                var pages: [MissionPage?] = []
                for await page in group { pages.append(page) }
                return pages
            }
            guard !Task.isCancelled, request == id else { return }
            for page in pages {
                guard let page else { hadFailure = true; continue }
                combined += page.missions
                pending[page.host] = page.nextCursor
            }
        }
        guard !Task.isCancelled, request == id else { return }
        rows = combined.sorted { ($0.host, $0.id) < ($1.host, $1.id) }
        more = pending
        failed = hadFailure
    }
}
