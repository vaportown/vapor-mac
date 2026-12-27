// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The client apps that send events (C2 `app`).
public enum TelemetryApp: String, Sendable, CaseIterable {
    case vaporMac = "vapor-mac"
    case vaporIOS = "vapor-ios"
}

public enum TelemetryChannel: String, Sendable { case stable, beta, dev }

public enum TelemetryInstallMethod: String, Sendable, CaseIterable {
    case script, brew, npm, pip, dmg, sparkle, appstore, testflight, source, unknown

    public static func phone(receipt: String?) -> Self {
        switch receipt {
        case "sandboxReceipt": .testflight
        case "receipt": .appstore
        default: .unknown
        }
    }
}

/// Features the apps report with `feature_used`. Enumerated so no free text can travel.
public enum TelemetryFeature: String, Sendable, CaseIterable {
    case dispatch
    case dictation
    case openInRex = "open_in_rex"
    case mainWindow = "main_window"
    case browserOpen = "browser_open"
    case daemonUpdate = "daemon_update"
    case iosPairStarted = "ios_pair_started"
    case iosPairReady = "ios_pair_ready"
    case iosPairFailed = "ios_pair_failed"
    case iosRecovered = "ios_recovered"
    case iosReplySent = "ios_reply_sent"
    case iosReplyFailed = "ios_reply_failed"
    case iosReplyUnknown = "ios_reply_unknown"

    // spec[impl telemetry.event.enumerated]
    public static func acceptedDispatch(current: Bool, preview: Bool, recheck: Bool) -> Self? {
        current && !preview && !recheck ? .dispatch : nil
    }

    public static func openedWindow(wasVisible: Bool, visible: Bool) -> Self? {
        !wasVisible && visible ? .mainWindow : nil
    }

    public static func reply(_ phase: PairedInputEditor.Phase) -> Self {
        switch phase {
        case .submitted: .iosReplySent
        case .expired, .refused, .cancelled: .iosReplyFailed
        case .unknown, .queued: .iosReplyUnknown
        }
    }
}

/// One recovery needs an interrupted feed followed by a fresh list of sessions.
/// A connection callback or a cached list cannot confirm recovery.
public struct PhoneRecovery: Sendable {
    private var waiting = false
    public init() {}
    public mutating func interrupted() { waiting = true }
    public mutating func confirmedList() -> TelemetryFeature? {
        defer { waiting = false }
        return waiting ? .iosRecovered : nil
    }
}

public enum TelemetryUpdateCheckResult: String, Sendable, CaseIterable {
    case current, available, blocked, error
}

/// One frame of a scrubbed stack: a module name and a function or offset, never a path.
public struct TelemetryStackFrame: Equatable, Sendable {
    public var module: String?
    public var function: String?
    /// Offset into the module's text segment, for symbolication against the build's dSYM.
    public var offset: UInt64?
    public var binaryUUID: String?
    public var inApp: Bool

    public init(module: String?, function: String?, offset: UInt64? = nil, binaryUUID: String? = nil, inApp: Bool) {
        self.module = module
        self.function = function
        self.offset = offset
        self.binaryUUID = binaryUUID
        self.inApp = inApp
    }
}

/// A crash or hang reported on the next launch (C2 `$exception`).
public struct TelemetryException: Equatable, Sendable {
    public var type: String
    public var value: String
    public var frames: [TelemetryStackFrame]
    public var handled: Bool
    public var crashAppVersion: String

    public init(type: String, value: String, frames: [TelemetryStackFrame], handled: Bool, crashAppVersion: String) {
        self.type = TelemetryScrubber.scrub(type, limit: 128)
        self.value = TelemetryScrubber.scrub(value)
        self.frames = Array(frames.prefix(64)).map { frame in
            var frame = frame
            frame.module = frame.module.map { TelemetryScrubber.moduleName($0) }
            frame.function = frame.function.map { TelemetryScrubber.scrub($0, limit: 256) }
            return frame
        }
        self.handled = handled
        self.crashAppVersion = TelemetryVersion.sanitized(crashAppVersion)
    }

