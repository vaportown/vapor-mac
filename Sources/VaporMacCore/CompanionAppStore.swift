import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What Vapor for iOS may say about buying Vapor Pro. The App Store build sells nothing:
/// a person signs in with an account that already has Cloud Relay. Only the United States
/// storefront may link out to vapor.town to subscribe, and vapor.town can turn that link
/// off with `iosPurchaseLinkEnabled` in the update-check response.
public enum CompanionStorePolicy {
    /// StoreKit `Storefront.countryCode` values (ISO 3166-1 alpha-3) that may show the link-out.
    public static let linkOutStorefronts: Set<String> = ["USA"]
    /// Where the United States link-out goes. It opens in Safari, never inside the app.
    public static let subscribeURL = RelayConnectionMode.defaultPricingURL
    public static let subscribeTitle = "Subscribe on vapor.town"
    /// Shown in every storefront when the signed-in account has no Cloud Relay.
    public static let noAccessMessage = "This account doesn't include Cloud Relay."
    /// Shown under the sign-in button. It names no plan, price, or place to buy.
    public static let signInFooter = "Sign in with the Vapor account you use on your Mac."

    /// The link-out to show, or nil. An unknown storefront shows nothing.
    public static func purchaseLink(storefrontCountryCode: String?, remoteEnabled: Bool) -> URL? {
        guard remoteEnabled, let code = storefrontCountryCode?.trimmingCharacters(in: .whitespaces).uppercased(),
              linkOutStorefronts.contains(code) else { return nil }
        return subscribeURL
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
    public var iosPurchaseLinkEnabled: Bool?

    public init(minSupported: String? = nil, iosPurchaseLinkEnabled: Bool? = nil) {
        self.minSupported = minSupported
        self.iosPurchaseLinkEnabled = iosPurchaseLinkEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        minSupported = try? container.decodeIfPresent(String.self, forKey: .minSupported)
        iosPurchaseLinkEnabled = try? container.decodeIfPresent(Bool.self, forKey: .iosPurchaseLinkEnabled)
    }

    enum CodingKeys: String, CodingKey { case minSupported, iosPurchaseLinkEnabled }

    /// A missing key keeps the link-out on.
    public var purchaseLinkEnabled: Bool { iosPurchaseLinkEnabled ?? true }

    public func requiresUpdate(current: String) -> Bool {
        guard let minSupported else { return false }
        return CompanionVersion.isBelow(current, minimum: minSupported)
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

    public private(set) var phase: Phase = .idle
    public private(set) var accountEmail: String?
    public var typedEmail = ""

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
        if case VaporClientError.unauthorized = error {
            phase = .signedOut
        } else {
            phase = .failed(error.localizedDescription)
        }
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
