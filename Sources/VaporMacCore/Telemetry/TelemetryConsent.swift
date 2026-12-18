// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The shared telemetry consent record (`~/.config/vapor/telemetry.json`, contract C1).
/// The CLI, vapord, and Vapor for Mac read and write the same file; Vapor for iOS keeps the
/// same fields in its own defaults.
public struct TelemetryConsent: Codable, Equatable, Sendable {
    public var schema: Int
    public var enabled: Bool
    public var installId: String
    /// 32 random bytes as hex. Used only to hash values locally; never sent.
    public var salt: String
    public var noticeShownAt: String?
    public var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case schema, enabled, salt
        case installId = "install_id"
        case noticeShownAt = "notice_shown_at"
        case updatedAt = "updated_at"
    }

    public init(schema: Int = 1, enabled: Bool, installId: String, salt: String, noticeShownAt: String?, updatedAt: String) {
        self.schema = schema
        self.enabled = enabled
        self.installId = installId
        self.salt = salt
        self.noticeShownAt = noticeShownAt
        self.updatedAt = updatedAt
    }

    /// `enabled`, `install_id`, and `salt` are required; a record without them is unreadable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        enabled = try container.decode(Bool.self, forKey: .enabled)
        installId = try container.decode(String.self, forKey: .installId)
        salt = try container.decode(String.self, forKey: .salt)
        noticeShownAt = try container.decodeIfPresent(String.self, forKey: .noticeShownAt)
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(installId, forKey: .installId)
        try container.encode(salt, forKey: .salt)
        // C1 writes `null` until the notice has been shown, rather than leaving the key out.
        try container.encode(noticeShownAt, forKey: .noticeShownAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    /// A new record: on, fresh identifiers, notice not yet shown.
    public static func fresh(now: Date, enabled: Bool = true) -> TelemetryConsent {
        TelemetryConsent(enabled: enabled, installId: newInstallId(), salt: newSalt(),
                         noticeShownAt: nil, updatedAt: rfc3339(now))
    }

    public var hasSeenNotice: Bool { noticeShownAt?.isEmpty == false }

    /// Turning telemetry off keeps the file and its identifiers.
    public mutating func disable(now: Date) {
        enabled = false
        updatedAt = Self.rfc3339(now)
    }

    /// Turning it back on starts a new anonymous identity, so the two periods cannot be joined.
    public mutating func enable(now: Date) {
        enabled = true
        rotate(now: now)
    }

    /// New identifiers, same choice. Used on sign-out and by `vapor telemetry reset`.
    public mutating func rotate(now: Date) {
        installId = Self.newInstallId()
        salt = Self.newSalt()
        updatedAt = Self.rfc3339(now)
    }

    public mutating func markNoticeShown(now: Date) {
        guard !hasSeenNotice else { return }
        noticeShownAt = Self.rfc3339(now)
        updatedAt = Self.rfc3339(now)
    }

    static func newInstallId() -> String { UUID().uuidString.lowercased() }

    static func newSalt() -> String {
        var generator = SystemRandomNumberGenerator()
        return TelemetryHash.hex((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    // Consent writes and event producers may run on separate executors.
    // Keep the mutable formatter behind the lock and retain no event values.
    private final class Timestamp: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter = ISO8601DateFormatter()

        init() { formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }

        func string(from date: Date) -> String {
            lock.withLock { formatter.string(from: date) }
        }

        func date(from text: String) -> Date? {
            lock.withLock { formatter.date(from: text) }
        }
    }

    private static let timestamp = Timestamp()

    public static func rfc3339(_ date: Date) -> String {
        timestamp.string(from: date)
    }

    static func date(fromRFC3339 text: String) -> Date? {
        timestamp.date(from: text)
    }
}

/// What a consent store found.
public enum TelemetryConsentLoad: Equatable, Sendable {
    case missing
    case loaded(TelemetryConsent)
    /// A file that cannot be read is left alone and telemetry stays off until the person
    /// changes the setting, which writes a new file.
    case unreadable
}

public protocol TelemetryConsentStore: Sendable {
    /// Reads without the writers' lock.
    func load() -> TelemetryConsentLoad
    /// One read-modify-write under the writers' lock. `change` sees what is stored and
    /// returns the record to write, or nil to leave the store as it is. Returns what is
    /// stored afterwards.
    @discardableResult
    func update(_ change: (TelemetryConsentLoad) -> TelemetryConsent?) throws -> TelemetryConsentLoad
}

extension TelemetryConsentStore {
    /// The record to use, creating it on first run (C1: missing file means on, fresh ids,
    /// notice not shown). Nil when an existing record cannot be read; such a record is
    /// never overwritten here.
    public func loadOrCreate(now: Date) -> TelemetryConsent? {
        if case .loaded(let consent) = load() { return consent }
        let stored = try? update { current in
            if case .missing = current { return TelemetryConsent.fresh(now: now) }
            return nil
        }
        if case .loaded(let consent)? = stored { return consent }
        return nil
    }
}

/// `telemetry.json` on disk, written atomically with mode 0600.
public struct TelemetryConsentFile: TelemetryConsentStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    /// `$XDG_CONFIG_HOME/vapor/telemetry.json`, else `~/.config/vapor/telemetry.json`
    /// (on macOS too, to match the CLI).
    public static func defaultURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL {
        let base: URL
        if let xdg = environment["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            base = home.appendingPathComponent(".config", isDirectory: true)
        }
        return base.appendingPathComponent("vapor", isDirectory: true).appendingPathComponent("telemetry.json")
    }

    public func load() -> TelemetryConsentLoad {
        guard let data = try? Data(contentsOf: url) else {
            return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing
        }
        guard let consent = try? JSONDecoder().decode(TelemetryConsent.self, from: data),
              consent.schema == 1, !consent.installId.isEmpty, !consent.salt.isEmpty else { return .unreadable }
        return .loaded(consent)
    }

    /// Writers hold an exclusive `flock` on `telemetry.lock` beside the record, so the CLI,
    /// vapord, and the apps never interleave a read-modify-write (C1 amendment).
    @discardableResult
    public func update(_ change: (TelemetryConsentLoad) -> TelemetryConsent?) throws -> TelemetryConsentLoad {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lockPath = directory.appendingPathComponent("telemetry.lock").path
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw CocoaError(.fileLocking) }
        }
        defer { flock(descriptor, LOCK_UN) }
        let current = load()
        guard let next = change(current) else { return current }
        try write(next)
        return .loaded(next)
    }

    private func write(_ consent: TelemetryConsent) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(consent)
        data.append(0x0A)
        let temporary = directory.appendingPathComponent(".telemetry.json.\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temporary)
            } else {
                try fm.moveItem(at: temporary, to: url)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }
}

