// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Presentation data from a direct daemon snapshot. Mutations and relay events use AccountRecord.
public struct TrailRunways: Decodable, Sendable {
    public struct Meter: Hashable, Sendable {
        let id: String
        let provider: ProviderKind
        let host: String?
        let pin: String?
        let profile: String?
        let meterAt: UInt64?
        let primary: QuotaWindow?
        let weekly: QuotaWindow?

        init(_ account: AccountRecord) {
            id = account.id
            provider = account.provider
            host = account.hostId
            pin = account.pinnedHost
            profile = account.configDir
            meterAt = account.usage?.observedAtSecs
            primary = account.usage?.fiveHour
            weekly = account.usage?.weekly
        }
    }

    private struct Enrollment: Hashable {
        let id: String
        let provider: ProviderKind
        let host: String?
        let pin: String?
        let profile: String?

        init(_ account: AccountRecord) {
            id = account.id
            provider = account.provider
            host = account.hostId
            pin = account.pinnedHost
            profile = account.configDir
        }
    }

    private static func supportsNativeLogin(_ account: AccountRecord) -> Bool {
        (account.provider == .antigravity && account.id == "antigravity:local")
            || (account.provider == .codex && !account.id.hasPrefix("codex:managed:"))
    }

    private static func managedPlaceholder(_ account: AccountRecord) -> String? {
        let prefix = "codex:managed:"
        guard account.provider == .codex, account.configDir == nil, account.id.hasPrefix(prefix) else { return nil }
        let key = account.id.dropFirst(prefix.count).utf8
        guard key.count == 64, key.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return "Codex work " + String(decoding: key.prefix(8), as: UTF8.self)
    }

    private struct ManagedDisplay: Decodable, Sendable {
        let label: String
        let observedAt: UInt64
        enum CodingKeys: String, CodingKey {
            case label
            case observedAt = "observed_at_secs"
        }
    }

    private struct Row: Decodable {
        let account: AccountRecord
        let runway: TrailRunway?
        let login: NativeLogin?
        let managed: ManagedDisplay?

        enum Keys: String, CodingKey { case facets }
        enum Facet: String, CodingKey {
            case runway = "vapor-trail-runway", login = "vapor-native-login", managed = "vapor-managed-display"
        }

        init(from decoder: Decoder) throws {
            account = try AccountRecord(from: decoder)
            let container = try decoder.container(keyedBy: Keys.self)
            let facets = try? container.nestedContainer(keyedBy: Facet.self, forKey: .facets)
            runway = try? facets?.decode(TrailRunway.self, forKey: .runway)
            login = try? facets?.decode(NativeLogin.self, forKey: .login)
            managed = try? facets?.decode(ManagedDisplay.self, forKey: .managed)
        }
    }

    public struct NativeLogin: Decodable, Sendable {
        public let email: String
        public let plan: String?
        let observedAt: UInt64
        var validity: ClosedRange<UInt64>? {
            guard !email.isEmpty else { return nil }
            return observedAt...(min(observedAt, UInt64.max - 900) + 900)
        }
        enum CodingKeys: String, CodingKey {
            case email, plan
            case observedAt = "observed_at_secs"
        }
    }
    private var managedDisplays: [Enrollment: ManagedDisplay] = [:]
    private var logins: [Enrollment: NativeLogin] = [:]
    private var values: [Meter: TrailRunway] = [:]

    public init(_ entries: [(AccountRecord, TrailRunway)] = []) {
        for (account, runway) in entries { values[Meter(account)] = runway }
    }

