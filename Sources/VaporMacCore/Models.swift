// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Build and distribution metadata for Vapor for macOS.
public enum VaporMacVersion {
    public static let current = "0.14.100"
    public static let buildNumber = "143"
    public static let sparklePublicKey = "q3Sn8WkrC5wZWxnaTYiCt/EMw2ioJXjHJ+vm21jgf2Q="
}

/// Response payload for `GET /v1/health`.
public struct HealthResponse: Codable, Equatable, Hashable, Sendable {
    public let status: String
    public let version: String

    public init(status: String, version: String) {
        self.status = status
        self.version = version
    }
}

/// Supported AI coding agent providers, with forward-compatible decoding for unknown values.
public enum ProviderKind: Equatable, Hashable, Sendable {
    case codex
    case claude
    case antigravity
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        case .unknown(let value): return value
        }
    }

    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .unknown(let value): return value.capitalized
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "claude": self = .claude
        case "codex": self = .codex
        case "antigravity": self = .antigravity
        default: self = .unknown(rawValue)
        }
    }
}

extension ProviderKind: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Six-segment perceptual provider color space:
/// 3 active segments (`claude`, `codex`, `antigravity`) + 3 reserved segments for future providers,
/// kept strictly orthogonal to semantic status colors (`ok` emerald, `warn` amber, `err` crimson).
public enum ProviderPaletteSlot: Int, CaseIterable, Equatable, Hashable, Sendable {
    case slot1Claude = 1
    case slot2Codex = 2
    case slot3Antigravity = 3
    case slot4ReservedA = 4
    case slot5ReservedB = 5
    case slot6ReservedC = 6

    public var isReservedFutureSlot: Bool {
        rawValue >= 4
    }

    public static func slot(for provider: ProviderKind) -> ProviderPaletteSlot {
        switch provider {
        case .claude:
            return .slot1Claude
        case .codex:
            return .slot2Codex
        case .antigravity:
            return .slot3Antigravity
        case .unknown(let raw):
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch key {
            case "gemini", "grok", "xai", "qwen":
                return .slot4ReservedA
            case "kimi", "cursor", "mistral":
                return .slot5ReservedB
            case "deepseek", "opencode", "ollama":
                return .slot6ReservedC
            default:
                let reserved: [ProviderPaletteSlot] = [.slot4ReservedA, .slot5ReservedB, .slot6ReservedC]
                var hash: UInt32 = 2_166_136_261
                for byte in key.utf8 {
                    hash ^= UInt32(byte)
                    hash &*= 16_777_619
                }
                return reserved[Int(hash % UInt32(reserved.count))]
            }
        }
    }
}

/// Logical model tier used for fallback decisions, with forward-compatible decoding.
public enum ModelTier: Equatable, Hashable, Sendable {
    case standard
    case unknown(String)
    case frontier
    case hydrogen

    public var rawValue: String {
        switch self {
        case .frontier: return "frontier"
        case .standard: return "standard"
        case .hydrogen: return "hydrogen"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "frontier": self = .frontier
        case "standard": self = .standard
        case "hydrogen": self = .hydrogen
        default: self = .unknown(rawValue)
        }
    }
}

extension ModelTier: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Current operational readiness of an account in the pool (externally tagged serde enum).
public enum AccountReadiness: Equatable, Hashable, Sendable {
    case ready
    case signedOut
    case limited(resetsAtSecs: UInt64?, reason: String)
    case held(reason: String)
    case unknown(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isLimited: Bool {
        if case .limited = self { return true }
        return false
    }

    public var isHeld: Bool {
        switch self {
        case .held:
            return true
        case .limited(_, let reason):
            return reason.hasPrefix("Held until ")
        default:
            return false
        }
    }

    public var isSignedOut: Bool {
        if case .signedOut = self { return true }
        return false
    }

    public var needsAttention: Bool {
        switch self {
        case .limited, .signedOut:
            return true
        case .ready, .held, .unknown:
            return false
        }
    }

    public var displayLabel: String {
        switch self {
        case .ready: return "Ready"
        case .signedOut: return "Signed Out"
        case .limited: return "Limited"
        case .held: return "Held"
        case .unknown(let tag): return tag.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

extension AccountReadiness: Codable {
    private struct DynamicCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            return nil
        }
    }

    private struct LimitedPayload: Codable {
        let resetsAtSecs: UInt64?
        let reason: String

        enum CodingKeys: String, CodingKey {
            case resetsAtSecs = "resets_at_secs"
            case reason
        }
    }

    private struct HeldPayload: Codable {
        let reason: String
    }

    public init(from decoder: any Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let tag = try? single.decode(String.self) {
            switch tag {
            case "ready":
                self = .ready
            case "signed_out":
                self = .signedOut
            default:
                self = .unknown(tag)
            }
            return
        }

        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        guard let firstKey = container.allKeys.first else {
            self = .unknown("empty")
            return
        }

        switch firstKey.stringValue {
        case "limited":
            let payload = try container.decode(LimitedPayload.self, forKey: firstKey)
            self = .limited(resetsAtSecs: payload.resetsAtSecs, reason: payload.reason)
        case "held":
            let payload = try container.decode(HeldPayload.self, forKey: firstKey)
            self = .held(reason: payload.reason)
        default:
            self = .unknown(firstKey.stringValue)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .ready:
            var container = encoder.singleValueContainer()
            try container.encode("ready")
        case .signedOut:
            var container = encoder.singleValueContainer()
            try container.encode("signed_out")
        case .limited(let resetsAtSecs, let reason):
            var container = encoder.container(keyedBy: DynamicCodingKey.self)
            let key = DynamicCodingKey(stringValue: "limited")!
            try container.encode(LimitedPayload(resetsAtSecs: resetsAtSecs, reason: reason), forKey: key)
        case .held(let reason):
            var container = encoder.container(keyedBy: DynamicCodingKey.self)
            let key = DynamicCodingKey(stringValue: "held")!
            try container.encode(HeldPayload(reason: reason), forKey: key)
        case .unknown(let tag):
            var container = encoder.singleValueContainer()
            try container.encode(tag)
        }
    }
}

/// Usage reading for a single rolling quota window (e.g., 5-hour or 7-day).
public struct QuotaWindow: Codable, Equatable, Hashable, Sendable {
    /// Usage in basis points (`0...10_000`, where `10_000` = `100.00%`).
    public let used: UInt16
    /// Unix epoch seconds when this window resets, if known.
    public let resetsAtSecs: UInt64?
    /// Window length in seconds (e.g., `18_000` for 5h, `604_800` for 7d).
    public let windowSecs: UInt64

    /// Usage percentage (`0.0...100.0`).
    public var percentUsed: Double {
        Double(used) / 100.0
    }

    public var clampedFractionUsed: Double {
        min(1.0, max(0.0, Double(used) / 10_000.0))
    }

    enum CodingKeys: String, CodingKey {
        case used
        case resetsAtSecs = "resets_at_secs"
        case windowSecs = "window_secs"
    }

    public init(used: UInt16, resetsAtSecs: UInt64?, windowSecs: UInt64) {
        self.used = used
        self.resetsAtSecs = resetsAtSecs
        self.windowSecs = windowSecs
    }
}

/// Named quota pool (used especially by Antigravity model groups).
public struct QuotaGroup: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let models: [String]
    public let fiveHour: QuotaWindow?
    public let weekly: QuotaWindow?

    enum CodingKeys: String, CodingKey {
        case name
        case models
        case fiveHour = "five_hour"
        case weekly
    }

    public init(name: String, models: [String], fiveHour: QuotaWindow?, weekly: QuotaWindow?) {
        self.name = name
        self.models = models
        self.fiveHour = fiveHour
        self.weekly = weekly
    }
}

/// Point-in-time usage observation for an account.
public struct UsageSnapshot: Codable, Equatable, Hashable, Sendable {
    public let observedAtSecs: UInt64
    public let fiveHour: QuotaWindow?
    public let weekly: QuotaWindow?
    public let groups: [QuotaGroup]
    public let earnedResetAvailable: Bool

    enum CodingKeys: String, CodingKey {
        case observedAtSecs = "observed_at_secs"
        case fiveHour = "five_hour"
        case weekly
        case groups
        case earnedResetAvailable = "earned_reset_available"
    }

    public init(
        observedAtSecs: UInt64,
        fiveHour: QuotaWindow? = nil,
        weekly: QuotaWindow? = nil,
        groups: [QuotaGroup] = [],
        earnedResetAvailable: Bool = false
    ) {
        self.observedAtSecs = observedAtSecs
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.groups = groups
        self.earnedResetAvailable = earnedResetAvailable
    }
}

/// Lifecycle state of one enrolled harness sharing a host-exclusive login slot (e.g. Antigravity).
public enum ExclusiveSlotState: String, Codable, Equatable, Hashable, Sendable {
    case active
    case parked
    case switching
}

/// Metadata stored in `AccountRecord.facets["vapor-exclusive-slot"]`.
public struct ExclusiveSlotMeta: Codable, Equatable, Hashable, Sendable {
    public static let facetKey = "vapor-exclusive-slot"

