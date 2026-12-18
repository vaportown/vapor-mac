// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// `GET /v2/meta` from vapord (contract C6, amended): the feature names the daemon serves and,
/// from daemons that publish them, its version, protocol range, a staged update waiting for
/// idle, and its live session and running job counts. Other fields of the document are ignored here.
public struct DaemonFeatures: Codable, Equatable, Sendable {
    public struct ProtocolRange: Codable, Equatable, Sendable {
        public let min: Int
        public let max: Int
        public init(min: Int, max: Int) { self.min = min; self.max = max }
    }

    public struct PendingUpdate: Codable, Equatable, Sendable {
        public let version: String
        public init(version: String) { self.version = version }
    }

    /// Absent from daemons that served `/v2/meta` before it carried versions.
    public let host: String?
    public let version: String?
    public let daemonProtocol: ProtocolRange?
    public let features: [String]
    public let updatePending: PendingUpdate?
    public let liveSessions: Int?
    /// Work vapord itself is doing (trigger runs, landings); it never restarts for an update
    /// while this is above zero either.
    public let runningJobs: Int?

    public init(version: String?, daemonProtocol: ProtocolRange? = ProtocolRange(min: 1, max: 1), features: [String],
                updatePending: PendingUpdate? = nil, liveSessions: Int? = nil, runningJobs: Int? = nil, host: String? = nil) {
        self.host = host
        self.version = version
        self.daemonProtocol = daemonProtocol
        self.features = features
        self.updatePending = updatePending
        self.liveSessions = liveSessions
        self.runningJobs = runningJobs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = try container.decodeIfPresent(String.self, forKey: .host)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        daemonProtocol = try container.decodeIfPresent(ProtocolRange.self, forKey: .daemonProtocol)
        // Each entry is `{ "name": ..., "levels": [...] }`; a bare name is read too.
        features = try container.decodeIfPresent([FeatureEntry].self, forKey: .features)?.map(\.name) ?? []
        updatePending = try container.decodeIfPresent(PendingUpdate.self, forKey: .updatePending)
        liveSessions = try container.decodeIfPresent(Int.self, forKey: .liveSessions)
        runningJobs = try container.decodeIfPresent(Int.self, forKey: .runningJobs)
    }

    enum CodingKeys: String, CodingKey { case host, version, daemonProtocol, features, updatePending, liveSessions, runningJobs }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(host, forKey: .host)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(daemonProtocol, forKey: .daemonProtocol)
        try container.encode(features.map { FeatureEntry(name: $0) }, forKey: .features)
        try container.encodeIfPresent(updatePending, forKey: .updatePending)
        try container.encodeIfPresent(liveSessions, forKey: .liveSessions)
        try container.encodeIfPresent(runningJobs, forKey: .runningJobs)
    }

    /// The daemon publishes its version here, so features it had before the list existed
    /// are implied.
    public var describesVersion: Bool { version != nil }

    private struct FeatureEntry: Codable {
        let name: String
        init(name: String) { self.name = name }
        init(from decoder: any Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                self.name = name
            } else {
                struct Object: Decodable { let name: String }
                self.name = try Object(from: decoder).name
            }
        }
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(name, forKey: .name)
        }
        enum Key: String, CodingKey { case name }
    }
}

/// Features the app gates on.
///
/// Features a daemon had before it published versions in `/v2/meta` (`legacy`) are present in
/// every daemon whose meta document carries a version, and are read from `/v1/health` for
/// older daemons. Features added later are present only when listed.
public enum DaemonFeature: String, CaseIterable, Sendable {
    case accountDiscovery = "account-discovery"
    case pairedFuel = "paired-fuel"
    case missions
    case dispatchLimitRecovery = "dispatch-limit-recovery"
    case busyDispatch = "busy-dispatch"

    public var isLegacy: Bool {
        switch self {
        case .accountDiscovery, .pairedFuel, .missions, .dispatchLimitRecovery, .busyDispatch: true
        }
    }
}

/// What the connected daemon can do, from its `/v2/meta` feature list, or from its
/// `/v1/health` version when it is too old to publish one.
///
/// spec[impl naming.compat.features]
public struct DaemonCapabilitySet: Equatable, Sendable {
    /// The daemon protocol versions this app speaks.
    public static let supportedProtocol = 1...1
    /// Features added after versioned `/v2/meta` that this app needs. A daemon that lists all of
    /// them and shares a protocol version needs no update.
    private static let turnCompletion = "history-turn-completion-v1"
    private static let fieldPassageFilter: Set<String> = ["local-forum-quotes-v1", "local-forum-quotes-origin-session-v1"]
    private static let reviewedSessions: Set<String> = ["sessions-list-read-v1", "view-subscriptions-v1"]
    package static let sessionInput = "local-session-input-v1"
    public static let automaticSummaries = "history-auto-summaries-v1"
    package static let summarySelection = "history-auto-summaries-v2"
    package static let routingReview = "routing-review-v1"
    public static let requiredFeatures = fieldPassageFilter.union(reviewedSessions)
        .union([turnCompletion, sessionInput, automaticSummaries, summarySelection, routingReview])