    /// Groups the same crash across launches: the type and the first in-app frames.
    public var fingerprint: String {
        let inApp = frames.filter(\.inApp)
        let top = (inApp.isEmpty ? frames : inApp).prefix(5).map { frame in
            "\(frame.module ?? "?")!\(frame.function ?? frame.offset.map { String($0, radix: 16) } ?? "?")"
        }
        return String(TelemetryHash.hex(TelemetryHash.sha256(Array(([type] + top).joined(separator: "|").utf8))).prefix(32))
    }
}

/// Every event Vapor for Mac and Vapor for iOS can send. The cases are the C2 allowlist for
/// client apps; there is no way to build an event with another name or free-text values.
public enum TelemetryEvent: Equatable, Sendable {
    case installFirstRun
    case appDailyActive
    case featureUsed(TelemetryFeature)
    case updateChecked(TelemetryUpdateCheckResult)
    case updateApplied(from: String, to: String, method: TelemetryInstallMethod)
    case accountSignedIn
    case accountSignedOut
    case identify(anonDistinctId: String)
    case exception(TelemetryException)

    /// The full C2 list of client event names, including those only the CLI and vapord send.
    public static let allowedNames: Set<String> = [
        "install_first_run", "app_daily_active", "command_run", "feature_used", "update_checked",
        "update_applied", "session_started", "rotation_performed", "account_signed_in",
        "account_signed_out", "$identify", "$exception",
    ]

    /// Event-specific properties each event may carry, on top of `TelemetryCommon.keys`.
    public static let allowedProperties: [String: Set<String>] = [
        "install_first_run": [], "app_daily_active": [], "feature_used": ["feature"],
        "update_checked": ["result"], "update_applied": ["from_version", "to_version", "method"],
        "account_signed_in": [], "account_signed_out": [], "$identify": ["$anon_distinct_id"],
        "$exception": ["$exception_list", "$exception_fingerprint", "crash_app_version", "handled"],
    ]

    public var name: String {
        switch self {
        case .installFirstRun: "install_first_run"
        case .appDailyActive: "app_daily_active"
        case .featureUsed: "feature_used"
        case .updateChecked: "update_checked"
        case .updateApplied: "update_applied"
        case .accountSignedIn: "account_signed_in"
        case .accountSignedOut: "account_signed_out"
        case .identify: "$identify"
        case .exception: "$exception"
        }
    }

    public var properties: [String: JSONValue] {
        switch self {
        case .installFirstRun, .appDailyActive, .accountSignedIn, .accountSignedOut:
            return [:]
        case .featureUsed(let feature):
            return ["feature": .string(feature.rawValue)]
        case .updateChecked(let result):
            return ["result": .string(result.rawValue)]
        case .updateApplied(let from, let to, let method):
            return ["from_version": .string(TelemetryVersion.sanitized(from)),
                    "to_version": .string(TelemetryVersion.sanitized(to)),
                    "method": .string(method.rawValue)]
        case .identify(let anon):
            return ["$anon_distinct_id": .string(anon)]
        case .exception(let exception):
            let frames: [JSONValue] = exception.frames.map { frame in
                var object: [String: JSONValue] = ["in_app": .bool(frame.inApp), "platform": .string("native")]
                if let module = frame.module { object["module"] = .string(module) }
                if let function = frame.function { object["function"] = .string(function) }
                if let offset = frame.offset { object["instruction_addr"] = .string("0x" + String(offset, radix: 16)) }
                if let uuid = frame.binaryUUID { object["binary_uuid"] = .string(uuid) }
                return .object(object)
            }
            let entry: JSONValue = .object([
                "type": .string(exception.type),
                "value": .string(exception.value),
                "mechanism": .object(["handled": .bool(exception.handled), "synthetic": .bool(false)]),
                "stacktrace": .object(["type": .string("raw"), "frames": .array(frames)]),
            ])
            return [
                "$exception_list": .array([entry]),
                "$exception_fingerprint": .string(exception.fingerprint),
                "crash_app_version": .string(exception.crashAppVersion),
                "handled": .bool(exception.handled),
            ]
        }
    }
}

/// C2 common properties.
public struct TelemetryCommon: Equatable, Sendable {
    public static let keys: Set<String> = [
        "app", "app_version", "build", "channel", "os", "os_version", "arch", "install_method",
        "schema_v", "$process_person_profile",
    ]