    public var state: ExclusiveSlotState
    public var email: String?
    public var browserProfile: String?
    public var lastActiveAtSecs: UInt64?
    public var lastSwitchError: String?

    enum CodingKeys: String, CodingKey {
        case state
        case email
        case browserProfile = "browser_profile"
        case lastActiveAtSecs = "last_active_at_secs"
        case lastSwitchError = "last_switch_error"
    }

    public init(
        state: ExclusiveSlotState,
        email: String? = nil,
        browserProfile: String? = nil,
        lastActiveAtSecs: UInt64? = nil,
        lastSwitchError: String? = nil
    ) {
        self.state = state
        self.email = email
        self.browserProfile = browserProfile
        self.lastActiveAtSecs = lastActiveAtSecs
        self.lastSwitchError = lastSwitchError
    }
}

/// Response from `POST /v1/accounts/{id}/activate`.
public struct SwitchSlotResponse: Codable, Equatable, Hashable, Sendable {
    public let accountId: String
    public let provider: ProviderKind
    public let switched: Bool
    public let previousAccountId: String?
    public let email: String?
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case accountId = "account_id"
        case provider
        case switched
        case previousAccountId = "previous_account_id"
        case email
        case reason
    }
}

/// Response from `POST /v1/accounts/{id}/renew-sign-in`.
public struct RenewSignInResponse: Codable, Equatable, Hashable, Sendable {
    public let accountId: String
    public let renewed: Bool
    public let expiresAtSecs: UInt64?
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case accountId = "account_id"
        case renewed
        case expiresAtSecs = "expires_at_secs"
        case reason
    }
}

/// Enrolled account metadata stored in `vapord`.
public struct AccountRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let provider: ProviderKind
    public let pinnedHost: String?
    public var hostId: String?
    public var hostIdentity: String { SessionIdentity.key(host: hostId ?? pinnedHost ?? "", id: id) }

    func matches(account: String, on host: String?) -> Bool {
        SessionIdentity.same(id, account) && (host == nil || SessionIdentity.same(hostId ?? pinnedHost, host))
    }
    public let configDir: String?
    public var readiness: AccountReadiness
    public var usage: UsageSnapshot?
    public var activeSessions: UInt32
    public var activeFrontierSessions: UInt32
    public let supportsImages: Bool
    /// Open entity facets bag (`Map<Namespace, JSONValue>`) holding slot, login, and plugin metadata.
    /// Omitted on the wire when empty so v1 golden fixtures remain byte-for-byte compatible.
    public var facets: [String: JSONValue]

    public var exclusiveSlot: ExclusiveSlotMeta? {
        guard let raw = facets[ExclusiveSlotMeta.facetKey],
              let data = try? JSONEncoder().encode(raw) else { return nil }
        return try? JSONDecoder().decode(ExclusiveSlotMeta.self, from: data)
    }

    public func withExclusiveSlot(_ meta: ExclusiveSlotMeta) -> AccountRecord {
        var copy = self
        if let data = try? JSONEncoder().encode(meta),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
            copy.facets[ExclusiveSlotMeta.facetKey] = value
        }
        return copy
    }

    public var claudeLoginExpiresAtSecs: UInt64? {
        guard let value = facets["vapor-claude-login"]?["expires_at_secs"] else { return nil }
        switch value {
        case .int(let n): return UInt64(exactly: n)
        case .double(let n): return UInt64(exactly: n)
        default: return nil
        }
    }

    public func needsClaudeRenewal(at now: UInt64) -> Bool {
        guard provider == .claude else { return false }
        guard let expiry = claudeLoginExpiresAtSecs else { return readiness == .signedOut }
        return readiness == .signedOut || expiry <= now || expiry - now <= 7 * 86_400
    }

    public var nativeLoginEmail: String? {
        guard let raw = facets["vapor-native-login"]?["email"]?.stringValue else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case provider
        case pinnedHost = "pinned_host"
        case hostId = "host_id"
        case configDir = "config_dir"
        case readiness
        case usage
        case activeSessions = "active_sessions"
        case activeFrontierSessions = "active_frontier_sessions"
        case supportsImages = "supports_images"
        case facets
    }

    public init(
        id: String,
        label: String,
        provider: ProviderKind,
        pinnedHost: String? = nil,
        hostId: String? = nil,
        configDir: String? = nil,
        readiness: AccountReadiness,
        usage: UsageSnapshot? = nil,
        activeSessions: UInt32 = 0,
        activeFrontierSessions: UInt32 = 0,
        supportsImages: Bool = true,
        facets: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.label = label
        self.provider = provider
        self.pinnedHost = pinnedHost
        self.hostId = hostId
        self.configDir = configDir
        self.readiness = readiness
        self.usage = usage
        self.activeSessions = activeSessions
        self.activeFrontierSessions = activeFrontierSessions
        self.supportsImages = supportsImages
        self.facets = facets
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        label = try container.decode(String.self, forKey: .label)
        provider = try container.decode(ProviderKind.self, forKey: .provider)
        pinnedHost = try container.decodeIfPresent(String.self, forKey: .pinnedHost)
        hostId = try container.decodeIfPresent(String.self, forKey: .hostId)
        configDir = try container.decodeIfPresent(String.self, forKey: .configDir)
        readiness = try container.decode(AccountReadiness.self, forKey: .readiness)
        usage = try container.decodeIfPresent(UsageSnapshot.self, forKey: .usage)
        activeSessions = try container.decode(UInt32.self, forKey: .activeSessions)
        activeFrontierSessions = try container.decode(UInt32.self, forKey: .activeFrontierSessions)
        supportsImages = try container.decode(Bool.self, forKey: .supportsImages)
        facets = (try? container.decodeIfPresent([String: JSONValue].self, forKey: .facets)) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(label, forKey: .label)
        try container.encode(provider, forKey: .provider)
        try container.encodeIfPresent(pinnedHost, forKey: .pinnedHost)
        try container.encodeIfPresent(hostId, forKey: .hostId)
        try container.encodeIfPresent(configDir, forKey: .configDir)
        try container.encode(readiness, forKey: .readiness)
        try container.encodeIfPresent(usage, forKey: .usage)
        try container.encode(activeSessions, forKey: .activeSessions)
        try container.encode(activeFrontierSessions, forKey: .activeFrontierSessions)
        try container.encode(supportsImages, forKey: .supportsImages)
        if !facets.isEmpty {
            try container.encode(facets, forKey: .facets)
        }
    }
}

/// Active lease binding a session on a host to a pooled account.
public struct Lease: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let token: UInt64
    public let sessionId: String
    public let hostId: String
    public let accountId: String
    public let provider: ProviderKind
    public let tier: ModelTier
    public let acquiredAtSecs: UInt64
    public let expiresAtSecs: UInt64

    public var id: UInt64 { token }

    enum CodingKeys: String, CodingKey {
        case token
        case sessionId = "session_id"
        case hostId = "host_id"
        case accountId = "account_id"
        case provider
        case tier
        case acquiredAtSecs = "acquired_at_secs"
        case expiresAtSecs = "expires_at_secs"
    }

    public init(
        token: UInt64,
        sessionId: String,
        hostId: String,
        accountId: String,
        provider: ProviderKind,
        tier: ModelTier,
        acquiredAtSecs: UInt64,
        expiresAtSecs: UInt64
    ) {
        self.token = token
        self.sessionId = sessionId
        self.hostId = hostId
        self.accountId = accountId
        self.provider = provider
        self.tier = tier
        self.acquiredAtSecs = acquiredAtSecs
        self.expiresAtSecs = expiresAtSecs
    }
}

/// Pool snapshot returned by `vapord` over HTTP/UDS or pushed over WebSocket.
public struct PoolSnapshot: Codable, Equatable, Hashable, Sendable {
    public let generatedAtSecs: UInt64
    public let accounts: [AccountRecord]
    public let leases: [Lease]
    public let metadata: [String: String]

    enum CodingKeys: String, CodingKey {
        case generatedAtSecs = "generated_at_secs"
        case accounts
        case leases
        case metadata
    }

    public init(
        generatedAtSecs: UInt64,
        accounts: [AccountRecord] = [],
        leases: [Lease] = [],
        metadata: [String: String] = [:]
    ) {
        self.generatedAtSecs = generatedAtSecs
        self.accounts = accounts
        self.leases = leases
        self.metadata = metadata
    }
}

/// Durable receipt emitted once an in-place swap commits.
public struct HandoffReceipt: Codable, Equatable, Hashable, Sendable {
    public let sessionId: String
    public let swapEpoch: UInt64
    public let fromAccount: String
    public let toAccount: String
    public let toProvider: ProviderKind
    public let committedAtSecs: UInt64
    /// Why the session switched, such as the usage limit the client reported. Older
    /// daemons omit it.
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case swapEpoch = "swap_epoch"
        case fromAccount = "from_account"
        case toAccount = "to_account"
        case toProvider = "to_provider"
        case committedAtSecs = "committed_at_secs"
        case reason
    }

    public init(
        sessionId: String,
        swapEpoch: UInt64,
        fromAccount: String,
        toAccount: String,
        toProvider: ProviderKind,
        committedAtSecs: UInt64,
        reason: String? = nil
    ) {
        self.sessionId = sessionId
        self.swapEpoch = swapEpoch
        self.fromAccount = fromAccount
        self.toAccount = toAccount
        self.toProvider = toProvider
        self.committedAtSecs = committedAtSecs
        self.reason = reason
    }
}

