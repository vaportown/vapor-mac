// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation

/// Stable user-facing choices. The selected host resolves these against its actual offers.
public enum SessionModelChoice: String, CaseIterable, Codable, Sendable {
    case auto, frontier, standard, light
    case fable, astra, carbon, opus, neon, sol, sonnet, terra, hydrogen

    public static let roots: [Self] = [.auto, .frontier, .standard, .light]

    public var label: String { rawValue.capitalized }

    public var children: [Self] {
        switch self {
        case .frontier: [.fable, .astra, .carbon]
        case .standard: [.opus, .neon, .sol]
        case .light: [.sonnet, .terra, .hydrogen]
        default: []
        }
    }

    public var provider: ProviderKind? {
        switch self {
        case .fable, .opus, .sonnet: .claude
        case .astra, .sol, .terra: .codex
        case .carbon, .neon, .hydrogen: .antigravity
        default: nil
        }
    }
}

/// The composer's preference belongs to this installation. A pending send takes a copy.
public struct SessionModelPreference: Codable, Equatable, Hashable, Sendable {
    public var choice: SessionModelChoice
    public var ultra: Bool

    public init(choice: SessionModelChoice = .auto, ultra: Bool = false) {
        self.choice = choice
        self.ultra = ultra
    }

    private static let deviceKey = "vapor.composer.model-preference.v1"

    public init(defaults: UserDefaults) {
        self = defaults.data(forKey: Self.deviceKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    public func save(in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.deviceKey) }
    }
}

extension SessionModelPreference {
    public var label: String { choice.label + (ultra ? " · Ultra" : "") }

    /// Named models and Ultra require capability discovery on the Mac that will launch the session.
    public var relayHostRequirement: String? {
        self == Self() ? nil : "Choose a computer or use Auto with Ultra off."
    }

    /// Use the old route only for an unpinned automatic choice. The new endpoint decides
    /// whether this particular host has a runner for a requested family or parallel mode.
    public func dispatchRoute(features: DaemonFeatures?) throws -> Self? {
        if features?.features.contains("dispatch-model-selection") == true { return self }
        guard self == Self() else {
            throw VaporClientError.httpError(statusCode: 422, message: "Update Vapor on this host to use the selected model or Ultra, or choose Auto with Ultra off.")
        }
        return nil
    }
}

/// What Send offered before the next relay refresh or model change. A refresh
/// can reorder rows or change load and last-seen times without changing a choice.
/// An automatic send, however, is for the exact set of eligible computers.
/// spec[impl compose.send.observed-revision]
public struct CompanionSendTarget: Hashable, Sendable {
    private struct Computer: Hashable, Sendable {
        let id: Data
        let name: Data
    }

    private struct Location: Hashable, Sendable {
        let computer: Data
        let path: Data
    }

    private let account: UUID
    private let visit: UUID
    private let host: Data?
    private let project: Data?
    private let model: SessionModelPreference
    private let computers: Set<Computer>
    private let locations: Set<Location>
    private let hasContext: Bool

    public var projectAvailable: Bool { project == nil || !locations.isEmpty }

    public init(account: UUID, visit: UUID, host: String?, project: String?,
                model: SessionModelPreference, hosts: [HostSummary], projects: [ProjectInfo], hasContext: Bool) {
        self.account = account
        self.visit = visit
        self.host = host.map { Data($0.utf8) }
        self.project = project.map { Data($0.utf8) }
        self.model = model
        self.hasContext = hasContext
        let online = Set<Computer>(hosts.compactMap { item in
            guard item.online, host == nil || SessionIdentity.same(host, item.hostId) else { return nil }
            return Computer(id: Data(item.hostId.utf8), name: Data(item.name.utf8))
        })
        computers = online
        // Two Macs can trade the same project name while both stay online.
        // Keep each observed path with its Mac, even when placement is Auto.
        if let project {
            let ids = Set(online.map(\.id))
            locations = Set(projects.compactMap { row in
                guard let host = row.hostId, SessionIdentity.same(row.name, project) else { return nil }
                let id = Data(host.utf8)
                guard ids.contains(id) else { return nil }
                return Location(computer: id, path: Data(row.path.utf8))
            })
        } else {
            locations = []
        }
    }
}
