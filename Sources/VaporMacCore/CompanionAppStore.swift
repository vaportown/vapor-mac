// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A missing snapshot says nothing about how many Macs or sessions a person has.
/// Only offer to start work after seeing an online Mac in the selected scope.
/// spec[impl ui.empty.next-action]
public enum CompanionListPlaceholder: Equatable, Sendable {
    public enum List: CaseIterable, Sendable { case sessions, pool, hosts }
    case accessRequired, disconnected, syncing, unpaired
    case offline(canSwitch: Bool)
    case archived, emptySessions, emptyPool

    public init(state: PoolState, list: List, hasArchive: Bool = false) {
        guard !state.subscriptionRequired else { self = .accessRequired; return }
        switch state.connection {
        case .disconnected: self = .disconnected; return
        case .connecting, .reconnecting, .connected(false): self = .syncing; return
        case .connected(true): break
        }
        guard !state.hosts.isEmpty, list != .hosts else { self = .unpaired; return }
        if list == .sessions && hasArchive { self = .archived; return }
        guard Self.hasOnlineMac(state: state, selectedHostId: state.selectedHostId) else {
            self = .offline(canSwitch: state.hosts.contains(where: \.online))
            return
        }
        self = list == .sessions ? .emptySessions : .emptyPool
    }

    /// Restored hosts can say online while the relay reconnects. A
    /// different online Mac cannot stand in for the one the person chose.
    public static func hasOnlineMac(state: PoolState, selectedHostId: String?) -> Bool {
        guard case .connected(true) = state.connection, !state.subscriptionRequired else { return false }
        return state.hosts.contains {
            $0.online && (selectedHostId == nil || SessionIdentity.same(selectedHostId, $0.hostId))
        }
    }
}

/// Relay errors and device pairing use the same neutral copy on every storefront.
public enum CompanionStorePolicy {
    /// Shown when the signed-in account has no Cloud Relay.
    public static let noAccessMessage = "This vapor.town account doesn't include Cloud Relay."
    /// Shown under the sign-in button. It names no plan, price, or place to buy.
    public static let signInFooter = "Use the vapor.town account you signed in with on your Mac."

    /// The empty state before any Mac is connected: the companion needs Vapor on a Mac.
    public static let noMacsTitle = "No Macs connected yet"
    public static let noMacsMessage = "Install Vapor on your Mac from vapor.town and sign in with the same vapor.town account. Your sessions appear here when the Mac comes online."

    /// True in the App Store build. Every shared view there shows `noAccessMessage` for a 402,
    /// because the relay's own text names a price.
    #if os(iOS)
    public static let isCompanionBuild = true
    #else
    public static let isCompanionBuild = false
    #endif

    /// The text of `VaporClientError.subscriptionRequired`. The companion never shows the
    /// server's message; the Mac shows it when present.
    public static func subscriptionRequiredDescription(serverMessage: String?, companion: Bool = isCompanionBuild) -> String {
        guard !companion, let serverMessage, !serverMessage.isEmpty else { return noAccessMessage }
        return serverMessage
    }

    /// The device sign-in page with `client=ios`, so vapor.town leaves pricing off it.
    public static func deviceSignInURL(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = (parts.queryItems ?? []).filter { $0.name != "client" }
        items.append(URLQueryItem(name: "client", value: "ios"))
        parts.queryItems = items
        return parts.url ?? url
    }
}

/// The fields of `GET /api/update/check?product=vapor-ios` that Vapor for iOS reads.
public struct CompanionUpdatePolicy: Decodable, Equatable, Sendable {
    public var minSupported: String?
    private let iosPurchaseLinkEnabled: Bool

    public init(minSupported: String? = nil) {
        self.minSupported = minSupported
        iosPurchaseLinkEnabled = false
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        minSupported = try? container.decodeIfPresent(String.self, forKey: .minSupported)
        iosPurchaseLinkEnabled = (try? container.decode(Bool.self, forKey: .iosPurchaseLinkEnabled)) == true
    }

    enum CodingKeys: String, CodingKey { case minSupported, iosPurchaseLinkEnabled }

