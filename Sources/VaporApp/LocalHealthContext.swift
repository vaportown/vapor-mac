// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Local Health has no relay API. Keep the lookup key separate from anything copied into a draft.
/// spec[impl health.development.local]
struct LocalHealthContext: Hashable {
    enum Target: Hashable {
        case mac
        case session(String)
        case harness(String)
        case mission(String)

        // The host looks up the exact bytes passed to the CLI.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.arguments.elementsEqual(rhs.arguments) { $0.utf8.elementsEqual($1.utf8) }
        }

        func hash(into hasher: inout Hasher) {
            for argument in arguments { hasher.combine(Data(argument.utf8)) }
        }

        var label: String {
            switch self {
            case .mac: "This Mac"
            case .session: "Session"
            case .harness: "Harness"
            case .mission: "Mission"
            }
        }

        var controlID: String {
            switch self {
            case .mac: "vapor.health.scope.mac"
            case .session: "vapor.health.scope.session"
            case .harness: "vapor.health.scope.harness"
            case .mission: "vapor.health.scope.mission"
            }
        }

        var arguments: [String] {
            let flags: [String] = switch self {
            case .mac: []
            case .session(let id): ["--session", id]
            case .mission(let id): ["--mission", id]
            case .harness(let id): ["--harness", id]
            }
            return ["health", "--json"] + flags
        }
    }

    let targets: [Target]
    private let host: Data?
    // A switch can preserve the wrapper and change its account or native conversation.
    private let source: SessionSummaryRequest.Selection?

    private init(_ targets: [Target], host: String?, source: SessionSummaryRequest.Selection? = nil) {
        self.targets = targets
        self.host = host.map { Data($0.utf8) }
        self.source = source
    }

    static func installation(mode: RelayConnectionMode, state: PoolState, daemonHost: String?) -> Self? {
        guard mode == .local(.defaultLocal) else { return nil }
        if let selected = state.selectedHostId {
            guard let daemonHost, valid(daemonHost), selected.utf8.elementsEqual(daemonHost.utf8),
                  state.hasInitialSnapshot, !state.hosts.isEmpty else { return nil }
        }
        if !state.hosts.isEmpty {
            guard let daemonHost, valid(daemonHost) else { return nil }
            let matches = state.hosts.filter { SessionIdentity.same($0.hostId, daemonHost) }
            guard matches.count == 1, matches.first?.online == true else { return nil }
        }
        return Self([.mac], host: daemonHost)
    }

    static func session(_ task: TaskRecord, mode: RelayConnectionMode, state: PoolState, daemonHost: String?) -> Self? {
        guard let daemonHost, scoped(mode, state, daemonHost),
              let source = SessionSummaryRequest.Selection(task, host: daemonHost),
              let wrapper = source.sessionID, valid(wrapper) else { return nil }
        var targets: [Target] = [.session(wrapper)]
        if let id = task.accountId, valid(id) { targets.append(.harness(id)) }
        targets.append(.mac)
        return Self(targets, host: daemonHost, source: source)
    }

    static func mission(_ id: String, host: String, mode: RelayConnectionMode, state: PoolState, daemonHost: String?) -> Self? {
        guard let daemonHost, host.utf8.elementsEqual(daemonHost.utf8), valid(id), scoped(mode, state, daemonHost) else { return nil }
        return Self([.mission(id), .mac], host: daemonHost)
    }

    static func dispatch(_ pending: PendingDispatch, mode: RelayConnectionMode, state: PoolState, daemonHost: String?) -> Self? {
        guard pending.isFailed, pending.linkedTask == nil, pending.connection == mode.connectionKey else { return nil }
        if let host = pending.hostId {
            guard let daemonHost, host.utf8.elementsEqual(daemonHost.utf8), scoped(mode, state, daemonHost) else { return nil }
        }
        return installation(mode: mode, state: state, daemonHost: daemonHost)
    }

    /// The destination and session may have changed during review.
    func canOpen(_ target: Target, mode: RelayConnectionMode, state: PoolState, daemonHost: String?) -> Bool {
        guard targets.contains(target), let host, let daemonHost, host.elementsEqual(daemonHost.utf8),
              Self.scoped(mode, state, daemonHost), state.selectedHostId != nil || state.hosts.count <= 1 else { return false }
        guard let source else { return true }
        let matches = state.tasks.filter { task in
            task.id == source.taskID && (task.hostId == nil || SessionIdentity.same(task.hostId, daemonHost))
        }
        guard matches.count == 1, let task = matches.first else { return false }
        return SessionSummaryRequest.Selection(task, host: daemonHost) == source
    }

    private static func scoped(_ mode: RelayConnectionMode, _ state: PoolState, _ host: String) -> Bool {
        valid(host) && state.hasInitialSnapshot && !state.subscriptionRequired
            && installation(mode: mode, state: state, daemonHost: host) != nil
    }

    private static func valid(_ id: String) -> Bool {
        (1...512).contains(id.utf8.count) && !id.hasPrefix("-")
            && id.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.union(.whitespacesAndNewlines).contains($0) }
    }
}