    enum Keys: String, CodingKey { case accounts }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let rows = try container.decode([Row].self, forKey: .accounts)
        var seen = Set<Meter>()
        var seenEnrollments = Set<Enrollment>()
        for row in rows {
            let scope = Meter(row.account)
            let unique = seen.insert(scope).inserted
            values[scope] = unique ? row.runway : nil
            let enrollment = Enrollment(row.account)
            let uniqueEnrollment = seenEnrollments.insert(enrollment).inserted
            if Self.supportsNativeLogin(row.account) {
                logins[enrollment] = uniqueEnrollment ? row.login : nil
            } else if Self.managedPlaceholder(row.account) != nil {
                managedDisplays[enrollment] = uniqueEnrollment ? row.managed : nil
            }
        }
    }

    public static func meters(in accounts: [AccountRecord]) -> Set<Meter> {
        Set(accounts.filter { $0.usage?.fiveHour != nil || $0.usage?.weekly != nil || supportsNativeLogin($0) || managedPlaceholder($0) != nil }.map(Meter.init))
    }

    public func managedLabel(for account: AccountRecord, at now: UInt64) -> String? {
        guard Self.managedPlaceholder(account) == account.label, let value = managedDisplays[Enrollment(account)],
              !value.label.isEmpty, value.observedAt <= now, now - value.observedAt <= 900 else { return nil }
        return value.label
    }

    /// Import starts a fresh host probe. Its receipt does not identify the
    /// currently signed-in Google account, which may have changed.
    public mutating func invalidateAntigravityLogin() {
        logins = logins.filter { $0.key.provider != .antigravity }
    }

    /// The sidebar can observe expiry in the clock-driven label alone.
    public func nativeLoginValidity(for account: AccountRecord) -> ClosedRange<UInt64>? {
        logins[Enrollment(account)]?.validity
    }

    public func nativeLogin(for account: AccountRecord, at now: UInt64) -> NativeLogin? {
        guard let login = logins[Enrollment(account)], login.validity?.contains(now) == true else { return nil }
        return login
    }

    public func hasEstimate(for meter: Meter, at now: UInt64) -> Bool {
        description(for: meter, at: now) != nil
    }

    public func description(for account: AccountRecord, at now: UInt64) -> String? {
        description(for: Meter(account), at: now)
    }

    private func description(for meter: Meter, at now: UInt64) -> String? {
        guard let stamp = meter.meterAt, stamp <= now, now - stamp <= 900,
              let runway = values[meter], let window = runway.bucket == .weekly ? meter.weekly : meter.primary,
              window.resetsAtSecs == runway.resetsAt,
              window.used < 10_000 || runway.hours == [0, 0] else { return nil }
        return runway.description(at: now)
    }
}

public struct TrailRunway: Decodable, Sendable {
    public enum Bucket: String, Decodable, Sendable { case primary, weekly }
    let bucket: Bucket
    let hours: [Double]
    let observedAt: UInt64
    let resetsAt: UInt64
    let resetFirst: Bool

    enum CodingKeys: String, CodingKey {
        case bucket, hours
        case observedAt = "observed_at", resetsAt = "resets_at", resetFirst = "reset_first"
    }

    public init(bucket: Bucket, hours: [Double], observedAt: UInt64, resetsAt: UInt64, resetFirst: Bool) {
        self.bucket = bucket
        self.hours = hours
        self.observedAt = observedAt
        self.resetsAt = resetsAt
        self.resetFirst = resetFirst
    }

    func description(at now: UInt64) -> String? {
        guard hours.count == 2, hours.allSatisfy({ $0.isFinite && $0 >= 0 }), hours[0] <= hours[1],
              observedAt <= now, now - observedAt <= 3600, resetsAt > now,
              resetFirst == (hours[0] >= Double(resetsAt - observedAt) / 3600) else { return nil }
        let name = bucket == .weekly ? "Weekly quota" : "Primary quota"
        if resetFirst { return "\(name) should reset before it runs out." }
        let low = hours[0].formatted(.number.precision(.fractionLength(0...1)))
        let high = hours[1].formatted(.number.precision(.fractionLength(0...1)))
        let range = low == high ? low : "\(low)–\(high)"
        return "\(name) had \(range)h left at the last observed pace."
    }
}
