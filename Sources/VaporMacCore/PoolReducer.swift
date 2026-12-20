// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// Live connection state to `vapord`.
public enum ConnectionState: Equatable, Hashable, Sendable {
    case disconnected
    case connecting
    case connected(hasInitialSnapshot: Bool)
    case reconnecting(attempt: Int, nextRetrySecs: Double)
}

/// High-level menu bar status indicator derived from `PoolState`.
public enum PoolBadgeState: Equatable, Hashable, Sendable {
    case offline
    case healthy
    /// This many sessions are stopped on a request only a person can answer.
    case needsYou(count: Int)
}

/// Parsed `vapord` endpoint supporting HTTP, WebSocket, and Unix domain sockets.
public struct DaemonEndpoint: Equatable, Hashable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case tcp(scheme: String, host: String, port: Int?)
        case unixSocket(path: String)
    }

    public let rawString: String
    public let kind: Kind

    public static let defaultLocal = DaemonEndpoint.parse("http://127.0.0.1:7845")!

    /// Parses `http://host:port`, `https://host:port`, `ws://host:port`, `wss://host:port`, or `unix:///path`.
    public static func parse(_ raw: String) -> DaemonEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.lowercased().hasPrefix("unix://") {
            let path = String(trimmed.dropFirst("unix://".count))
            guard path.hasPrefix("/"), path.count > 1 else { return nil }
            return DaemonEndpoint(rawString: trimmed, kind: .unixSocket(path: path))
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }

        if let port = components.port, !(1...65535).contains(port) {
            return nil
        }

        return DaemonEndpoint(
            rawString: trimmed,
            kind: .tcp(scheme: scheme, host: host, port: components.port)
        )
    }

    /// True if the endpoint targets localhost loopback (`127.0.0.1`, `localhost`, `::1`) or a local Unix socket.
    public var isLocalLoopback: Bool {
        switch kind {
        case .unixSocket:
            return true
        case .tcp(_, let host, _):
            let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1"
        }
    }

    /// Unix socket path if this endpoint uses `unix:///...`, otherwise `nil`.
    public var unixSocketPath: String? {
        if case .unixSocket(let path) = kind {
            return path
        }
        return nil
    }

    /// Derived HTTP(S) base URL (e.g. `http://127.0.0.1:7780`), or `nil` for Unix sockets.
    public var httpBaseURL: URL? {
        guard case .tcp(let scheme, let host, let port) = kind else { return nil }
        var components = URLComponents()
        components.scheme = (scheme == "https" || scheme == "wss") ? "https" : "http"
        components.host = host
        components.port = port
        return components.url
    }

    /// Derived WebSocket events URL (e.g. `ws://127.0.0.1:7780/v1/events`), or `nil` for Unix sockets.
    public var wsEventsURL: URL? {
        guard case .tcp(let scheme, let host, let port) = kind else { return nil }
        var components = URLComponents()
        components.scheme = (scheme == "https" || scheme == "wss") ? "wss" : "ws"
        components.host = host
        components.port = port
        components.path = "/v1/events"
        return components.url
    }
}

/// Pure notification intent emitted by `PoolReducer` for the macOS app shell to deliver.
public struct NotificationIntent: Equatable, Hashable, Sendable {
    public let identifier: String
    public let title: String
    public let body: String
    public let category: String
    public let accountId: String

    public init(
        identifier: String,
        title: String,
        body: String,
        category: String,
        accountId: String = ""
    ) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.category = category
        self.accountId = accountId
    }
}

/// Cooldown and deduplication policy for user-facing notifications.
public struct NotificationPolicy: Equatable, Sendable {
    public static let needsYouCategory = "needs_you"
    public static let limitHitCategory = "limit_hit"
    public static let resetEligibleCategory = "reset_eligible"
    public static let handoffCommittedCategory = "handoff_committed"

    public static let needsYouCooldownSecs: UInt64 = 20
    public static let limitHitCooldownSecs: UInt64 = 60
    public static let resetEligibleCooldownSecs: UInt64 = 300
    public static let handoffCommittedCooldownSecs: UInt64 = 5

    public struct CooldownKey: Equatable, Hashable, Sendable {
        public let category: String
        public let accountId: String

        fileprivate let identity: String

        public init(category: String, accountId: String, hostId: String? = nil) {
            self.category = category
            self.accountId = accountId
            self.identity = Self.key(accountId, host: hostId)
        }