    // spec[impl vapor-pro.ios.us-link-switch] spec[impl vapor-pro.ios.other-storefronts]
    public func portalURL(storefront: String?) -> URL? {
        iosPurchaseLinkEnabled && storefront == "USA" ? CloudBillingStatus.portalURL : nil
    }

    public func requiresUpdate(current: String) -> Bool {
        guard let minSupported else { return false }
        return CompanionVersion.isBelow(current, minimum: minSupported)
    }
}

/// Only the minimum version survives a failed read or an app restart. Use a clock
/// that advances through sleep so a suspended app cannot extend link approval.
// spec[impl vapor-pro.ios.us-link-switch]
public struct CompanionPolicyState: Sendable {
    private static let lifetime: Duration = .seconds(300)
    private var policy: CompanionUpdatePolicy
    private var readingSince: ContinuousClock.Instant?
    public private(set) var nextCheck: ContinuousClock.Instant?

    public init(minSupported: String? = nil) {
        policy = CompanionUpdatePolicy(minSupported: minSupported)
    }

    public var minSupported: String? { policy.minSupported }

    public func requiresUpdate(current: String) -> Bool {
        policy.requiresUpdate(current: current)
    }

    public func portalURL(storefront: String?, at now: ContinuousClock.Instant = ContinuousClock.now) -> URL? {
        guard readingSince == nil, let nextCheck, now < nextCheck else { return nil }
        return policy.portalURL(storefront: storefront)
    }

    /// A tap can bypass the deadline. It cannot borrow or replace an in-flight check.
    public mutating func beginCheck(at now: ContinuousClock.Instant, force: Bool = false) -> Bool {
        guard readingSince == nil else { return false }
        if !force, let nextCheck, now < nextCheck { return false }
        readingSince = now
        return true
    }

    /// Return this read's deadline so a tap can verify it again after StoreKit responds.
    public mutating func finishCheck(_ result: CompanionUpdatePolicy?, at now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard let start = readingSince else { return nil }
        readingSince = nil
        let deadline = start + Self.lifetime
        guard let result, now < deadline else {
            policy = CompanionUpdatePolicy(minSupported: policy.minSupported)
            nextCheck = now + Self.lifetime
            return nil
        }
        policy = result
        nextCheck = deadline
        return deadline
    }
}

/// Dotted release versions such as `0.14.3`. Pre-release and build suffixes are ignored.
public enum CompanionVersion {
    public static func components(_ raw: String) -> [Int]? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") { text.removeFirst() }
        if let cut = text.firstIndex(where: { $0 == "-" || $0 == "+" }) { text = String(text[..<cut]) }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), let value = Int(part), value >= 0 else { return nil }
            numbers.append(value)
        }
        return numbers
    }

    /// True only when both versions parse and `current` is lower. An unreadable version
    /// never blocks the app.
    public static func isBelow(_ current: String, minimum: String) -> Bool {
        guard var lhs = components(current), var rhs = components(minimum) else { return false }
        let width = max(lhs.count, rhs.count)
        lhs += Array(repeating: 0, count: width - lhs.count)
        rhs += Array(repeating: 0, count: width - rhs.count)
        return lhs.lexicographicallyPrecedes(rhs)
    }
}

/// Where the update-required screen sends a person.
public enum CompanionAppStore {
    /// The App Store Connect Apple ID of Vapor for iOS. Set it once the app record exists;
    /// until then the update screen names the App Store without a direct link.
    public static let appID: String? = nil

    public static var updateURL: URL? {
        appID.flatMap { URL(string: "itms-apps://apps.apple.com/app/id\($0)") }
    }
}