/// A native session another login started, which Vapor had Claude Code copy to the login
/// of the harness the session moved to. Newer daemons only; older ones never send it.
public struct NativeSessionCopy: Codable, Equatable, Hashable, Sendable {
    /// What became of the copy.
    public enum Outcome: Equatable, Hashable, Sendable {
        /// The session continues on the copy.
        case continued
        /// The switch passed over the harness and Vapor removed the copy it had made.
        case removed
        /// The copy stays where it was made, and the session does not continue on it.
        case kept
        /// The session Vapor placed on a harness for a launch to resume stays there:
        /// Vapor could not show it was unchanged and still copied elsewhere.
        case placementKept
        case unknown(String)
    }

    public let sessionId: String
    public let accountId: String
    public let provider: ProviderKind
    public let fromId: String
    public let toId: String?
    public let copiedAtSecs: UInt64
    public let outcome: Outcome

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case accountId = "account_id"
        case provider
        case fromId = "from_id"
        case toId = "to_id"
        case copiedAtSecs = "copied_at_secs"
        case outcome
    }

    public init(
        sessionId: String,
        accountId: String,
        provider: ProviderKind,
        fromId: String,
        toId: String?,
        copiedAtSecs: UInt64,
        outcome: Outcome
    ) {
        self.sessionId = sessionId
        self.accountId = accountId
        self.provider = provider
        self.fromId = fromId
        self.toId = toId
        self.copiedAtSecs = copiedAtSecs
        self.outcome = outcome
    }
}

extension NativeSessionCopy.Outcome: Codable {
    public var rawValue: String {
        switch self {
        case .continued: return "continued"
        case .removed: return "removed"
        case .kept: return "kept"
        case .placementKept: return "placement_kept"
        case .unknown(let value): return value
        }
    }

    public init(from decoder: any Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "continued": self = .continued
        case "removed": self = .removed
        case "kept": self = .kept
        case "placement_kept": self = .placementKept
        case let other: self = .unknown(other)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension NativeSessionCopy {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        accountId = try container.decode(String.self, forKey: .accountId)
        provider = try container.decode(ProviderKind.self, forKey: .provider)
        fromId = try container.decode(String.self, forKey: .fromId)
        toId = try container.decodeIfPresent(String.self, forKey: .toId)
        copiedAtSecs = try container.decode(UInt64.self, forKey: .copiedAtSecs)
        outcome = try container.decodeIfPresent(Outcome.self, forKey: .outcome) ?? .continued
    }
}

/// Who asks for an earned reset claim. The daemon treats a claim as unattended unless it is
/// marked as a person's, and refuses an unattended one when a reset was already redeemed for
/// the account's current limit window.
public enum ClaimResetRequester: Sendable, Equatable {
    /// A person pressed Claim Reset (or its Retry).
    case person
    /// Nobody asked: an automatic caller.
    case unattended
}

/// Response returned by `POST /v1/accounts/{id}/claim-reset`.
public struct ClaimResetResponse: Codable, Equatable, Hashable, Sendable {
    public let accountId: String
    public let provider: ProviderKind
    public let status: String
    public let reason: String?
    public let claimUrl: String?
    public let source: String

    enum CodingKeys: String, CodingKey {
        case accountId = "account_id"
        case provider
        case status
        case reason
        case claimUrl = "claim_url"
        case source
    }

    public init(
        accountId: String,
        provider: ProviderKind,
        status: String,
        reason: String?,
        claimUrl: String?,
        source: String
    ) {
        self.accountId = accountId
        self.provider = provider
        self.status = status
        self.reason = reason
        self.claimUrl = claimUrl
        self.source = source
    }
}

/// Response payload for `POST /v1/accounts/import`.
public struct ImportAccountsResponse: Codable, Equatable, Hashable, Sendable {
    public let imported: [AccountRecord]
    public let skipped: [String]
    public let inventory: [AccountInventoryEntry]?

    public init(imported: [AccountRecord], skipped: [String], inventory: [AccountInventoryEntry]? = nil) {
        self.imported = imported
        self.skipped = skipped
        self.inventory = inventory
    }
}

/// Response payload for `DELETE /v1/accounts/{id}`.
public struct DeleteAccountResponse: Codable, Equatable, Hashable, Sendable {
    public let removed: Bool
    public let revokedLeases: UInt32

    enum CodingKeys: String, CodingKey {
        case removed
        case revokedLeases = "revoked_leases"
    }

    public init(removed: Bool, revokedLeases: UInt32) {
        self.removed = removed
        self.revokedLeases = revokedLeases
    }
}

/// Error payload returned with `409 Conflict` from `DELETE /v1/accounts/{id}`.
public struct DeleteAccountConflict: Codable, Equatable, Hashable, Sendable {
    public let error: String
    public let activeSessions: UInt32

    enum CodingKeys: String, CodingKey {
        case error
        case activeSessions = "active_sessions"
    }

    public init(error: String, activeSessions: UInt32) {
        self.error = error
        self.activeSessions = activeSessions
    }
}

/// Request payload for `POST /v1/accounts/{id}/hold`.
public struct HoldAccountRequest: Codable, Equatable, Hashable, Sendable {
    public let reason: String?

    public init(reason: String? = nil) {
        self.reason = reason
    }
}

/// Lifecycle state of a dispatched Rex task, with forward-compatible decoding.
public enum TaskState: Equatable, Hashable, Sendable {
    case exited
    case idle
    case launching
    case failed
    case unknown(String)
    case waiting
    case working

    public var rawValue: String {
        switch self {
        case .launching: return "launching"
        case .working: return "working"
        case .waiting: return "waiting"
        case .idle: return "idle"
        case .exited: return "exited"
        case .failed: return "failed"
        case .unknown(let value): return value
        }
    }

    public var isActive: Bool {
        switch self {
        case .launching, .working, .waiting, .idle:
            return true
        case .exited, .failed, .unknown:
            return false
        }
    }

    public var displayLabel: String {
        switch self {
        case .launching: return "Launching"
        case .working: return "Working"
        case .waiting: return "Waiting"
        case .idle: return "Idle"
        case .exited: return "Exited"
        case .failed: return "Failed"
        case .unknown(let value): return value.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "launching": self = .launching
        case "working": self = .working
        case "waiting": self = .waiting
        case "idle": self = .idle
        case "exited": self = .exited
        case "failed": self = .failed
        default: self = .unknown(rawValue)
        }
    }
}

extension TaskState: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Dispatched task tracked by `vapord` and linked to a Rex session/window/block.
/// Why a task is stopped until a person acts.
public enum AttentionKind: Equatable, Hashable, Sendable {
    case permission
    case question
    case auth
    case limit
    case error
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .permission: return "permission"
        case .question: return "question"
        case .auth: return "auth"
        case .limit: return "limit"
        case .error: return "error"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "permission": self = .permission
        case "question": self = .question
        case "auth": self = .auth
        case "limit": self = .limit
        case "error": self = .error
        default: self = .unknown(rawValue)
        }
    }

    /// Short word shown before the request, e.g. "Permission".
    public var label: String {
        switch self {
        case .permission: return "Permission"
        case .question: return "Question"
        case .auth: return "Sign-in"
        case .limit: return "Limit"
        case .error: return "Error"
        case .unknown: return "Needs you"
        }
    }
}

extension AttentionKind: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A request that stops a task until a person answers it. Present only while it stands.
public struct TaskAttention: Codable, Equatable, Hashable, Sendable {
    public let kind: AttentionKind
    public let message: String
    public let sinceSecs: UInt64

    enum CodingKeys: String, CodingKey {
        case kind
        case message
        case sinceSecs = "since_secs"
    }

    public init(kind: AttentionKind, message: String, sinceSecs: UInt64) {
        self.kind = kind
        self.message = message
        self.sinceSecs = sinceSecs
    }
}

/// Where a pull request handed to `vapor land` stands. Values this build does not know are
/// kept as `unknown` so a newer daemon never breaks decoding.
public enum LandingPhase: Equatable, Hashable, Sendable {
    /// vapord is watching the checks.
    case checking
    /// A check failed on the current head commit.
    case failed
    /// The merge is queued.
    case merging
    case merged
    /// Merged while checks the merge did not wait for are running.
    case advisory
    /// Closed unmerged, cancelled, or given up on.
    case abandoned
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .checking: return "checking"
        case .failed: return "failed"
        case .merging: return "merging"
        case .merged: return "merged"
        case .advisory: return "advisory"
        case .abandoned: return "abandoned"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "checking": self = .checking
        case "failed": self = .failed
        case "merging": self = .merging
        case "merged": self = .merged
        case "advisory": self = .advisory
        case "abandoned": self = .abandoned
        default: self = .unknown(rawValue)
        }
    }

    /// The pull request is on its way to merging, so its session is listed as working even
    /// while the agent sits at an empty prompt.
    public var holdsWorking: Bool {
        switch self {
        case .checking, .failed, .merging: return true
        case .merged, .advisory, .abandoned, .unknown: return false
        }
    }
}