        /// Keep local notification IDs such as limit_hit:claude:work stable.
        /// Reserve % for host-scoped or byte-distinct keys.
        fileprivate static func key(_ id: String, host: String?) -> String {
            if host == nil, id.utf8.allSatisfy({ $0 < 128 && $0 != 37 }) { return id }
            return "%" + SessionIdentity.key(host: host, id: id)
        }
    }

    public private(set) var lastEmittedAt: [CooldownKey: UInt64]
    public private(set) var seenHandoffKeys: Set<String>

    public init(
        lastEmittedAt: [CooldownKey: UInt64] = [:],
        seenHandoffKeys: Set<String> = []
    ) {
        self.lastEmittedAt = lastEmittedAt
        self.seenHandoffKeys = seenHandoffKeys
    }

    public static func cooldownSecs(for category: String) -> UInt64 {
        switch category {
        case needsYouCategory:
            return needsYouCooldownSecs
        case limitHitCategory:
            return limitHitCooldownSecs
        case resetEligibleCategory:
            return resetEligibleCooldownSecs
        case handoffCommittedCategory:
            return handoffCommittedCooldownSecs
        default:
            return 60
        }
    }

    /// Evaluates whether a notification should fire, updating cooldown/dedupe state when allowed.
    public mutating func evaluate(
        event: PoolEvent,
        hasInitialSnapshot: Bool,
        nowSecs: UInt64,
        hostId: String? = nil,
        accountLabel: (String) -> String
    ) -> NotificationIntent? {
        guard hasInitialSnapshot else { return nil }

        switch event {
        case .limitHit(_, let accountId, let provider, let reason, let resolved):
            guard !resolved else { return nil }
            let key = CooldownKey(category: Self.limitHitCategory, accountId: accountId, hostId: hostId)
            guard canEmit(key: key, cooldown: Self.limitHitCooldownSecs, nowSecs: nowSecs) else {
                return nil
            }
            lastEmittedAt[key] = nowSecs
            let label = accountLabel(accountId)
            return NotificationIntent(
                identifier: "limit_hit:\(key.identity)",
                title: "\(provider.displayName) Limit Reached",
                body: "\(label): \(reason)",
                category: Self.limitHitCategory,
                accountId: accountId
            )

        case .resetEligible(let accountId, let provider, _):
            let key = CooldownKey(category: Self.resetEligibleCategory, accountId: accountId, hostId: hostId)
            guard canEmit(key: key, cooldown: Self.resetEligibleCooldownSecs, nowSecs: nowSecs) else {
                return nil
            }
            lastEmittedAt[key] = nowSecs
            let label = accountLabel(accountId)
            return NotificationIntent(
                identifier: "reset_eligible:\(key.identity)",
                title: "\(provider.displayName) Reset Available",
                body: "\(label) is eligible for an earned quota reset.",
                category: Self.resetEligibleCategory,
                accountId: accountId
            )

        case .handoffCommitted(let receipt):
            let dedupeKey = "\(CooldownKey.key(receipt.sessionId, host: hostId)):\(receipt.swapEpoch)"
            guard !seenHandoffKeys.contains(dedupeKey) else {
                return nil
            }
            let key = CooldownKey(category: Self.handoffCommittedCategory, accountId: receipt.toAccount, hostId: hostId)
            guard canEmit(key: key, cooldown: Self.handoffCommittedCooldownSecs, nowSecs: nowSecs) else {
                return nil
            }
            seenHandoffKeys.insert(dedupeKey)
            lastEmittedAt[key] = nowSecs
            let fromLabel = accountLabel(receipt.fromAccount)
            let toLabel = accountLabel(receipt.toAccount)
            return NotificationIntent(
                identifier: "handoff:\(dedupeKey)",
                title: "Session Rotated",
                body: "Swapped from \(fromLabel) to \(toLabel) (\(receipt.toProvider.displayName)).",
                category: Self.handoffCommittedCategory,
                accountId: receipt.toAccount
            )

        case .snapshot,
             .leaseAcquired,
             .leaseReleased,
             .accountUpdated,
             .usageObserved,
             .sessionStarted,
             .sessionEnded,
             .taskUpdated,
             .taskRemoved,
             .approvalUpdated,
             .nativeSessionCopied,
             .unknown:
            return nil
        }
    }