    public var app: TelemetryApp
    public var appVersion: String
    public var build: String
    public var channel: TelemetryChannel
    public var os: String
    public var osVersion: String
    public var arch: String
    public var installMethod: TelemetryInstallMethod

    public init(app: TelemetryApp, appVersion: String, build: String, channel: TelemetryChannel, os: String,
                osVersion: String, arch: String, installMethod: TelemetryInstallMethod) {
        self.app = app
        self.appVersion = TelemetryVersion.sanitized(appVersion)
        self.build = build.allSatisfy(\.isNumber) && !build.isEmpty ? build : "unknown"
        self.channel = channel
        self.os = os
        self.osVersion = osVersion
        self.arch = arch
        self.installMethod = installMethod
    }

    /// This process: version from `VaporMacVersion`, OS version reduced to major.minor.
    public static func current(app: TelemetryApp, installMethod: TelemetryInstallMethod,
                               version: String = VaporMacVersion.current,
                               build: String = VaporMacVersion.buildNumber) -> TelemetryCommon {
        #if DEBUG
        let channel = TelemetryChannel.dev
        #else
        let channel: TelemetryChannel = version.contains("-") || installMethod == .testflight ? .beta : .stable
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let osName = "ios"
        #elseif os(macOS)
        let osName = "macos"
        #else
        let osName = "linux"
        #endif
        #if arch(arm64)
        let arch = "aarch64"
        #else
        let arch = "x86_64"
        #endif
        return TelemetryCommon(app: app, appVersion: version, build: build, channel: channel, os: osName,
                               osVersion: "\(os.majorVersion).\(os.minorVersion)", arch: arch, installMethod: installMethod)
    }

    func properties(identified: Bool) -> [String: JSONValue] {
        [
            "app": .string(app.rawValue), "app_version": .string(appVersion), "build": .string(build),
            "channel": .string(channel.rawValue), "os": .string(os), "os_version": .string(osVersion),
            "arch": .string(arch), "install_method": .string(installMethod.rawValue), "schema_v": .int(1),
            "$process_person_profile": .bool(identified),
        ]
    }
}

/// One event as it goes over the wire, in PostHog's batch format.
public struct TelemetryEnvelope: Codable, Equatable, Sendable {
    public var event: String
    public var distinctId: String
    public var uuid: String
    public var timestamp: String
    public var properties: [String: JSONValue]
    /// Send attempts so far; local only, never encoded on the wire.
    public var attempts: Int

    enum CodingKeys: String, CodingKey {
        case event, uuid, timestamp, properties, attempts
        case distinctId = "distinct_id"
    }

    public init(event: TelemetryEvent, distinctId: String, common: TelemetryCommon, identified: Bool, at date: Date) {
        self.event = event.name
        self.distinctId = distinctId
        self.uuid = UUID().uuidString.lowercased()
        self.timestamp = TelemetryConsent.rfc3339(date)
        self.properties = common.properties(identified: identified).merging(event.properties) { _, new in new }
        self.attempts = 0
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        event = try container.decode(String.self, forKey: .event)
        distinctId = try container.decode(String.self, forKey: .distinctId)
        uuid = try container.decode(String.self, forKey: .uuid)
        timestamp = try container.decode(String.self, forKey: .timestamp)
        properties = try container.decode([String: JSONValue].self, forKey: .properties)
        attempts = try container.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
    }

    /// The wire form: the spool's local `attempts` counter stays behind.
    var wire: [String: JSONValue] {
        ["event": .string(event), "distinct_id": .string(distinctId), "uuid": .string(uuid),
         "timestamp": .string(timestamp), "properties": .object(properties)]
    }

    public static func batchBody(_ envelopes: [TelemetryEnvelope]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(["batch": JSONValue.array(envelopes.map { .object($0.wire) })])
    }
}

enum TelemetryVersion {
    /// A semantic version, or `unknown`: version properties never carry other text.
    static func sanitized(_ value: String) -> String {
        let trimmed = value.hasPrefix("v") ? String(value.dropFirst()) : value
        guard trimmed.utf8.count <= 64,
              trimmed.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?/#) != nil else { return "unknown" }
        return trimmed
    }
}