/// The pull request a session handed to vapord to land (`facets["vapor.landing"]`).
public struct TaskLanding: Equatable, Hashable, Sendable {
    public static let facetKey = "vapor.landing"

    public let repo: String
    public let pr: Int
    public let url: String
    public let phase: LandingPhase
    public let checksPassed: Int
    public let checksTotal: Int
    public let detail: String
    /// `false` for `vapor land --no-merge`: vapord watches the checks and queues no merge.
    public let merge: Bool

    /// The reason vapord gives once the forge refused the merge three times.
    public static let mergeRefusedDetail = "the merge could not be queued"

    /// A check failed or the forge refused the merge, so the landing goes no further
    /// until a commit is pushed or someone merges it.
    public var isStuck: Bool {
        switch phase {
        case .failed: return true
        case .checking: return detail.trimmingCharacters(in: .whitespacesAndNewlines) == Self.mergeRefusedDetail
        case .merging, .merged, .advisory, .abandoned, .unknown: return false
        }
    }

    public init(
        repo: String = "",
        pr: Int,
        url: String = "",
        phase: LandingPhase,
        checksPassed: Int = 0,
        checksTotal: Int = 0,
        detail: String = "",
        merge: Bool = true
    ) {
        self.repo = repo
        self.pr = pr
        self.url = url
        self.phase = phase
        self.checksPassed = checksPassed
        self.checksTotal = checksTotal
        self.detail = detail
        self.merge = merge
    }

    /// Reads the facet. `nil` unless it names a pull request and a phase; the other fields
    /// fall back to empty so a partial facet still shows, and a facet without `merge` is
    /// one vapord merges.
    public init?(facet: JSONValue) {
        guard let number = facet["pr"]?.intValue, number > 0, let pr = Int(exactly: number),
              let phase = facet["phase"]?.stringValue, !phase.isEmpty else { return nil }
        func count(_ key: String) -> Int {
            facet[key]?.intValue.flatMap { Int(exactly: $0) }.map { max(0, $0) } ?? 0
        }
        self.init(
            repo: facet["repo"]?.stringValue ?? "",
            pr: pr,
            url: facet["url"]?.stringValue ?? "",
            phase: LandingPhase(rawValue: phase),
            checksPassed: count("checks_passed"),
            checksTotal: count("checks_total"),
            detail: facet["detail"]?.stringValue ?? "",
            merge: facet["merge"]?.boolValue ?? true
        )
    }
}

extension TaskRecord {
    /// The pull request vapord is landing for this session, when there is one.
    public var landing: TaskLanding? {
        facets[TaskLanding.facetKey].flatMap(TaskLanding.init(facet:))
    }

    /// The session's pull request is being landed, so it is listed as working.
    public var holdsWorking: Bool {
        landing?.phase.holdsWorking ?? false
    }
}

/// How a task came to be tracked.
public enum TaskOrigin: Equatable, Hashable, Sendable {
    /// Dispatched from Vapor; `vapord` opened its terminal.
    case dispatch
    /// A session someone started with `vapor <provider>` in their own terminal.
    case terminal
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .dispatch: return "dispatch"
        case .terminal: return "terminal"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "dispatch": self = .dispatch
        case "terminal": self = .terminal
        default: self = .unknown(rawValue)
        }
    }
}

extension TaskOrigin: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Relay identifiers are opaque UTF-8. Swift strings can compare equal despite
/// different bytes, and either part of a row key may contain a colon.
/// spec[impl sync.compat.released-apps+2]
public enum SessionIdentity {
    /// A live update checks the prompts and titles of the visible rows. Most
    /// share storage with the previous frame. Compare other spellings byte for byte.
    public static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (var a?, var b?):
            // AppKit can supply UTF-16 storage. Forcing a UTF-8 buffer would
            // copy both strings even to reject a first-letter change.
            if !a.isContiguousUTF8 || !b.isContiguousUTF8 {
                guard a.utf16.count == b.utf16.count else { return false }
                if let (prefix, _) = foundationUTF16Edges(a, b, prefixOnly: true) { return prefix == a.utf16.count }
                return a.utf16.elementsEqual(b.utf16)
            }
            return a.withUTF8 { left in
                b.withUTF8 { right in
                    guard left.count == right.count else { return false }
                    guard let x = left.baseAddress, let y = right.baseAddress else { return left.isEmpty }
                    return x == y || memcmp(x, y, left.count) == 0
                }
            }
        case (nil, nil): return true
        default: return false
        }
    }

    /// Swift repairs isolated surrogates. At a raw mismatch, check the
    /// mismatched unit and its matched neighbor through Swift's UTF-16 view.
    static func foundationUTF16Edges(_ a: String, _ b: String, prefixOnly: Bool = false) -> (Int, Int)? {
    #if canImport(ObjectiveC) && canImport(CoreFoundation)
        guard !a.isContiguousUTF8, !b.isContiguousUTF8 else { return nil }
        let x = a as NSString, y = b as NSString
        return withExtendedLifetime((x, y)) {
            let u = a.utf16, v = b.utf16
            let m = u.count, n = v.count, count = min(m, n)
            guard x.length == m, y.length == n else { return nil }
            if x === y { return (m, m) }
            func match(_ i: Int, _ j: Int) -> Bool {
                u[u.index(u.startIndex, offsetBy: i)] == v[v.index(v.startIndex, offsetBy: j)]
            }
            var left = 0, right = 0
            if let p = CFStringGetCharactersPtr(x), let q = CFStringGetCharactersPtr(y) {
                if p == q, m == n { return (m, m) }
                while left < count, p[left] == q[left] { left += 1 }
                if !prefixOnly {
                    while right < count, p[m - right - 1] == q[n - right - 1] { right += 1 }
                }
            } else {
                left = matchingUnits(x, y, fromEnd: false)
                if !prefixOnly { right = matchingUnits(x, y, fromEnd: true) }
            }
            guard left == 0 || match(left - 1, left - 1),
                  left == count || !match(left, left) else { return nil }
            if prefixOnly { return (left, 0) }
            guard right == 0 || match(m - right, n - right),
                  right == count || !match(m - right - 1, n - right - 1) else { return nil }
            return (left, right)
        }
    #else
        return nil
    #endif
    }

    #if canImport(ObjectiveC) && canImport(CoreFoundation)
    /// AppKit can store a long draft in pieces. Read bounded ranges so
    /// each comparison avoids a call into Foundation for every code unit.
    private static func matchingUnits(_ x: NSString, _ y: NSString, fromEnd: Bool) -> Int {
        let m = x.length, n = y.length, count = min(m, n)
        let block = 512
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: block * 2) { buffer in
            let p = buffer.baseAddress!, q = p + block
            var matched = 0
            while matched < count {
                let length = min(block, count - matched)
                let end = matched + length
                x.getCharacters(p, range: NSRange(location: fromEnd ? m - end : matched, length: length))
                y.getCharacters(q, range: NSRange(location: fromEnd ? n - end : matched, length: length))
                if memcmp(p, q, length * MemoryLayout<UInt16>.stride) != 0 {
                    for offset in 0..<length {
                        let i = fromEnd ? length - 1 - offset : offset
                        if p[i] != q[i] { return matched + offset }
                    }
                }
                matched = end
            }
            return matched
        }
    }
    #endif

    /// Keep ordinary keys, including local IDs, stable. Reserve % for encoded
    /// components. Base64 contains neither the prefix nor the separator.
    public static func component(_ value: String) -> String {
        var text = value
        return text.withUTF8 { bytes in
            for byte in bytes where byte >= 128 || byte == 37 || byte == 58 {
                return "%" + Data(bytes).base64EncodedString()
            }
            return value
        }
    }

    static func key(host: String?, id: String) -> String {
        guard let host else { return component(id) }
        return component(host) + ":" + component(id)
    }
}