    /// A task started waiting on the person: notify once per request. A redraw of the same
    /// request (same `sinceSecs`) is the same interruption, and a task that flickers in and
    /// out of the state is held to one notification per cooldown.
    public mutating func evaluateNeedsYou(
        task: TaskRecord,
        previous: TaskRecord?,
        hasInitialSnapshot: Bool,
        nowSecs: UInt64,
        approval: ApprovalRecord? = nil
    ) -> NotificationIntent? {
        guard hasInitialSnapshot, task.needsYou, let attention = task.attention else {
            return nil
        }
        if let previous, previous.needsYou, previous.attention?.sinceSecs == attention.sinceSecs {
            return nil
        }
        let key = CooldownKey(category: Self.needsYouCategory, accountId: task.hostIdentity)
        guard canEmit(key: key, cooldown: Self.needsYouCooldownSecs, nowSecs: nowSecs) else {
            return nil
        }
        lastEmittedAt[key] = nowSecs
        return Self.needsYouIntent(task: task, approval: approval)
    }

    /// The notification for a session that needs you: what it is waiting on and, for an
    /// approval Vapor left to the person, the request and the judge's reason.
    public static func needsYouIntent(task: TaskRecord, approval: ApprovalRecord?) -> NotificationIntent {
        let attention = task.attention
        let kind = attention?.kind.label ?? "Needs you"
        let message = attention?.message.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var body = message.isEmpty ? kind : "\(kind): \(message)"
        if attention?.kind == .permission, let approval {
            // Say what is being asked, and why Vapor left it to the person.
            body = ApprovalPresentation.question(approval)
            if let rationale = approval.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                body += "\n" + rationale
            }
        }
        return NotificationIntent(
            identifier: NeedsYouReminders.identifier(for: task),
            title: "Needs you · \(TaskPresentation.title(task))",
            body: body,
            category: Self.needsYouCategory,
            accountId: task.accountId ?? ""
        )
    }

    private func canEmit(key: CooldownKey, cooldown: UInt64, nowSecs: UInt64) -> Bool {
        guard let previous = lastEmittedAt[key] else {
            return true
        }
        guard nowSecs >= previous else {
            return false
        }
        return (nowSecs - previous) >= cooldown
    }
}

/// Capped exponential backoff in `[1.0, 30.0]` seconds for daemon WebSocket reconnects.
public enum ReconnectBackoff {
    public static let minDelaySecs: Double = 1.0
    public static let maxDelaySecs: Double = 30.0

    public static func delay(forAttempt attempt: Int) -> Double {
        if attempt <= 1 {
            return minDelaySecs
        }
        // Cap exponent before computing 2^exp to avoid floating-point or integer overflow.
        let exponent = min(attempt - 1, 10)
        let raw = minDelaySecs * Double(1 << exponent)
        return min(maxDelaySecs, max(minDelaySecs, raw))
    }
}

/// Complete client-side projection of the `vapord` pool state.
public struct PoolState: Equatable, Sendable {
    public static let maxTrackedTasks = 100

    public var connection: ConnectionState
    public var accounts: [AccountRecord]
    public var leases: [Lease]
    fileprivate var sessionSource: SessionProjectionSource
    public var tasks: [TaskRecord] {
        get { sessionSource.rows }
        set { sessionSource.rows = newValue }
        _modify { yield &sessionSource.rows }
    }
    public var sessionListRevision: SessionListRevision { sessionSource.revision }

    package mutating func installSessions(_ list: PreparedSessionList) {
        sessionSource.replace(with: list.tracked)
    }

    mutating func installSessions(from refreshed: PoolState) {
        sessionSource.replace(with: refreshed.sessionSource)
    }

    /// A single accepted event can move a row in the feed without changing
    /// the grid order. Direct edits, insertions, and skipped revisions need
    /// the complete list. No old task or chain of revisions is retained.
    package var sessionReplacement: (base: SessionListRevision, row: TaskRecord)? {
        guard let replacement = sessionSource.replacement else { return nil }
        return (replacement.base, sessionSource.rows[replacement.offset])
    }

    package func changedSession(since previous: SessionListRevision) -> TaskRecord? {
        guard let replacement = sessionReplacement, replacement.base == previous else { return nil }
        return replacement.row
    }

    public var projects: [ProjectInfo]
    public var hosts: [HostSummary]
    // A host catalog can outlive its socket. Keep cached names for offline views,
    // but do not use a cached online flag to choose the destination of an action.
    var awaitingHosts = false
    public var hasCurrentHosts: Bool { hasInitialSnapshot && !subscriptionRequired && !awaitingHosts }