    private let managesDefaultHost: Bool
    public let healthVersion: String?
    public let features: DaemonFeatures?

    public init(healthVersion: String?, features: DaemonFeatures?, managesDefaultHost: Bool = true) {
        self.managesDefaultHost = managesDefaultHost
        self.healthVersion = healthVersion
        self.features = features
    }

    public var version: String? { features?.version ?? healthVersion }

    /// The meta document is new enough to decide on its own.
    private var current: DaemonFeatures? { features?.describesVersion == true ? features : nil }

    public func supports(_ feature: DaemonFeature) -> Bool {
        if features?.features.contains(feature.rawValue) == true { return true }
        if current != nil { return feature.isLegacy }
        let version = healthVersion
        switch feature {
        case .accountDiscovery: return LocalDaemonDiscovery.supportsAccountDiscovery(version) == true
        case .pairedFuel: return LocalDaemonDiscovery.legacyMeets(version, (0, 7, 2), stableOnly: true)
        case .missions: return LocalDaemonDiscovery.legacyMeets(version, (0, 7, 0))
        case .dispatchLimitRecovery: return LocalDaemonDiscovery.legacyMeets(version, (0, 7, 7))
        case .busyDispatch: return LocalDaemonDiscovery.legacyMeets(version, (0, 7, 8))
        }
    }

    /// A staged release waiting for the daemon's sessions to finish.
    public var pendingVersion: String? { current?.updatePending?.version }

    /// The daemon is missing something this app uses, and "Update vapord" helps.
    public var needsUpdate: Bool {
        guard managesDefaultHost else { return false }
        guard let features = current else { return LocalDaemonDiscovery.needsAccountDiscoveryUpdate(healthVersion) }
        if pendingVersion != nil { return false }
        if let range = features.daemonProtocol, !range.overlaps(Self.supportedProtocol) { return true }
        return LocalDaemonDiscovery.needsAccountDiscoveryUpdate(features.version)
            && !Self.requiredFeatures.isSubset(of: Set(features.features))
    }

    /// The line shown above the harness list, if any.
    public var updateMessage: String? {
        guard let features = current else {
            return managesDefaultHost ? LocalDaemonDiscovery.updateMessage(for: healthVersion) : nil
        }
        if let pending = pendingVersion {
            var busy: [String] = []
            if let sessions = features.liveSessions, sessions > 0 { busy.append(sessions == 1 ? "session" : "\(sessions) sessions") }
            if let jobs = features.runningJobs, jobs > 0 { busy.append(jobs == 1 ? "job" : "\(jobs) jobs") }
            guard !busy.isEmpty else { return "vapord \(pending) is installed and restarts shortly." }
            let finish = busy.count == 1 && busy[0].first?.isNumber != true ? "finishes" : "finish"
            return "vapord \(pending) is installed and restarts when its \(busy.joined(separator: " and ")) \(finish)."
        }
        guard managesDefaultHost else {
            if let range = features.daemonProtocol, !range.overlaps(Self.supportedProtocol) {
                return "This host uses a daemon protocol that this version of Vapor cannot read."
            }
            return nil
        }
        if needsUpdate {
            return "Update vapord to use every feature of this app. Finish active sessions and jobs, then stop your local host before updating."
        }
        let advertised = Set(features.features)
        if !Self.fieldPassageFilter.isSubset(of: advertised) {
            if !advertised.contains(Self.turnCompletion) {
                return "Turn-completion alerts and session filters for saved Field passages are unavailable on this host."
            }
            return "Session filters for saved Field passages are unavailable on this host."
        }
        if !advertised.contains(Self.turnCompletion) { return "Turn-completion alerts are unavailable on this host." }
        if !Self.reviewedSessions.isSubset(of: advertised) { return "Reviewed Sessions views are unavailable on this host." }
        if !advertised.contains(Self.sessionInput) { return "Session replies and queued messages are unavailable on this host." }
        if !advertised.contains(Self.automaticSummaries) { return "Automatic session summaries are unavailable on this host." }
        if !advertised.contains(Self.summarySelection) { return "Summary model selection is unavailable on this host." }
        if !advertised.contains(Self.routingReview) { return "Routing review is unavailable on this host." }
        return nil
    }
}

extension DaemonFeatures.ProtocolRange {
    func overlaps(_ range: ClosedRange<Int>) -> Bool {
        min <= max && min <= range.upperBound && max >= range.lowerBound
    }
}