// spec[ref sync.compat.released-apps+2]
public struct TaskRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Task IDs are only unique per Mac (`task-<secs>-<counter>`); with Cloud Relay the
    /// same ID can arrive from two Macs. Lists, updates and notifications key on this.
    public var hostIdentity: String { SessionIdentity.key(host: hostId, id: id) }
    var legacyHostIdentity: String { hostId.map { "\($0):\(id)" } ?? id }

    public let id: String
    public let prompt: String
    public let title: String
    public let provider: ProviderKind
    public let cwd: String
    public let project: String
    public let rexSession: String
    public let rexWindow: String?
    public let rexBlock: String?
    public let accountId: String?
    public let sessionId: String?
    public let pid: UInt32?
    public let state: TaskState
    public let headline: String
    public let createdAtSecs: UInt64
    public let updatedAtSecs: UInt64
    /// The Mac running the task. The relay may stamp it on the event envelope instead of
    /// the record; the reducer copies it in, so every stored relay task knows its Mac.
    public var hostId: String?
    public let tier: ModelTier?
    public let model: String?
    /// Set only while the task waits on a person. Daemons before 0.4 never send it.
    public let attention: TaskAttention?
    /// Absent for dispatched tasks (the wire default).
    public let origin: TaskOrigin?
    /// Open entity facets bag (`Map<Namespace, JSONValue>`) populated by malleable plugins (e.g. `session-art`).
    /// Omitted on the wire when empty so v1 golden fixtures remain byte-for-byte compatible.
    public var facets: [String: JSONValue]

    /// Content-addressed `sha256` icon digest written by `@vapor/bonsai-namer` (`facets["session-art"]`), if present.
    public var sessionArtIconSha256: String? {
        if let art = facets["session-art"] {
            if let sha = art["icon_sha256"]?.stringValue, !sha.isEmpty { return Self.stripShaPrefix(sha) }
            if let sha = art["sha256"]?.stringValue, !sha.isEmpty { return Self.stripShaPrefix(sha) }
            if let sha = art.stringValue, !sha.isEmpty { return Self.stripShaPrefix(sha) }
        }
        if let sha = facets["icon_sha256"]?.stringValue, !sha.isEmpty {
            return Self.stripShaPrefix(sha)
        }
        return nil
    }

    private static func stripShaPrefix(_ raw: String) -> String {
        raw.hasPrefix("sha256:") ? String(raw.dropFirst("sha256:".count)) : raw
    }

    /// The task is stopped on a request only a person can answer.
    public var needsYou: Bool {
        attention != nil && state.isActive
    }

    /// A session someone started in their own terminal rather than a dispatched prompt.
    public var isTerminalSession: Bool {
        origin == .terminal
    }

    enum CodingKeys: String, CodingKey {
        case id
        case prompt
        case title
        case provider
        case cwd
        case project
        case rexSession = "rex_session"
        case rexWindow = "rex_window"
        case rexBlock = "rex_block"
        case accountId = "account_id"
        case sessionId = "session_id"
        case pid
        case state
        case headline
        case createdAtSecs = "created_at_secs"
        case updatedAtSecs = "updated_at_secs"
        case hostId = "host_id"
        case tier
        case model
        case attention
        case origin
        case legacyPinnedTitle = "title_pinned"
        case facets
    }

    public init(
        id: String,
        prompt: String,
        title: String,
        provider: ProviderKind,
        cwd: String,
        project: String,
        rexSession: String,
        rexWindow: String? = nil,
        rexBlock: String? = nil,
        accountId: String? = nil,
        sessionId: String? = nil,
        pid: UInt32? = nil,
        state: TaskState,
        headline: String,
        createdAtSecs: UInt64,
        updatedAtSecs: UInt64,
        hostId: String? = nil,
        tier: ModelTier? = nil,
        model: String? = nil,
        attention: TaskAttention? = nil,
        origin: TaskOrigin? = nil,
        facets: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.prompt = prompt
        self.title = title
        self.provider = provider
        self.cwd = cwd
        self.project = project
        self.rexSession = rexSession
        self.rexWindow = rexWindow
        self.rexBlock = rexBlock
        self.accountId = accountId
        self.sessionId = sessionId
        self.pid = pid
        self.state = state
        self.headline = headline
        self.createdAtSecs = createdAtSecs
        self.updatedAtSecs = updatedAtSecs
        self.hostId = hostId
        self.tier = tier
        self.model = model
        self.attention = attention
        self.origin = origin
        self.facets = facets
    }

    // spec[impl session.title.automatic]
    // Older hosts can send a manual title in both live and historical records.
    static func automaticTitle(in container: KeyedDecodingContainer<CodingKeys>) throws -> String {
        if try container.decodeIfPresent(Bool.self, forKey: .legacyPinnedTitle) == true { return "" }
        return try container.decode(String.self, forKey: .title)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        prompt = try container.decode(String.self, forKey: .prompt)
        title = try Self.automaticTitle(in: container)
        provider = try container.decode(ProviderKind.self, forKey: .provider)
        cwd = try container.decode(String.self, forKey: .cwd)
        project = try container.decode(String.self, forKey: .project)
        rexSession = try container.decode(String.self, forKey: .rexSession)
        rexWindow = try container.decodeIfPresent(String.self, forKey: .rexWindow)
        rexBlock = try container.decodeIfPresent(String.self, forKey: .rexBlock)
        accountId = try container.decodeIfPresent(String.self, forKey: .accountId)
        sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        pid = try container.decodeIfPresent(UInt32.self, forKey: .pid)
        state = try container.decode(TaskState.self, forKey: .state)
        headline = try container.decode(String.self, forKey: .headline)
        createdAtSecs = try container.decode(UInt64.self, forKey: .createdAtSecs)
        updatedAtSecs = try container.decode(UInt64.self, forKey: .updatedAtSecs)
        hostId = try container.decodeIfPresent(String.self, forKey: .hostId)
        tier = try container.decodeIfPresent(ModelTier.self, forKey: .tier)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        attention = try container.decodeIfPresent(TaskAttention.self, forKey: .attention)
        origin = try container.decodeIfPresent(TaskOrigin.self, forKey: .origin)
        facets = try container.decodeIfPresent([String: JSONValue].self, forKey: .facets) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(title, forKey: .title)
        try container.encode(provider, forKey: .provider)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(project, forKey: .project)
        try container.encode(rexSession, forKey: .rexSession)
        try container.encodeIfPresent(rexWindow, forKey: .rexWindow)
        try container.encodeIfPresent(rexBlock, forKey: .rexBlock)
        try container.encodeIfPresent(accountId, forKey: .accountId)
        try container.encodeIfPresent(sessionId, forKey: .sessionId)
        try container.encodeIfPresent(pid, forKey: .pid)
        try container.encode(state, forKey: .state)
        try container.encode(headline, forKey: .headline)
        try container.encode(createdAtSecs, forKey: .createdAtSecs)
        try container.encode(updatedAtSecs, forKey: .updatedAtSecs)
        try container.encodeIfPresent(hostId, forKey: .hostId)
        try container.encodeIfPresent(tier, forKey: .tier)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(attention, forKey: .attention)
        try container.encodeIfPresent(origin, forKey: .origin)
        if !facets.isEmpty {
            try container.encode(facets, forKey: .facets)
        }
    }
}

/// Canonical cross-surface alias for `TaskRecord`.
public typealias VaporTask = TaskRecord

/// One extension the daemon has loaded (`GET /v1/plugins`).
public struct PluginInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let name: String
    public let mode: String
    public let events: [String]
    public let capabilities: [String]
    public let command: [String]
    public let manifestPath: String
    public let enabled: Bool
    /// Ships inside the daemon rather than in the extensions folder. Daemons before 0.5
    /// never send it.
    public let builtin: Bool?
    public let lastError: String?
    public let lastRunSecs: UInt64?

    public var id: String { name }

    public var isBuiltin: Bool {
        builtin == true || mode == "builtin" || name.hasPrefix("builtin:")
    }

    /// Name without the `builtin:` wire prefix, for UI labels where a `built in` badge is already shown.
    public var displayName: String {
        if isBuiltin, name.hasPrefix("builtin:") {
            return String(name.dropFirst("builtin:".count))
        }
        return name
    }

    enum CodingKeys: String, CodingKey {
        case name
        case mode
        case events
        case capabilities
        case command
        case manifestPath = "manifest_path"
        case enabled
        case builtin
        case lastError = "last_error"
        case lastRunSecs = "last_run_secs"
    }

    public init(
        name: String,
        mode: String,
        events: [String] = [],
        capabilities: [String] = [],
        command: [String] = [],
        manifestPath: String = "",
        enabled: Bool = true,
        builtin: Bool? = nil,
        lastError: String? = nil,
        lastRunSecs: UInt64? = nil
    ) {
        self.name = name
        self.mode = mode
        self.events = events
        self.capabilities = capabilities
        self.command = command
        self.manifestPath = manifestPath
        self.enabled = enabled
        self.builtin = builtin
        self.lastError = lastError
        self.lastRunSecs = lastRunSecs
    }
}

/// Request payload for `POST /v1/dispatch`.
public struct DispatchRequest: Codable, Equatable, Hashable, Sendable {
    public let prompt: String
    public let capture: ReviewedCapture?
    public let project: String?
    public let cwd: String?
    public let provider: ProviderKind?
    public let route: SessionModelPreference?
    public let hostId: String?

    enum CodingKeys: String, CodingKey {
        case prompt, route, capture
        case project
        case cwd
        case provider
        case hostId = "host_id"
    }

    public init(
        prompt: String,
        project: String? = nil,
        cwd: String? = nil,
        provider: ProviderKind? = nil,
        hostId: String? = nil,
        route: SessionModelPreference? = nil,
        capture: ReviewedCapture? = nil
    ) {
        self.route = route
        self.capture = capture
        self.prompt = prompt
        self.project = project
        self.cwd = cwd
        self.provider = provider
        self.hostId = hostId
    }
}

/// Response payload for `POST /v1/dispatch`.
public struct DispatchResponse: Codable, Equatable, Hashable, Sendable {
    public let task: TaskRecord

    public init(task: TaskRecord) {
        self.task = task
    }