    /// A current offline Mac is a valid filter. Commands must also check its availability.
    public func uniqueHost(_ id: String?) -> HostSummary? {
        guard hasCurrentHosts, let id, !id.isEmpty else { return nil }
        var matches = hosts.lazy.filter { SessionIdentity.same($0.hostId, id) }.makeIterator()
        guard let first = matches.next(), matches.next() == nil else { return nil }
        return first
    }

    public var selectedHostId: String?
    public var subscriptionRequired: Bool
    public var upgradeURL: URL?
    public var metadata: [String: String]
    public var lastSnapshotAtSecs: UInt64?
    public var notificationPolicy: NotificationPolicy
    /// Approvals and switches per wrapper session, from live events.
    public var activity: SessionActivityLog

    public init(
        connection: ConnectionState = .disconnected,
        accounts: [AccountRecord] = [],
        leases: [Lease] = [],
        tasks: [TaskRecord] = [],
        projects: [ProjectInfo] = [],
        hosts: [HostSummary] = [],
        selectedHostId: String? = nil,
        subscriptionRequired: Bool = false,
        upgradeURL: URL? = nil,
        metadata: [String: String] = [:],
        lastSnapshotAtSecs: UInt64? = nil,
        notificationPolicy: NotificationPolicy = NotificationPolicy(),
        activity: SessionActivityLog = SessionActivityLog()
    ) {
        self.connection = connection
        self.accounts = accounts
        self.leases = leases
        sessionSource = SessionProjectionSource(rows: tasks)
        self.projects = projects
        self.hosts = hosts
        self.selectedHostId = selectedHostId
        self.subscriptionRequired = subscriptionRequired
        self.upgradeURL = upgradeURL
        self.metadata = metadata
        self.lastSnapshotAtSecs = lastSnapshotAtSecs
        self.notificationPolicy = notificationPolicy
        self.activity = activity
    }

    public var filteredTasks: [TaskRecord] {
        guard let selectedHostId else { return tasks }
        return tasks.filter { SessionIdentity.same($0.hostId, selectedHostId) }
    }

    public func visibleSessionGroups(query: String) -> TaskGroups {
        if selectedHostId == nil { return VaporAppCoreBridge.shared.sessionGroups(sessionSource, query: query) }
        return VaporAppCoreBridge.shared.sessionGroups(filteredTasks, query: query)
    }

    public var filteredAccounts: [AccountRecord] {
        guard let selectedHostId else { return accounts }
        return accounts.filter { SessionIdentity.same($0.hostId ?? $0.pinnedHost, selectedHostId) }
    }

    public var filteredProjects: [ProjectInfo] {
        guard let selectedHostId else { return projects }
        return projects.filter { SessionIdentity.same($0.hostId, selectedHostId) }
    }

    /// A selected host already names every row. Show it beside each session
    /// only when the list can contain sessions from more than one host.
    public var showsSessionHost: Bool { hosts.count > 1 && selectedHostId == nil }

    public func hostName(for hostId: String?) -> String? {
        guard let hostId, !hostId.isEmpty else { return nil }
        return hosts.first(where: { SessionIdentity.same($0.hostId, hostId) })?.name ?? hostId
    }

    public var hasInitialSnapshot: Bool {
        if case .connected(let hasSnapshot) = connection {
            return hasSnapshot
        }
        return false
    }

    /// Tasks stopped on a request only a person can answer, oldest request first.
    public var needsYouTasks: [TaskRecord] {
        sessionSource.unambiguousRequests ?? VaporAppCoreBridge.shared.sessionGroups(sessionSource, query: "").needsYou
    }

    /// High-level badge state for the menu bar icon.
    ///
    /// The badge means exactly one thing: a session is waiting on the person. Account
    /// housekeeping (a signed-out login, a reset to claim) is shown in the panel, never here,
    /// so the badge can be trusted.
    public var statusBadge: PoolBadgeState {
        guard case .connected = connection else {
            return .offline
        }
        let count = needsYouTasks.count
        return count > 0 ? .needsYou(count: count) : .healthy
    }

    /// What Vapor did in this task's session, newest first.
    public func activity(for task: TaskRecord) -> [SessionActivityEntry] {
        SessionKey(task: task).map { activity.entries(for: $0) } ?? []
    }

