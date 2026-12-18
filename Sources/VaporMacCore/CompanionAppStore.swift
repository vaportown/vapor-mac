// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One billing request at a time per pairing. A relay denial, a new
/// pairing, or leaving the foreground invalidates outstanding replies.
/// spec[impl ui.empty.next-action]
public struct CompanionAccessCheck: Sendable {
    public enum Phase: Equatable, Sendable { case idle, checking, denied, unavailable }
    public enum Action: Equatable, Sendable { case deny, reconnect, keepConnection }
    public enum Plan: String, Sendable {
        case checking = "Checking…"
        case unavailable = "Unavailable"
        case free = "Free"
        case pro = "Vapor Pro"
        case inactive = "Vapor Pro inactive"
    }
    public private(set) var phase: Phase = .idle
    private var request: UUID?
    private var pushRequest: UUID?

    public init() {}

    /// A missing check is not evidence of a free plan. A relay denial
    /// also supersedes a previously active subscription.
    public func plan(_ status: CloudBillingStatus?, blocked: Bool) -> Plan {
        if phase == .checking { return .checking }
        guard phase != .unavailable, let status else { return .unavailable }
        if status.plan == "free" { return .free }
        if status.plan == "pro", !status.active { return .inactive }
        return status.isPro && !blocked && phase != .denied ? .pro : .unavailable
    }

    /// Foreground refresh and APNs can register the same device token concurrently.
    /// Only the latest reply in this access visit can update the device or deny access.
    public mutating func beginPushRegistration() -> UUID {
        let id = UUID()
        pushRequest = id
        return id
    }

    public mutating func finishPushRegistration(_ id: UUID) -> Bool {
        guard pushRequest == id else { return false }
        pushRequest = nil
        return true
    }

    public mutating func begin() -> UUID? {
        guard request == nil else { return nil }
        request = UUID()
        phase = .checking
        return request
    }

    public mutating func finish(_ id: UUID, status: CloudBillingStatus, blocked: Bool) -> Action? {
        guard id == request else { return nil }
        guard status.isPro else {
            deny()
            return .deny
        }
        request = nil
        pushRequest = nil
        phase = .idle
        return blocked ? .reconnect : .keepConnection
    }

    public mutating func deny() {
        request = nil
        pushRequest = nil
        phase = .denied
    }

    public mutating func fail(_ id: UUID) -> Bool {
        guard id == request else { return false }
        request = nil
        phase = .unavailable
        return true
    }
}

/// A saved session remains browsable when its Mac stops reporting activity.
/// spec[impl approval-request.left-needs-you]
public struct CompanionSessionActivity {
    private let state: PoolState?

    public init(_ state: PoolState, hasSessionList: Bool) {
        self.state = hasSessionList ? state : nil
    }

    public func isCurrent(_ task: TaskRecord) -> Bool {
        state?.uniqueHost(task.hostId)?.online == true
    }

    public struct Switch: Identifiable, Equatable, Sendable {
        public let id: UInt64
        public let label: String
    }

    /// Relay receipts omit the reason. Show only known provider names, never
    /// routing identifiers, login labels, or text copied from a terminal.
    // spec[impl session.timeline.one-across-harnesses]
    public func switches(for task: TaskRecord) -> [Switch] {
        guard let state, isCurrent(task), let host = task.hostId,
              state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, host),
              let key = SessionKey(task: task), let receipts = state.activity.switches[key],
              var destination = task.accountId, !destination.isEmpty else { return [] }
        // A hostless event is safe to match on a local Mac only. A second row
        // with the same wrapper also makes the receipt ambiguous on a phone.
        var rows = state.tasks.lazy.filter {
            SessionIdentity.same($0.hostId, host) && SessionIdentity.same($0.sessionId, key.sessionId)
        }.makeIterator()
        guard let row = rows.next(), rows.next() == nil, row.hasSameArchiveBinding(as: task),
              row.provider == task.provider, SessionIdentity.same(row.accountId, destination) else { return [] }
        var result: [Switch] = []
        var provider = task.provider
        var through = UInt64.max
        for receipt in receipts.sorted(by: { $0.swapEpoch > $1.swapEpoch }) {
            guard receipt.committedAtSecs >= task.createdAtSecs, receipt.committedAtSecs <= through,
                  SessionIdentity.same(receipt.toAccount, destination), receipt.toProvider == provider,
                  !receipt.fromAccount.isEmpty, !SessionIdentity.same(receipt.fromAccount, destination) else { break }
            if case .unknown = provider { break }
            var sources = state.accounts.lazy.filter {
                SessionIdentity.same($0.hostId ?? $0.pinnedHost, host) &&
                    SessionIdentity.same($0.id, receipt.fromAccount)
            }.makeIterator()
            guard let source = sources.next(), sources.next() == nil else {
                result.append(Switch(id: receipt.swapEpoch, label: "Continued on " + provider.displayName))
                break
            }
            if case .unknown = source.provider { break }
            let label = source.provider == provider ? "Switched \(provider.displayName) logins"
                : "Switched from \(source.provider.displayName) to \(provider.displayName)"
            result.append(Switch(id: receipt.swapEpoch, label: label))
            if result.count == 3 { break }
            destination = receipt.fromAccount
            provider = source.provider
            through = receipt.committedAtSecs
        }
        return result
    }

    public var counts: (sessions: Int, needsYou: Int) {
        guard let state else { return (0, 0) }
        var sessions = 0, needsYou = 0
        for task in state.filteredTasks where task.state.isActive && isCurrent(task) {
            sessions += 1
            if task.needsYou { needsYou += 1 }
        }
        return (sessions, needsYou)
    }

    public struct Section: Identifiable {
        public let id: TaskSection?
        public let rows: [TaskRecord]
        public var title: String {
            guard let id else { return "Updates paused" }
            return TaskPresentation.header(for: id, count: rows.count)
        }
    }

    /// Keep the SDK's search results and row order within each section.
    public func sections(_ groups: TaskGroups) -> [Section] {
        var sections: [Section] = []
        var paused: [TaskRecord] = []
        for id in TaskSection.allCases where id != .done {
            var rows: [TaskRecord] = []
            for task in groups.tasks(in: id) {
                if isCurrent(task) { rows.append(task) }
                else { paused.append(task) }
            }
            if !rows.isEmpty { sections.append(Section(id: id, rows: rows)) }
        }
        if !paused.isEmpty { sections.append(Section(id: nil, rows: paused)) }
        if !groups.done.isEmpty { sections.append(Section(id: .done, rows: groups.done)) }
        return sections
    }
}

