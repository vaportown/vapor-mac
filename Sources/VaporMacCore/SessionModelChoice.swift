// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