    /// The approval request this task's session is waiting on, if that is why it needs you.
    /// Only while the session waits on a permission: an escalated copy whose final copy was
    /// missed must not describe a later, different wait.
    public func escalatedApproval(for task: TaskRecord) -> ApprovalRecord? {
        guard task.needsYou, task.attention?.kind == .permission else { return nil }
        return SessionKey(task: task).flatMap { activity.escalated(for: $0) }
    }

    /// After a reconnect: drops requests left open across the gap, which get no final copy,
    /// unless their session is waiting on a permission now.
    public mutating func dropOpenApprovals() {
        activity.dropOpen(keeping: tasks.compactMap { task in
            task.needsYou && task.attention?.kind == .permission ? SessionKey(task: task) : nil
        })
    }

    public func accountLabel(for accountId: String, hostId: String? = nil) -> String {
        accounts.first(where: { $0.matches(account: accountId, on: hostId) })?.label ?? accountId
    }
}

/// Pure, deterministic reducer for `PoolState`.
public enum PoolReducer {
    public static func markConnecting(state: inout PoolState) {
        state.connection = .connecting
    }

    public static func markConnected(state: inout PoolState) {
        state.connection = .connected(hasInitialSnapshot: false)
    }

    public static func markDisconnected(state: inout PoolState) {
        state.activity.rememberOpenApprovals(state.tasks)
        state.connection = .disconnected
    }

    @discardableResult
    public static func markReconnecting(state: inout PoolState, attempt: Int) -> Double {
        let delay = ReconnectBackoff.delay(forAttempt: attempt)
        state.connection = .reconnecting(attempt: max(1, attempt), nextRetrySecs: delay)
        return delay
    }

    /// Replaces the tracked task list with deterministic sorting and cap (`maxTrackedTasks`).
    public static func setTasks(state: inout PoolState, tasks: [TaskRecord]) {
        state.sessionSource = SessionProjectionSource(tracking: tasks)
    }

    /// Retain indices while deduplicating and sorting a complete history. Only
    /// copy the records that will be shown. A tie keeps the last wire value.
    static func trackedTasks(_ tasks: [TaskRecord]) -> [TaskRecord] {
        var deduped: [String: Int] = [:]
        deduped.reserveCapacity(tasks.count)
        for (index, task) in tasks.enumerated() {
            let key = task.hostIdentity
            if let existing = deduped[key], task.updatedAtSecs < tasks[existing].updatedAtSecs { continue }
            deduped[key] = index
        }
        let ordered = deduped.values.sorted { precedes(tasks[$0], tasks[$1]) }
        return ordered.prefix(PoolState.maxTrackedTasks).map { tasks[$0] }
    }

    /// Replaces the known project list, ordering active Rex sessions first then alphabetically.
    public static func setProjects(state: inout PoolState, projects: [ProjectInfo]) {
        state.projects = projects.sorted { lhs, rhs in
            if lhs.activeRexSession != rhs.activeRexSession {
                return lhs.activeRexSession && !rhs.activeRexSession
            }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.path < rhs.path
        }
    }

    /// Removes a task the person dismissed. Task IDs are only unique per Mac, so the
    /// host must match too: another Mac may have a task with the same ID.
    public static func removeDismissedTask(state: inout PoolState, taskId: String, hostId: String?) {
        if case .found(let idx) = taskMatch(in: state.tasks, id: taskId, hostId: hostId) {
            state.sessionSource.remove(at: idx)
        }
    }

    private enum TaskMatch { case found(Int), missing, ambiguous }

    /// Prefer the exact pair, even if an older daemon also supplied a bare ID.
    /// Only a unique row can supply a missing host on either side.
    private static func taskMatch(in tasks: [TaskRecord], id: String, hostId: String?) -> TaskMatch {
        var candidate: Int?
        var multiple = false
        // Reject unrelated IDs with Swift's fast string comparison. Canonically
        // equivalent spellings can name different sessions, so a match must
        // also have the same bytes.
        var i = 0
        while i < tasks.count {
            let rowID = tasks[i].id
            if rowID == id && SessionIdentity.same(rowID, id) {
                if SessionIdentity.same(tasks[i].hostId, hostId) { return .found(i) }
                if candidate != nil { multiple = true }
                candidate = i
            }
            i += 1
        }
        guard let candidate else { return .missing }
        if multiple { return hostId == nil ? .ambiguous : .missing }
        return hostId == nil || tasks[candidate].hostId == nil ? .found(candidate) : .missing
    }