/// Keep saved Macs available for browsing. Sending and quota actions
/// require a current list and an unambiguous destination.
public struct CompanionMacChoices: Sendable {
    public let hosts: [HostSummary]
    public let isCurrent: Bool
    public let hasAmbiguity: Bool
    private let selectedHostId: String?

    public init(_ state: PoolState) {
        isCurrent = state.hasCurrentHosts
        selectedHostId = state.selectedHostId
        var seen = Set<String>(), duplicates = Set<String>()
        for host in state.hosts where host.hostId.isEmpty || !seen.insert(host.identityKey).inserted {
            duplicates.insert(host.identityKey)
        }
        hasAmbiguity = !duplicates.isEmpty
        hosts = duplicates.isEmpty ? state.hosts : state.hosts.filter { !duplicates.contains($0.identityKey) }
    }

    public func host(_ id: String?) -> HostSummary? {
        guard let id else { return nil }
        return hosts.first { SessionIdentity.same($0.hostId, id) }
    }

    public func permits(_ id: String?) -> Bool {
        guard isCurrent else { return false }
        if let id { return host(id)?.online == true }
        return !hasAmbiguity && hosts.contains(where: \.online)
    }

    /// Saved names can keep an interrupted editor in place while the relay reconnects.
    /// Only a fresh list can authorize a read or an interview on the selected Mac.
    public var permitsMissions: Bool { permits(selectedHostId) }

    public func permitsMissionSession(_ id: String?) -> Bool {
        guard let id, selectedHostId == nil || SessionIdentity.same(selectedHostId, id) else { return false }
        return permitsMissions && permits(id)
    }

    /// A Sessions filter can seed a blank draft, but Auto and older drafts
    /// without a destination do not select a computer for a private transcript.
    // spec[impl writing.meeting.recovery]
    public func meetingHost(for draft: PromptDraftBody) -> String? {
        guard let host = draft.destination?.host, permitsMissionSession(host) else { return nil }
        return host
    }
}

/// A missing snapshot says nothing about how many Macs or sessions a person has.
/// Only offer to start work after seeing an online Mac in the selected scope.
/// spec[impl ui.empty.next-action]
public enum CompanionListPlaceholder: Equatable, Sendable {
    public enum List: CaseIterable, Sendable { case sessions, pool, hosts }
    case accessRequired, disconnected, syncing, unpaired, ambiguousMacs
    case offline(canSwitch: Bool)
    case archived, emptySessions, emptyPool

    public init(state: PoolState, list: List, hasArchive: Bool = false) {
        guard !state.subscriptionRequired else { self = .accessRequired; return }
        switch state.connection {
        case .disconnected: self = .disconnected; return
        case .connecting, .reconnecting, .connected(false): self = .syncing; return
        case .connected(true): break
        }
        guard state.hasCurrentHosts else { self = .syncing; return }
        guard !state.hosts.isEmpty else { self = .unpaired; return }
        if list == .sessions && hasArchive { self = .archived; return }
        let choices = CompanionMacChoices(state)
        if choices.hasAmbiguity && choices.host(state.selectedHostId) == nil { self = .ambiguousMacs; return }
        guard list != .hosts else { self = .unpaired; return }
        guard choices.permits(state.selectedHostId) else {
            self = .offline(canSwitch: choices.hosts.contains(where: \.online))
            return
        }
        self = list == .sessions ? .emptySessions : .emptyPool
    }

    /// Restored hosts can say online while the relay reconnects. A
    /// different online Mac cannot stand in for the one the person chose.
    public static func hasOnlineMac(state: PoolState, selectedHostId: String?) -> Bool {
        CompanionMacChoices(state).permits(selectedHostId)
    }
}