    /// A reply can retire the queued prompt only when it identifies a session on the selected host.
    /// Older v1 daemons may leave the host off the record.
    public func confirmsLaunch(on host: String?, allowMissingHost: Bool = false) -> Bool {
        guard !task.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let host else { return true }
        guard let actual = task.hostId else { return allowMissingHost }
        return !host.isEmpty && actual.utf8.elementsEqual(host.utf8)
    }
}

/// Response payload for `POST /v1/tasks/{id}/focus`.
public struct FocusTaskResponse: Codable, Equatable, Hashable, Sendable {
    public let focusedBlock: Bool
    public let needsAppActivate: Bool
    public let rexSession: String
    public let rexWindow: String?
    public let rexBlock: String?
    /// The session's label in Rex. vapord 0.5 and newer send it when the session was found.
    public let rexSessionLabel: String?

    enum CodingKeys: String, CodingKey {
        case focusedBlock = "focused_block"
        case needsAppActivate = "needs_app_activate"
        case rexSession = "rex_session"
        case rexWindow = "rex_window"
        case rexBlock = "rex_block"
        case rexSessionLabel = "rex_session_label"
    }

    public init(
        focusedBlock: Bool,
        needsAppActivate: Bool,
        rexSession: String,
        rexWindow: String? = nil,
        rexBlock: String? = nil,
        rexSessionLabel: String? = nil
    ) {
        self.focusedBlock = focusedBlock
        self.needsAppActivate = needsAppActivate
        self.rexSession = rexSession
        self.rexWindow = rexWindow
        self.rexBlock = rexBlock
        self.rexSessionLabel = rexSessionLabel
    }
}

/// Response payload for `DELETE /v1/tasks/{id}`.
public struct DismissTaskResponse: Codable, Equatable, Hashable, Sendable {
    public let dismissed: Bool

    public init(dismissed: Bool) {
        self.dismissed = dismissed
    }
}

/// Known project directory discovered under `~/src` or active Rex sessions (`GET /v1/projects`).
public struct ProjectInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let name: String
    public let path: String
    public let activeRexSession: Bool
    /// For a linked git worktree, the name of the repository it belongs to.
    public let worktreeOf: String?
    public let hostId: String?

    public var id: String {
        if let hostId, !hostId.isEmpty {
            return "\(hostId):\(path)"
        }
        return path
    }

    enum CodingKeys: String, CodingKey {
        case name
        case path
        case activeRexSession = "active_rex_session"
        case worktreeOf = "worktree_of"
        case hostId = "host_id"
    }

    public init(
        name: String,
        path: String,
        activeRexSession: Bool,
        worktreeOf: String? = nil,
        hostId: String? = nil
    ) {
        self.name = name
        self.path = path
        self.activeRexSession = activeRexSession
        self.worktreeOf = worktreeOf
        self.hostId = hostId
    }
}

/// The relay stamps each event with the Mac it came from, beside the event's own fields.
public struct PoolEventOrigin: Decodable, Sendable {
    public let hostId: String?
    private enum CodingKeys: String, CodingKey { case hostId = "host_id" }

    /// The sending Mac's id, or nil for a local daemon (which sends none).
    public static func hostId(in data: Data) -> String? {
        (try? JSONDecoder().decode(PoolEventOrigin.self, from: data))?.hostId
    }
}

/// Push events streamed over `vapord`'s WebSocket endpoint (`/v1/events`).
/// Internally tagged by `"type"` with flattened struct variants.
public enum PoolEvent: Equatable, Hashable, Sendable {
    case snapshot(PoolSnapshot)
    case leaseAcquired(Lease)
    case leaseReleased(token: UInt64, sessionId: String)
    case accountUpdated(AccountRecord)
    case usageObserved(accountId: String, provider: ProviderKind, usage: UsageSnapshot)
    case sessionStarted(
        sessionId: String,
        accountId: String,
        provider: ProviderKind,
        cwd: String,
        startedAtSecs: UInt64
    )
    case sessionEnded(
        sessionId: String,
        accountId: String,
        provider: ProviderKind,
        cwd: String,
        exitCode: Int32,
        transcriptPath: String?,
        durationSecs: UInt64
    )
    case limitHit(sessionId: String, accountId: String, provider: ProviderKind, reason: String, resolvedByReset: Bool = false)
    case handoffCommitted(HandoffReceipt)
    case resetEligible(accountId: String, provider: ProviderKind, claimUrl: String?)
    case taskUpdated(TaskRecord)
    case taskRemoved(taskId: String)
    case approvalUpdated(ApprovalRecord)
    case nativeSessionCopied(NativeSessionCopy)
    case unknown(String)

    public var eventTypeName: String {
        switch self {
        case .snapshot: return "snapshot"
        case .leaseAcquired: return "lease_acquired"
        case .leaseReleased: return "lease_released"
        case .accountUpdated: return "account_updated"
        case .usageObserved: return "usage_observed"
        case .sessionStarted: return "session_started"
        case .sessionEnded: return "session_ended"
        case .limitHit: return "limit_hit"
        case .handoffCommitted: return "handoff_committed"
        case .resetEligible: return "reset_eligible"
        case .taskUpdated: return "task_updated"
        case .taskRemoved: return "task_removed"
        case .approvalUpdated: return "approval_updated"
        case .nativeSessionCopied: return "native_session_copied"
        case .unknown(let name): return name
        }
    }
}

extension PoolEvent: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case token
        case sessionId = "session_id"
        case accountId = "account_id"
        case provider
        case usage
        case cwd
        case startedAtSecs = "started_at_secs"
        case exitCode = "exit_code"
        case transcriptPath = "transcript_path"
        case durationSecs = "duration_secs"
        case reason
        case resolvedByReset = "resolved_by_reset"
        case claimUrl = "claim_url"
        case taskId = "task_id"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let typeName = try container.decode(String.self, forKey: .type)

        switch typeName {
        case "snapshot":
            self = .snapshot(try PoolSnapshot(from: decoder))
        case "lease_acquired":
            self = .leaseAcquired(try Lease(from: decoder))
        case "lease_released":
            let token = try container.decode(UInt64.self, forKey: .token)
            let sessionId = try container.decode(String.self, forKey: .sessionId)
            self = .leaseReleased(token: token, sessionId: sessionId)
        case "account_updated":
            self = .accountUpdated(try AccountRecord(from: decoder))
        case "usage_observed":
            let accountId = try container.decode(String.self, forKey: .accountId)
            let provider = try container.decode(ProviderKind.self, forKey: .provider)
            let usage = try container.decode(UsageSnapshot.self, forKey: .usage)
            self = .usageObserved(accountId: accountId, provider: provider, usage: usage)
        case "session_started":
            let sessionId = try container.decode(String.self, forKey: .sessionId)
            let accountId = try container.decode(String.self, forKey: .accountId)
            let provider = try container.decode(ProviderKind.self, forKey: .provider)
            let cwd = try container.decode(String.self, forKey: .cwd)
            let startedAtSecs = try container.decode(UInt64.self, forKey: .startedAtSecs)
            self = .sessionStarted(
                sessionId: sessionId,
                accountId: accountId,
                provider: provider,
                cwd: cwd,
                startedAtSecs: startedAtSecs
            )
        case "session_ended":
            let sessionId = try container.decode(String.self, forKey: .sessionId)
            let accountId = try container.decode(String.self, forKey: .accountId)
            let provider = try container.decode(ProviderKind.self, forKey: .provider)
            let cwd = try container.decode(String.self, forKey: .cwd)
            let exitCode = try container.decode(Int32.self, forKey: .exitCode)
            let transcriptPath = try container.decodeIfPresent(String.self, forKey: .transcriptPath)
            let durationSecs = try container.decode(UInt64.self, forKey: .durationSecs)
            self = .sessionEnded(
                sessionId: sessionId,
                accountId: accountId,
                provider: provider,
                cwd: cwd,
                exitCode: exitCode,
                transcriptPath: transcriptPath,
                durationSecs: durationSecs
            )
        case "limit_hit":
            let sessionId = try container.decode(String.self, forKey: .sessionId)
            let accountId = try container.decode(String.self, forKey: .accountId)
            let provider = try container.decode(ProviderKind.self, forKey: .provider)
            let reason = try container.decode(String.self, forKey: .reason)
            let resolved = try container.decodeIfPresent(Bool.self, forKey: .resolvedByReset) ?? false
            self = .limitHit(sessionId: sessionId, accountId: accountId, provider: provider, reason: reason, resolvedByReset: resolved)
        case "handoff_committed":
            self = .handoffCommitted(try HandoffReceipt(from: decoder))
        case "reset_eligible":
            let accountId = try container.decode(String.self, forKey: .accountId)
            let provider = try container.decode(ProviderKind.self, forKey: .provider)
            let claimUrl = try container.decodeIfPresent(String.self, forKey: .claimUrl)
            self = .resetEligible(accountId: accountId, provider: provider, claimUrl: claimUrl)
        case "task_updated":
            self = .taskUpdated(try TaskRecord(from: decoder))
        case "task_removed":
            let taskId = try container.decode(String.self, forKey: .taskId)
            self = .taskRemoved(taskId: taskId)
        case "approval_updated":
            self = .approvalUpdated(try ApprovalRecord(from: decoder))
        case "native_session_copied":
            self = .nativeSessionCopied(try NativeSessionCopy(from: decoder))
        default:
            self = .unknown(typeName)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventTypeName, forKey: .type)

        switch self {
        case .snapshot(let snapshot):
            try snapshot.encode(to: encoder)
        case .leaseAcquired(let lease):
            try lease.encode(to: encoder)
        case .leaseReleased(let token, let sessionId):
            try container.encode(token, forKey: .token)
            try container.encode(sessionId, forKey: .sessionId)
        case .accountUpdated(let account):
            try account.encode(to: encoder)
        case .usageObserved(let accountId, let provider, let usage):
            try container.encode(accountId, forKey: .accountId)
            try container.encode(provider, forKey: .provider)
            try container.encode(usage, forKey: .usage)
        case .sessionStarted(let sessionId, let accountId, let provider, let cwd, let startedAtSecs):
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(accountId, forKey: .accountId)
            try container.encode(provider, forKey: .provider)
            try container.encode(cwd, forKey: .cwd)
            try container.encode(startedAtSecs, forKey: .startedAtSecs)
        case .sessionEnded(let sessionId, let accountId, let provider, let cwd, let exitCode, let transcriptPath, let durationSecs):
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(accountId, forKey: .accountId)
            try container.encode(provider, forKey: .provider)
            try container.encode(cwd, forKey: .cwd)
            try container.encode(exitCode, forKey: .exitCode)
            try container.encode(transcriptPath, forKey: .transcriptPath)
            try container.encode(durationSecs, forKey: .durationSecs)
        case .limitHit(let sessionId, let accountId, let provider, let reason, let resolved):
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(accountId, forKey: .accountId)
            try container.encode(provider, forKey: .provider)
            try container.encode(reason, forKey: .reason)
            if resolved { try container.encode(true, forKey: .resolvedByReset) }
        case .handoffCommitted(let receipt):
            try receipt.encode(to: encoder)
        case .resetEligible(let accountId, let provider, let claimUrl):
            try container.encode(accountId, forKey: .accountId)
            try container.encode(provider, forKey: .provider)
            try container.encode(claimUrl, forKey: .claimUrl)
        case .taskUpdated(let task):
            try task.encode(to: encoder)
        case .taskRemoved(let taskId):
            try container.encode(taskId, forKey: .taskId)
        case .approvalUpdated(let record):
            try record.encode(to: encoder)
        case .nativeSessionCopied(let copy):
            try copy.encode(to: encoder)
        case .unknown:
            break
        }
    }
}