    /// Replaces the connected Mac host list, ordering online hosts first then alphabetically.
    public static func setHosts(state: inout PoolState, hosts: [HostSummary]) {
        state.awaitingHosts = false
        state.hosts = hosts.sorted { lhs, rhs in
            if lhs.online != rhs.online {
                return lhs.online && !rhs.online
            }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.hostId.utf8.lexicographicallyPrecedes(rhs.hostId.utf8)
        }
        if let selected = state.selectedHostId,
           !state.hosts.isEmpty,
           !state.hosts.contains(where: { SessionIdentity.same($0.hostId, selected) }) {
            state.selectedHostId = nil
        }
    }

    /// Selects a host filter (`nil` shows all connected hosts).
    public static func selectHost(state: inout PoolState, hostId: String?) {
        state.selectedHostId = hostId
    }

    /// Records a `402 Payment Required` subscription gate with an optional upgrade URL.
    public static func markSubscriptionRequired(
        state: inout PoolState,
        upgradeURL: URL? = RelayConnectionMode.defaultPricingURL
    ) {
        state.accounts = []
        state.leases = []
        state.tasks = []
        state.projects = []
        state.hosts = []
        state.metadata = [:]
        state.lastSnapshotAtSecs = nil
        state.connection = .disconnected
        state.subscriptionRequired = true
        state.upgradeURL = upgradeURL ?? RelayConnectionMode.defaultPricingURL
    }

    /// Clears any active subscription gate once the user upgrades or disconnects.
    public static func clearSubscriptionRequired(state: inout PoolState) {
        state.subscriptionRequired = false
        state.upgradeURL = nil
    }

    static func precedes(_ lhs: TaskRecord, _ rhs: TaskRecord) -> Bool {
        let lhsActive = lhs.state.isActive
        let rhsActive = rhs.state.isActive
        if lhsActive != rhsActive {
            return lhsActive && !rhsActive
        }
        if lhs.updatedAtSecs != rhs.updatedAtSecs {
            return lhs.updatedAtSecs > rhs.updatedAtSecs
        }
        if lhs.createdAtSecs != rhs.createdAtSecs {
            return lhs.createdAtSecs > rhs.createdAtSecs
        }
        if !SessionIdentity.same(lhs.id, rhs.id) {
            return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
        }
        return lhs.hostIdentity < rhs.hostIdentity
    }

    /// Deterministically sorts tasks: active tasks first (`updatedAtSecs` desc), then
    /// exited/failed tasks (`updatedAtSecs` desc), tie-breaking by `createdAtSecs` desc and `id` asc,
    /// capped at `limit`.
    public static func sortAndCapTasks(
        _ tasks: [TaskRecord],
        limit: Int = PoolState.maxTrackedTasks
    ) -> [TaskRecord] {
        let sorted = tasks.sorted(by: precedes)
        guard limit >= 0, sorted.count > limit else {
            return sorted
        }
        return Array(sorted.prefix(limit))
    }

