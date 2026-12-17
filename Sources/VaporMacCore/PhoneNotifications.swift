// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// iOS controls what a person sees. The relay can remember a device even
/// after permission changes, so neither value can stand in for the other.
// spec[impl ui.settings.current]
// spec[impl ui.settings.confirm]
public struct PhoneNotifications: Sendable {
    public enum Access: Equatable, Sendable {
        case notDetermined, denied, authorized(alerts: Bool), provisional, ephemeral, unknown

        public var allowsRegistration: Bool {
            switch self {
            case .authorized, .provisional, .ephemeral: true
            case .notDetermined, .denied, .unknown: false
            }
        }

        public var label: String {
            switch self {
            case .notDetermined: "Not asked"
            case .denied: "Off"
            case .authorized(true): "Allowed"
            case .authorized(false): "Alerts off"
            case .provisional: "Quiet delivery"
            case .ephemeral: "Temporary"
            case .unknown: "Unavailable"
            }
        }
    }

    public enum Action: Sendable { case inspect, connect, allow, retry }
    public enum Registration: Equatable, Sendable {
        case apple(UUID), relay(UUID)
    }
    public enum Next: Equatable, Sendable {
        case requestToken(UUID), register(UUID, token: String)
    }

    public private(set) var access: Access?
    public private(set) var registration: Registration?
    public private(set) var issue: String?
    public private(set) var requesting = false
    private var check: UUID?
    private var connect = false
    private var awaitingDecision = false
    private var deferredToken: String?

    public init() {}

    public var checking: Bool { check != nil }
    public var busy: Bool { checking || registration != nil }
    public func ownsPrompt(_ id: UUID) -> Bool { requesting && check == id }
    public var systemLabel: String {
        if requesting { return "Requesting access…" }
        if checking { return "Checking…" }
        return access?.label ?? "Checking…"
    }

    /// A later inspection replaces the older read, carrying forward a
    /// pending registration. It cannot start a permission request.
    public mutating func begin(_ action: Action) -> UUID? {
        guard !requesting else { return nil }
        switch action {
        case .allow:
            guard !busy, access == .notDetermined else { return nil }
            requesting = true
            awaitingDecision = true
        case .retry:
            guard !busy, access?.allowsRegistration == true else { return nil }
        case .inspect, .connect:
            break
        }
        let id = UUID()
        check = id
        connect = connect || action != .inspect
        return id
    }

    /// Re-read system settings even when the permission call reports an error.
    public mutating func answered(_ id: UUID) -> Bool {
        guard ownsPrompt(id) else { return false }
        requesting = false
        return true
    }

    public mutating func checked(_ id: UUID, access: Access) -> Next? {
        guard check == id, !requesting else { return nil }
        check = nil
        self.access = access
        defer {
            connect = false
            awaitingDecision = false
            deferredToken = nil
        }
        guard access.allowsRegistration else {
            registration = nil
            issue = awaitingDecision && access == .notDetermined
                ? "iOS didn’t confirm notification access. Try again." : nil
            return nil
        }
        if let deferredToken { return receivedToken(deferredToken) }
        guard connect, registration == nil else { return nil }
        issue = nil
        let attempt = UUID()
        registration = .apple(attempt)
        return .requestToken(attempt)
    }

    /// APNs can also deliver a rotated token between registration requests.
    public mutating func receivedToken(_ token: String) -> Next? {
        guard !token.isEmpty else { return nil }
        if checking {
            deferredToken = token
            return nil
        }
        guard access?.allowsRegistration == true else { return nil }
        let id = UUID()
        registration = .relay(id)
        issue = nil
        return .register(id, token: token)
    }

    /// A newer billing check can retire a push request while the same device
    /// is still waiting for confirmation. A replacement registration owns its own result.
    public mutating func unconfirmed(_ relay: UUID) {
        finish(.relay(relay), error: "Couldn’t confirm device registration. Try again.")
    }

    @discardableResult
    public mutating func finish(_ attempt: Registration, error: String? = nil) -> Bool {
        guard registration == attempt else { return false }
        registration = nil
        issue = error
        return true
    }
}