/// The same record in `UserDefaults`, for Vapor for iOS.
public struct TelemetryConsentDefaults: TelemetryConsentStore, @unchecked Sendable {
    public static let key = "vapor.telemetry.consent"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func load() -> TelemetryConsentLoad {
        guard let data = defaults.data(forKey: Self.key) else { return .missing }
        guard let consent = try? JSONDecoder().decode(TelemetryConsent.self, from: data) else { return .unreadable }
        return .loaded(consent)
    }

    @discardableResult
    public func update(_ change: (TelemetryConsentLoad) -> TelemetryConsent?) throws -> TelemetryConsentLoad {
        // One app process owns these defaults; there is no other writer to lock out.
        let current = load()
        guard let next = change(current) else { return current }
        defaults.set(try JSONEncoder().encode(next), forKey: Self.key)
        return .loaded(next)
    }
}

/// Why nothing is being sent. `nil` from `TelemetryGate.block` means events may be sent.
public enum TelemetryBlock: String, Equatable, Sendable {
    case unreadableConsent = "unreadable_consent"
    case continuousIntegration = "ci"
    case disabledByPerson = "disabled"
    case managedPolicy = "managed_policy"
    case remoteDisabled = "remote_disabled"
    case noticePending = "notice_pending"
    case unofficialBuild = "unofficial_build"
    case sampledOut = "sampled_out"
    case doNotTrack = "do_not_track"
    case environmentDisabled = "env_disabled"
}

/// The facts about this process that decide whether telemetry may run (C1 overrides).
public struct TelemetryEnvironment: Equatable, Sendable {
    public var variables: [String: String]
    public var isOfficialBuild: Bool
    /// macOS managed preference `town.vapor` `DisableTelemetry=true`.
    public var managedDisabled: Bool

    public init(variables: [String: String], isOfficialBuild: Bool, managedDisabled: Bool) {
        self.variables = variables
        self.isOfficialBuild = isOfficialBuild
        self.managedDisabled = managedDisabled
    }

    /// `VAPOR_TELEMETRY_DEBUG=1`: print each event, send nothing.
    public var isDebugPrinting: Bool { Self.truthy(variables["VAPOR_TELEMETRY_DEBUG"]) }

    /// An override that turns telemetry off whatever the consent file says.
    public var override: TelemetryBlock? {
        if Self.truthy(variables["VAPOR_TELEMETRY_DISABLED"]) { return .environmentDisabled }
        if Self.truthy(variables["DO_NOT_TRACK"]) { return .doNotTrack }
        if variables["CI"] != nil { return .continuousIntegration }
        if managedDisabled { return .managedPolicy }
        if !isOfficialBuild { return .unofficialBuild }
        return nil
    }

    /// Any non-empty value other than `0` or `false`.
    static func truthy(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return false }
        return !["0", "false"].contains(value.lowercased())
    }
}

public enum TelemetryGate {
    /// Order matters only for the reason shown: every check must pass for an event to be sent.
    /// The app's own notice counts as shown only when the shared record says so too.
    public static func block(consent: TelemetryConsent?, environment: TelemetryEnvironment,
                             appNoticeShown: Bool, remote: TelemetryRemoteConfig?) -> TelemetryBlock? {
        if let override = environment.override { return override }
        guard let consent else { return .unreadableConsent }
        if !consent.enabled { return .disabledByPerson }
        if !consent.hasSeenNotice || !appNoticeShown { return .noticePending }
        if let remote {
            if !remote.enabled { return .remoteDisabled }
            if !remote.includes(salt: consent.salt) { return .sampledOut }
        }
        return nil
    }
}

/// `GET https://vapor.town/t/config` (C3). Cached for a day; a failed fetch changes nothing.
public struct TelemetryRemoteConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var sampleRate: Double

    public init(enabled: Bool, sampleRate: Double) {
        self.enabled = enabled
        self.sampleRate = sampleRate
    }

    enum CodingKeys: String, CodingKey { case enabled, sampleRate }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        sampleRate = try container.decodeIfPresent(Double.self, forKey: .sampleRate) ?? 1
    }

    /// A stable per-install choice, so one install is either sampled in or out.
    public func includes(salt: String) -> Bool {
        guard sampleRate < 1 else { return true }
        guard sampleRate > 0 else { return false }
        let first = TelemetryHash.sha256(TelemetryHash.bytes(fromHex: salt) + Array("sample".utf8))[0]
        return Double(first) / 256 < sampleRate
    }
}