    /// Reduces a single `PoolEvent` into `state` and returns any notifications to emit.
    public static func reduce(
        state: inout PoolState,
        event: PoolEvent,
        nowSecs: UInt64,
        hostId: String? = nil,
        delivered: NeedsYouNotificationSnapshot? = nil
    ) -> [NotificationIntent] {
        if let hostId {
            // A rejected origin must never be applied by the forward-compatible reducer.
            let matches: Bool = switch event {
            case .snapshot(let snapshot):
                snapshot.accounts.allSatisfy { $0.hostId == nil || SessionIdentity.same($0.hostId, hostId) }
                    && snapshot.leases.allSatisfy { SessionIdentity.same($0.hostId, hostId) }
            case .leaseAcquired(let row): SessionIdentity.same(row.hostId, hostId)
            case .accountUpdated(let row): row.hostId == nil || SessionIdentity.same(row.hostId, hostId)
            case .taskUpdated(let row): row.hostId == nil || SessionIdentity.same(row.hostId, hostId)
            default: true
            }
            guard matches else { return [] }
        }
        switch event {
        case .snapshot, .leaseAcquired, .leaseReleased, .accountUpdated, .usageObserved, .limitHit:
            applyPoolEvent(state: &state, event: event, hostId: hostId)
        default: break
        }
        switch event {
        case .snapshot(let snapshot):
            state.lastSnapshotAtSecs = hostId == nil ? snapshot.generatedAtSecs : max(state.lastSnapshotAtSecs ?? 0, snapshot.generatedAtSecs)
            state.connection = .connected(hasInitialSnapshot: true)
            return []
        case .leaseAcquired, .leaseReleased, .accountUpdated, .usageObserved, .sessionStarted, .sessionEnded:
            return []

        case .handoffCommitted(let receipt):
            state.activity.apply(receipt, hostId: hostId)

        case .limitHit, .resetEligible:
            break

        case .approvalUpdated(let record):
            state.activity.apply(record, hostId: hostId)
            return []

        case .nativeSessionCopied(let copy):
            state.activity.apply(copy, hostId: hostId)
            return []

        case .taskUpdated(var task):
            let eventHost = task.hostId ?? hostId
            task.hostId = eventHost
            let checkAttention = state.hasInitialSnapshot && task.needsYou
            let previousTask: TaskRecord?
            switch taskMatch(in: state.tasks, id: task.id, hostId: eventHost) {
            case .found(let idx):
                guard task.updatedAtSecs >= state.tasks[idx].updatedAtSecs else {
                    return []
                }
                previousTask = checkAttention ? state.tasks[idx] : nil
                task.hostId = eventHost ?? state.tasks[idx].hostId
                state.sessionSource.update(task, replacing: idx)
            case .missing:
                previousTask = nil
                state.sessionSource.update(task, replacing: nil)
            case .ambiguous:
                return []
            }
            guard checkAttention else { return [] }
            // A question can return after falling outside the row limit. Update the
            // destination above, but leave the next request's cooldown untouched.
            if previousTask == nil, delivered?.containsQuestion(task) == true { return [] }
            let needsYouIntent = state.notificationPolicy.evaluateNeedsYou(
                task: task,
                previous: previousTask,
                hasInitialSnapshot: state.hasInitialSnapshot,
                nowSecs: nowSecs,
                approval: state.escalatedApproval(for: task)
            )
            return needsYouIntent.map { [$0] } ?? []

        case .taskRemoved(let taskId):
            removeDismissedTask(state: &state, taskId: taskId, hostId: hostId)
            return []

        case .unknown:
            return []
        }

        let hasSnapshot = state.hasInitialSnapshot
        let accountsCopy = state.accounts
        if let intent = state.notificationPolicy.evaluate(
            event: event,
            hasInitialSnapshot: hasSnapshot,
            nowSecs: nowSecs,
            hostId: hostId,
            accountLabel: { id in accountsCopy.first(where: { $0.matches(account: id, on: hostId) })?.label ?? id }
        ) {
            return [intent]
        }
        return []
    }

    private static func applyPoolEvent(state: inout PoolState, event: PoolEvent, hostId: String?) {
        // The feed decoded these rows once. Apply typed changes on every platform
        // without encoding and decoding the entire pool for each replayed event.
        // PoolProjectionTests compares this path with the Rust SDK.
        // spec[impl harness.identity.not-fungible]
        switch event {
        case .snapshot(let snapshot):
            if let hostId {
                state.accounts.removeAll { SessionIdentity.same($0.hostId ?? $0.pinnedHost, hostId) }
                state.accounts += snapshot.accounts.map { var row = $0; row.hostId = hostId; return row }
                state.leases.removeAll { SessionIdentity.same($0.hostId, hostId) }
                state.leases += snapshot.leases
                state.metadata.merge(snapshot.metadata) { _, incoming in incoming }
            } else {
                state.accounts = snapshot.accounts
                state.leases = snapshot.leases
                state.metadata = snapshot.metadata
            }

        case .leaseAcquired(let lease):
            if let idx = state.leases.firstIndex(where: { $0.token == lease.token && SessionIdentity.same($0.hostId, lease.hostId) }) {
                state.leases[idx] = lease
            } else {
                state.leases.append(lease)
            }

        case .leaseReleased(let token, let session):
            state.leases.removeAll { $0.token == token && SessionIdentity.same($0.sessionId, session) && (hostId == nil || SessionIdentity.same($0.hostId, hostId)) }

        case .accountUpdated(var account):
            if let hostId { account.hostId = hostId }
            if let idx = state.accounts.firstIndex(where: {
                SessionIdentity.same($0.hostId ?? $0.pinnedHost, account.hostId ?? account.pinnedHost) && SessionIdentity.same($0.id, account.id)
            }) {
                state.accounts[idx] = account
            } else {
                state.accounts.append(account)
            }

        case .usageObserved(let accountId, _, let usage):
            if let idx = state.accounts.firstIndex(where: { $0.matches(account: accountId, on: hostId) }) {
                state.accounts[idx].usage = usage
            }

        case .limitHit(_, let accountId, _, let reason, false):
            if let idx = state.accounts.firstIndex(where: { $0.matches(account: accountId, on: hostId) }) {
                if case .limited(let existingReset, _) = state.accounts[idx].readiness {
                    state.accounts[idx].readiness = .limited(resetsAtSecs: existingReset, reason: reason)
                } else {
                    let resetSecs = state.accounts[idx].usage?.fiveHour?.resetsAtSecs
                    state.accounts[idx].readiness = .limited(resetsAtSecs: resetSecs, reason: reason)
                }
            }
        default: break
        }
    }