// MARK: - Vapor Browser Wire Models (127.0.0.1:7846)

/// Response payload for `GET /health` on `vapor-browser`.
public struct BrowserHealthResponse: Codable, Equatable, Hashable, Sendable {
    public let status: String
    public let version: String

    public init(status: String, version: String) {
        self.status = status
        self.version = version
    }
}

/// Open browser tab returned by `POST /rpc` (`{"listTabs":{}}`).
public struct BrowserTab: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let tabId: String
    public let profile: String
    public let url: String
    public let title: String
    public let epoch: Int

    public var id: String { tabId }

    /// Extracts a clean display host from `url` (stripping a leading `www.`), falling back to `url`.
    public var displayHost: String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "about:blank" }
        if let host = URL(string: trimmed)?.host, !host.isEmpty {
            if host.lowercased().hasPrefix("www.") {
                return String(host.dropFirst(4))
            }
            return host
        }
        return trimmed
    }

    public init(tabId: String, profile: String, url: String, title: String, epoch: Int) {
        self.tabId = tabId
        self.profile = profile
        self.url = url
        self.title = title
        self.epoch = epoch
    }
}

/// Summary of a persisted or active browser profile returned by `GET /profiles`.
public struct BrowserProfileSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let profile: String
    public let storeId: String
    public let openTabs: Int
    public let persisted: Bool

    public var id: String { profile }

    public init(profile: String, storeId: String, openTabs: Int, persisted: Bool) {
        self.profile = profile
        self.storeId = storeId
        self.openTabs = openTabs
        self.persisted = persisted
    }
}

/// Payload inside `GET /profiles` envelope from `vapor-browser`.
public struct BrowserProfilesPayload: Codable, Equatable, Hashable, Sendable {
    public let persistedStoreCount: Int
    public let profiles: [BrowserProfileSummary]

    public init(persistedStoreCount: Int, profiles: [BrowserProfileSummary]) {
        self.persistedStoreCount = persistedStoreCount
        self.profiles = profiles
    }
}

/// Standard JSON envelope returned by `vapor-browser` `/rpc` and `/profiles` endpoints.
public struct BrowserRPCEnvelope<T: Decodable & Sendable>: Decodable, Sendable {
    public let ok: Bool
    public let data: T?
    public let error: String?

    public init(ok: Bool, data: T? = nil, error: String? = nil) {
        self.ok = ok
        self.data = data
        self.error = error
    }
}

extension BrowserRPCEnvelope: Equatable where T: Equatable {}

/// Live local state of the companion `vapor-browser` daemon.
public enum BrowserStatus: Equatable, Sendable {
    case notInstalled
    case stopped(binaryPath: String)
    case running(version: String, tabs: [BrowserTab], profiles: [BrowserProfileSummary])
}

// MARK: - Vapor Cloud Relay & Multi-Host Models (`vapor.town`)

/// Summary of a Mac host connected to the Vapor Cloud Relay (`GET /v1/hosts`).
public struct HostSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let hostId: String
    public let name: String
    public let online: Bool
    public let lastSeenSecs: UInt64
    public let projectCount: Int
    public let activeTasks: Int

    public var id: String { hostId }
    public var identityKey: String { SessionIdentity.component(hostId) }

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case name
        case online
        case lastSeenSecs = "last_seen_secs"
        case projectCount = "project_count"
        case activeTasks = "active_tasks"
    }

    public init(
        hostId: String,
        name: String,
        online: Bool,
        lastSeenSecs: UInt64,
        projectCount: Int,
        activeTasks: Int
    ) {
        self.hostId = hostId
        self.name = name
        self.online = online
        self.lastSeenSecs = lastSeenSecs
        self.projectCount = projectCount
        self.activeTasks = activeTasks
    }
}

/// Billing and subscription status returned by `GET https://vapor.town/api/billing/status`.
public struct CloudBillingStatus: Codable, Equatable, Hashable, Sendable {
    /// The browser signs in independently. Never put a device token in a web link.
    public static let portalURL = URL(string: "https://vapor.town/account")!
    public let email: String?
    public let plan: String
    public let active: Bool
    public let subscriptionRequired: Bool
    public let upgradeUrl: String?
    public let manageUrl: String?
    /// This vapor.town sign-in has never had a trial, so checkout starts a 30-day free trial (C7).
    public var trialEligible: Bool = false
    /// Prices read from Stripe by vapor.town. Empty from older servers: show no amount.
    public var plans: [CloudPlan] = []

    enum CodingKeys: String, CodingKey {
        case email
        case plan
        case active
        case subscriptionRequired = "subscription_required"
        case upgradeUrl = "upgrade_url"
        case manageUrl = "manage_url"
        case trialEligible
        case plans
    }

    public init(
        email: String? = nil,
        plan: String,
        active: Bool,
        subscriptionRequired: Bool = false,
        upgradeUrl: String? = nil,
        manageUrl: String? = nil
    ) {
        self.email = email
        self.plan = plan
        self.active = active
        self.subscriptionRequired = subscriptionRequired
        self.upgradeUrl = upgradeUrl
        self.manageUrl = manageUrl
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.email = try container.decodeIfPresent(String.self, forKey: .email)
        self.plan = try container.decodeIfPresent(String.self, forKey: .plan) ?? "free"
        self.active = try container.decodeIfPresent(Bool.self, forKey: .active) ?? false
        self.subscriptionRequired = try container.decodeIfPresent(Bool.self, forKey: .subscriptionRequired)
            ?? (self.plan != "pro" || !self.active)
        self.upgradeUrl = try container.decodeIfPresent(String.self, forKey: .upgradeUrl)
        self.manageUrl = try container.decodeIfPresent(String.self, forKey: .manageUrl)
        self.trialEligible = (try? container.decodeIfPresent(Bool.self, forKey: .trialEligible)) ?? false
        self.plans = (try? container.decodeIfPresent([CloudPlan].self, forKey: .plans)) ?? []
    }

    public var isPro: Bool {
        plan == "pro" && active && !subscriptionRequired
    }

    /// The upgrade button: the trial when one is available, else the lowest-interval price
    /// vapor.town reports, else no amount. Prices are never written into the app.
    public var upgradeTitle: String {
        if trialEligible { return "Start 30-day free trial" }
        if let price = priceList.first { return "Upgrade for \(price)" }
        return Self.fallbackUpgradeTitle
    }

    /// Every price vapor.town reports, monthly first: `$10/mo or $100/yr`. Nil without prices.
    public var priceSummary: String? {
        let prices = priceList
        return prices.isEmpty ? nil : prices.joined(separator: " or ")
    }