/// Keep the destination and the visit that authorized a launch together.
/// A confirmed send can retire its draft even when the session list has changed.
/// spec[impl ui.action.primary]
public struct CompanionLaunchTarget: Sendable {
    public let host: String?
    private let visit: UUID

    public init?(host: String?, state: PoolState, visit: UUID) {
        self.host = host ?? (state.hosts.count == 1 ? state.hosts[0].hostId : nil)
        self.visit = visit
        guard current(in: state, visit: visit) else { return nil }
    }

    public func current(in state: PoolState, visit: UUID) -> Bool {
        self.visit == visit && CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: host)
    }

    /// With automatic placement, a hostless reply must wait for the relay's session list.
    public func publish(_ reply: DispatchResponse, to state: inout PoolState, visit: UUID, nowSecs: UInt64) {
        guard current(in: state, visit: visit), let destination = host ?? reply.task.hostId,
              state.uniqueHost(destination)?.online == true,
              reply.confirmsLaunch(on: destination, allowMissingHost: host != nil) else { return }
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(reply.task), nowSecs: nowSecs, hostId: destination)
    }
}

/// An iPhone talks to a relay. A hostless account cannot identify which
/// Mac should receive a command, even when only one Mac is online.
/// spec[impl ui.action.primary]
public struct CompanionAccountTarget: Sendable {
    public enum Action: Sendable { case hold, unhold, claimReset }

    public let host: String
    private let row: AccountRecord
    private let selection: String?
    private let visit: UUID

    public init?(_ row: AccountRecord, state: PoolState, visit: UUID) {
        guard !row.id.isEmpty, let host = row.hostId ?? row.pinnedHost, !host.isEmpty else { return nil }
        self.host = host
        self.row = row
        self.selection = state.selectedHostId
        self.visit = visit
        guard current(in: state, visit: visit) != nil else { return nil }
    }

    public func current(in state: PoolState, visit: UUID) -> AccountRecord? {
        guard visit == self.visit, SessionIdentity.same(selection, state.selectedHostId),
              selection == nil || SessionIdentity.same(selection, host),
              state.uniqueHost(host)?.online == true else { return nil }
        var rows = state.accounts.lazy.filter {
            SessionIdentity.same($0.id, row.id) && SessionIdentity.same($0.hostId ?? $0.pinnedHost, host)
        }.makeIterator()
        guard let account = rows.next(), rows.next() == nil, account.provider == row.provider,
              SessionIdentity.same(account.provider.rawValue, row.provider.rawValue),
              SessionIdentity.same(account.hostId, row.hostId),
              SessionIdentity.same(account.pinnedHost, row.pinnedHost),
              account.isPreviousLogin == row.isPreviousLogin,
              SessionIdentity.same(account.configDir, row.configDir) else { return nil }
        return account
    }
}

/// An HTTP fallback can supply a complete list while the socket is down.
/// A later row or catalog update can amend that list, never change its date.
/// spec[impl ui.empty.next-action]
public struct CompanionSessionSaves: Sendable {
    public private(set) var receivedTasks = false
    private var listAt: UInt64?

    public init() {}

    public mutating func resetConnection() { listAt = nil }

    public mutating func confirmedAt(for change: SurfaceFrame.Change, update: SurfaceUpdate, now: UInt64) -> UInt64? {
        switch change {
        case .connecting, .connected, .reconnecting, .stopped: resetConnection()
        default: break
        }
        if update.needsBaseline { resetConnection(); return nil }
        // Even a single event supersedes a pending disk read. It cannot
        // certify other rows that came from disk or a previous connection.
        if update.confirmedTasks { receivedTasks = true }
        if update.loadedSessionList { listAt = now }
        return update.confirmedTasks || update.confirmedCatalog ? listAt : nil
    }
}

/// Relay errors and device pairing use the same neutral copy on every storefront.
public enum CompanionStorePolicy {
    public enum AccessFailure: Equatable, Sendable {
        case ignore, expirePairing, restrict(URL?), report
    }

    /// A late reply belongs to the visit that made the request. A Mac can refuse a
    /// single operation with 403 without revoking this device's pairing.
    public static func accessFailure(_ error: Error, current: Bool, relayConnection: Bool) -> AccessFailure {
        guard current else { return .ignore }
        switch error {
        case VaporClientError.unauthorized: return .expirePairing
        case VaporClientError.httpError(statusCode: 403, _) where relayConnection: return .expirePairing
        case VaporClientError.subscriptionRequired(let url, _): return .restrict(url)
        default: return .report
        }
    }

    /// Shown when the signed-in account has no Cloud Relay.
    public static let noAccessMessage = "This vapor.town account doesn't include Cloud Relay."
    /// Shown under the sign-in button. It names no plan, price, or place to buy.
    public static let signInFooter = "Use the same vapor.town account on both devices."

    /// Cloud Relay can show work from a Mac or Linux computer.
    public static let noMacsTitle = "No computers connected yet"
    public static let noMacsMessage = "Install Vapor on your Mac or Linux computer from vapor.town. Use the same Vapor login on both devices to see your sessions."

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