    #if canImport(VaporCoreBindings)
    /// SDK reference for differential tests. Keep JSON conversion off the live feed.
    static func reducedSnapshot(_ snapshot: PoolSnapshot, event: PoolEvent, hostId: String?) throws -> PoolSnapshot {
        let encoder = JSONEncoder()
        let next = try reducePoolEventJson(snapshotJson: String(decoding: encoder.encode(snapshot), as: UTF8.self),
                                           eventJson: String(decoding: encoder.encode(event), as: UTF8.self), hostId: hostId)
        return try JSONDecoder().decode(PoolSnapshot.self, from: Data(next.utf8))
    }
    #endif

}

/// Pure helper for constructing safe AppleScript commands to focus a Rex session window.
public enum RexFocusHelper {
    /// Escapes `sessionLabel` for an AppleScript double-quoted string literal and returns
    /// `tell application "Rex" to show "<escaped>"`.
    public static func appleScriptCommand(sessionLabel: String) -> String {
        "tell application \"Rex\" to show \"\(escape(sessionLabel))\""
    }

    /// The script that brings a session's window forward in Rex and Rex to the front.
    ///
    /// Rex's `show` takes a session object or a session's label, not an id: a bare
    /// `show "session:…"` fails. So the session is looked up by the id vapord reports,
    /// then by its label, and if neither works Rex is brought forward and the script
    /// raises the error so the caller can report it. A
    /// daemon older than 0.5 sends no label and puts the label in the session field,
    /// which the second step covers.
    ///
    /// The label counts only when one session has it. Rex allows two sessions with the
    /// same label and `show "label"` takes the first, which is as likely the wrong one;
    /// Vapor labels a session after its project, so two with one label are common.
    public static func appleScript(session: String, label: String?) -> String {
        let id = escape(idSuffix(session))
        let name = escape(label.flatMap { $0.isEmpty ? nil : $0 } ?? session)
        var lines = ["tell application \"Rex\""]
        if id.isEmpty {
            lines.append("    try")
        } else {
            lines += [
                "    try",
                "        show (first session whose id ends with \"\(id)\")",
                "    on error",
                "        try",
            ]
        }
        let indent = id.isEmpty ? "        " : "            "
        if name.isEmpty {
            lines.append("\(indent)activate")
        } else {
            lines += [
                "\(indent)set candidates to (every session whose name is \"\(name)\")",
                "\(indent)if (count of candidates) is not 1 then error \"No one session has that name.\" number -1728",
                "\(indent)show (item 1 of candidates)",
            ]
        }
        if id.isEmpty {
            lines += [
                "    on error errMsg number errNum",
                "        activate",
                "        error errMsg number errNum",
                "    end try",
            ]
        } else {
            lines += [
                "        on error errMsg number errNum",
                "            activate",
                "            error errMsg number errNum",
                "        end try",
                "    end try",
            ]
        }
        lines.append("end tell")
        return lines.joined(separator: "\n")
    }

    /// The part of a session id that names the session whatever is written before it.
    /// vapord reports `session:<uuid>`; the script compares the end of Rex's own id, so
    /// the comparison holds whether or not Rex writes the same prefix.
    static func idSuffix(_ session: String) -> String {
        guard session.hasPrefix("session:") else { return session }
        return String(session.dropFirst("session:".count))
    }

    /// What to tell the person when the script fails. -1743 is macOS refusing Automation.
    public static func failureMessage(errorCode: Int) -> String {
        errorCode == -1743
            ? "Allow Vapor to control Rex in System Settings, Privacy & Security, Automation."
            : "Rex could not switch to that session."
    }

    /// Makes text safe inside an AppleScript double-quoted string.
    static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\u{2028}", with: "")
            .replacingOccurrences(of: "\u{2029}", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