/// The in-app Delete account flow: confirm by typing the account email, send it, then
/// sign out on success.
public struct AccountDeletionFlow: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case confirming
        case deleting
        case failed(String)
        /// The account is gone; the app clears its token and returns to sign-in.
        case deleted
        /// The device token no longer works; the app clears it and asks to sign in again.
        case signedOut
    }

    public static let deletedNotice = "Your vapor.town account was deleted."
    public static let signInExpiredNotice = "Your sign-in expired. Sign in again to reconnect."
    public static let possiblyDeletedNotice = "This iPhone was signed out. Your vapor.town account may already be deleted."

    public private(set) var phase: Phase = .idle
    public private(set) var accountEmail: String?
    public var typedEmail = ""
    /// An earlier request got no answer, so vapor.town may have deleted the account already.
    public private(set) var earlierAttemptUnanswered = false

    public init() {}

    public mutating func begin(accountEmail: String?) {
        guard phase != .deleting else { return }
        self.accountEmail = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        typedEmail = ""
        phase = .confirming
    }

    public mutating func cancel() {
        guard phase != .deleting else { return }
        typedEmail = ""
        phase = .idle
    }

    static func normalized(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The typed email matches the account, or looks like an email when the app never
    /// learned the account email (vapor.town checks it either way).
    public var canSubmit: Bool {
        switch phase {
        case .confirming, .failed: break
        default: return false
        }
        let typed = Self.normalized(typedEmail)
        guard !typed.isEmpty else { return false }
        if let accountEmail, !accountEmail.isEmpty { return typed == Self.normalized(accountEmail) }
        return typed.contains("@")
    }

    /// Moves to `deleting` and returns the `confirm` value to send, or nil when it may not send.
    public mutating func submit() -> String? {
        guard canSubmit else { return nil }
        phase = .deleting
        return typedEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Records the answer to `DELETE /api/account`.
    public mutating func finish(error: Error?) {
        guard phase == .deleting else { return }
        guard let error else {
            phase = .deleted
            return
        }
        switch error {
        case VaporClientError.unauthorized:
            phase = .signedOut
        case let failure as VaporClientError where failure.isTemporaryTransportFailure || failure.isGatewayTimeout:
            earlierAttemptUnanswered = true
            phase = .failed("vapor.town did not answer. Check your connection and try again.")
        case is URLError:
            earlierAttemptUnanswered = true
            phase = .failed("vapor.town did not answer. Check your connection and try again.")
        case VaporClientError.httpError(let status, let message):
            phase = .failed(Self.failureText(status: status, message: message))
        default:
            phase = .failed(error.localizedDescription)
        }
    }

    /// What to show after signing out because the token stopped working.
    public var signedOutNotice: String {
        earlierAttemptUnanswered ? Self.possiblyDeletedNotice : Self.signInExpiredNotice
    }

    /// A short server message is shown as is; an HTML page, a long body, or nothing reads generic.
    static func failureText(status: Int, message: String) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 200, !text.contains("<"), !text.contains("{") else {
            return "vapor.town could not finish the deletion (HTTP \(status)). Try again later."
        }
        return text
    }
}

extension VaporClient {
    /// `DELETE https://vapor.town/api/account` with the device token and `{ "confirm": <email> }`.
    public func buildDeleteCloudAccountRequest(confirmEmail: String, token: String) throws -> URLRequest {
        struct Body: Encodable { let confirm: String }
        return try buildCloudRequest(method: "DELETE", path: "/api/account", bearerToken: token,
                                     body: JSONEncoder().encode(Body(confirm: confirmEmail)))
    }

    /// `GET https://vapor.town/api/update/check` for Vapor for iOS. It carries no token.
    public func buildCompanionUpdateCheckRequest(version: String, install: String) throws -> URLRequest {
        var request = try buildCloudRequest(method: "GET", path: "/api/update/check", bearerToken: "")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.httpShouldHandleCookies = false
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw VaporClientError.invalidURL
        }
        parts.queryItems = [
            URLQueryItem(name: "product", value: "vapor-ios"),
            URLQueryItem(name: "version", value: version),
            URLQueryItem(name: "channel", value: "stable"),
            URLQueryItem(name: "os", value: "ios"),
            URLQueryItem(name: "arch", value: "aarch64"),
            URLQueryItem(name: "install", value: install),
        ]
        request.url = parts.url
        return request
    }

    #if os(macOS) || os(iOS)
    public func deleteCloudAccount(confirmEmail: String, token: String) async throws {
        _ = try await executeRaw(buildDeleteCloudAccountRequest(confirmEmail: confirmEmail, token: token))
    }

    public func fetchCompanionUpdatePolicy(version: String, install: String) async throws -> CompanionUpdatePolicy {
        let data = try await executeRaw(buildCompanionUpdateCheckRequest(version: version, install: install), responseLimit: 64 * 1024)
        return try JSONDecoder().decode(CompanionUpdatePolicy.self, from: data)
    }
    #endif
}