    private var priceList: [String] {
        var seen = Set<String>()
        return ["month", "year"].compactMap { interval in
            plans.first(where: { $0.interval == interval })?.formatted
        }.filter { seen.insert($0).inserted }
    }

    /// The upgrade button before billing status loads, or when vapor.town cannot be reached.
    public static let fallbackUpgradeTitle = "Upgrade to Vapor Pro"
    public static let upgradePitch = "Vapor Pro syncs your Macs and sends alerts to your iPhone."

    public static func upgradeTitle(for status: CloudBillingStatus?) -> String {
        status?.upgradeTitle ?? fallbackUpgradeTitle
    }

    /// The upgrade pitch with the prices and trial vapor.town reports, and no amount without them.
    public static func upgradeMessage(for status: CloudBillingStatus?) -> String {
        guard let status else { return upgradePitch }
        switch (status.trialEligible, status.priceSummary) {
        case let (true, price?): return "\(upgradePitch) Free for 30 days, then \(price)."
        case (true, nil): return "\(upgradePitch) Free for 30 days."
        case let (false, price?): return "\(upgradePitch) \(price)."
        case (false, nil): return upgradePitch
        }
    }
}

/// One Vapor Pro price from `GET /api/billing/status` `plans`.
public struct CloudPlan: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let interval: String
    public let amountCents: Int
    public let currency: String

    public init(id: String, interval: String, amountCents: Int, currency: String) {
        self.id = id
        self.interval = interval
        self.amountCents = amountCents
        self.currency = currency
    }

    /// `$10/mo` or `$100/yr`, in the plan's currency.
    public var formatted: String? {
        guard amountCents >= 0, currency.count == 3 else { return nil }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = Locale(identifier: "en_US")
        formatter.currencyCode = currency.uppercased()
        formatter.maximumFractionDigits = amountCents % 100 == 0 ? 0 : 2
        formatter.minimumFractionDigits = formatter.maximumFractionDigits
        guard let amount = formatter.string(from: NSNumber(value: Double(amountCents) / 100)) else { return nil }
        switch interval {
        case "month": return amount + "/mo"
        case "year": return amount + "/yr"
        default: return nil
        }
    }
}

/// Response returned by `POST https://vapor.town/api/device/start`.
public struct DeviceAuthStartResponse: Codable, Equatable, Hashable, Sendable {
    public let deviceCode: String
    public let userCode: String
    public let verificationUrl: String
    public let verificationUrlComplete: String?
    public let expiresAtMs: UInt64
    public let interval: Int

    enum CodingKeys: String, CodingKey {
        case deviceCode
        case userCode
        case verificationUrl
        case verificationUrlComplete
        case expiresAtMs
        case interval = "intervalSecs"
    }

    public init(
        deviceCode: String,
        userCode: String,
        verificationUrl: String,
        verificationUrlComplete: String? = nil,
        expiresAtMs: UInt64,
        interval: Int
    ) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationUrl = verificationUrl
        self.verificationUrlComplete = verificationUrlComplete
        self.expiresAtMs = expiresAtMs
        self.interval = interval
    }

    public var preferredVerificationURL: URL? {
        if let complete = verificationUrlComplete, let url = URL(string: complete) {
            return url
        }
        return URL(string: verificationUrl)
    }
}

/// Response returned by `POST https://vapor.town/api/device/poll`.
public struct DeviceAuthPollResponse: Codable, Equatable, Hashable, Sendable {
    public let status: String
    public let accessToken: String?
    public let email: String?
    /// The opaque vapor.town account id (`user.id`), used to identify telemetry.
    public let userId: String?
    public let plan: String?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case status
        case accessToken = "token"
        case user
        case subscription
        case error
    }

    public init(
        status: String,
        accessToken: String? = nil,
        email: String? = nil,
        userId: String? = nil,
        plan: String? = nil,
        error: String? = nil
    ) {
        self.status = status
        self.accessToken = accessToken
        self.email = email
        self.userId = userId
        self.plan = plan
        self.error = error
    }

    public init(from decoder: any Decoder) throws {
        struct User: Decodable { let email: String; let id: String? }
        struct Subscription: Decodable { let plan: String }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(String.self, forKey: .status)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
        let user = try container.decodeIfPresent(User.self, forKey: .user)
        email = user?.email
        userId = user?.id
        plan = try container.decodeIfPresent(Subscription.self, forKey: .subscription)?.plan
        error = try container.decodeIfPresent(String.self, forKey: .error)
    }

    public func encode(to encoder: any Encoder) throws {
        struct User: Encodable { let email: String; let id: String? }
        struct Subscription: Encodable { let plan: String }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(accessToken, forKey: .accessToken)
        if let email { try container.encode(User(email: email, id: userId), forKey: .user) }
        if let plan { try container.encode(Subscription(plan: plan), forKey: .subscription) }
        try container.encodeIfPresent(error, forKey: .error)
    }
}

/// Registered mobile device returned by `POST https://vapor.town/api/devices/push-token`.
public struct RegisteredDevice: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let platform: String
    public let environment: String
    public let tokenTail: String?
    public let registeredAtSecs: UInt64?

    enum CodingKeys: String, CodingKey {
        case id = "deviceId"
        case platform
        case environment
        case tokenTail = "token_tail"
        case registeredAtSecs = "registered_at_secs"
    }

    public init(
        id: String,
        platform: String,
        environment: String,
        tokenTail: String? = nil,
        registeredAtSecs: UInt64? = nil
    ) {
        self.id = id
        self.platform = platform
        self.environment = environment
        self.tokenTail = tokenTail
        self.registeredAtSecs = registeredAtSecs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        environment = try container.decode(String.self, forKey: .environment)
        platform = try container.decodeIfPresent(String.self, forKey: .platform) ?? "ios"
        tokenTail = try container.decodeIfPresent(String.self, forKey: .tokenTail)
        registeredAtSecs = try container.decodeIfPresent(UInt64.self, forKey: .registeredAtSecs)
    }
}

/// Request payload for `POST https://vapor.town/api/devices/push-token`.
public struct PushTokenRegistrationRequest: Codable, Equatable, Hashable, Sendable {
    public let apnsToken: String
    public let environment: String
    public let platform: String
    public let bundleId: String

    enum CodingKeys: String, CodingKey {
        case apnsToken
        case environment
        case platform
        case bundleId
    }

    public init(
        apnsToken: String,
        environment: String,
        platform: String = "ios",
        bundleId: String = "town.vapor.ios"
    ) {
        self.apnsToken = apnsToken
        self.environment = environment
        self.platform = platform
        self.bundleId = bundleId
    }
}

/// Connection mode selecting between a local `vapord` daemon and the `vapor.town` Cloud Relay.
public enum RelayConnectionMode: Equatable, Hashable, Sendable {
    public static let defaultCloudRelayURL = URL(string: "https://vapor.town/api/relay")!
    public static let defaultCloudBaseURL = URL(string: "https://vapor.town")!
    public static let defaultPricingURL = URL(string: "https://vapor.town/pricing")!

    case local(DaemonEndpoint)
    case cloudRelay(baseURL: URL, token: String)

    public var isCloudRelay: Bool {
        if case .cloudRelay = self { return true }
        return false
    }

    public var isLocalLoopback: Bool {
        if case .local(let endpoint) = self {
            return endpoint.isLocalLoopback
        }
        return false
    }

    public var bearerToken: String? {
        if case .cloudRelay(_, let token) = self, !token.isEmpty {
            return token
        }
        return nil
    }

    public var httpBaseURL: URL? {
        switch self {
        case .local(let endpoint):
            return endpoint.httpBaseURL
        case .cloudRelay(let baseURL, _):
            return Self.isSecureCloudURL(baseURL) ? baseURL : nil
        }
    }

    public var wsEventsURL: URL? {
        switch self {
        case .local(let endpoint):
            return endpoint.wsEventsURL
        case .cloudRelay(let baseURL, _):
            guard Self.isSecureCloudURL(baseURL) else { return nil }
            guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
                return nil
            }
            let scheme = components.scheme?.lowercased() ?? "https"
            components.scheme = (scheme == "http" || scheme == "ws") ? "ws" : "wss"
            let trimmedPath = components.path.hasSuffix("/")
                ? String(components.path.dropLast())
                : components.path
            components.path = trimmedPath + "/v1/events"
            return components.url
        }
    }

    public var displayURLString: String {
        switch self {
        case .local(let endpoint):
            return endpoint.rawString
        case .cloudRelay(let baseURL, _):
            return baseURL.absoluteString
        }
    }

    /// The relay that receives the account's bearer token. Release builds always use
    /// vapor.town; a stored override is honored only when `allowCustom` (debug builds,
    /// for testing a local Worker) and only over HTTPS or loopback HTTP.
    public static func trustedRelayURL(stored: String?, allowCustom: Bool) -> URL {
        guard allowCustom,
              let raw = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw), isSecureCloudURL(url) else {
            return defaultCloudRelayURL
        }
        return url
    }

    public static func isSecureCloudURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return false }
        if components.scheme?.lowercased() == "https" { return true }
        return components.scheme?.lowercased() == "http"
            && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
    }
}
