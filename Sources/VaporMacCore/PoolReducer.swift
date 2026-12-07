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

        public init(category: String, accountId: String) {
            self.category = category
            self.accountId = accountId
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
        accountLabel: (String) -> String
    ) -> NotificationIntent? {
        guard hasInitialSnapshot else { return nil }

        switch event {
        case .limitHit(_, let accountId, let provider, let reason):
            let key = CooldownKey(category: Self.limitHitCategory, accountId: accountId)
            guard canEmit(key: key, cooldown: Self.limitHitCooldownSecs, nowSecs: nowSecs) else {
                return nil
            }
            lastEmittedAt[key] = nowSecs
            let label = accountLabel(accountId)
            return NotificationIntent(
                identifier: "limit_hit:\(accountId)",
                title: "\(provider.displayName) Limit Reached",
                body: "\(label): \(reason)",
                category: Self.limitHitCategory,
                accountId: accountId
            )

        case .resetEligible(let accountId, let provider, _):
            let key = CooldownKey(category: Self.resetEligibleCategory, accountId: accountId)
            guard canEmit(key: key, cooldown: Self.resetEligibleCooldownSecs, nowSecs: nowSecs) else {
                return nil
            }
            lastEmittedAt[key] = nowSecs
            let label = accountLabel(accountId)
            return NotificationIntent(
                identifier: "reset_eligible:\(accountId)",
                title: "\(provider.displayName) Reset Available",
                body: "\(label) is eligible for an earned quota reset.",
                category: Self.resetEligibleCategory,
                accountId: accountId
            )

        case .handoffCommitted(let receipt):
            let dedupeKey = "\(receipt.sessionId):\(receipt.swapEpoch)"
            guard !seenHandoffKeys.contains(dedupeKey) else {
                return nil
            }
            let key = CooldownKey(category: Self.handoffCommittedCategory, accountId: receipt.toAccount)
            guard canEmit(key: key, cooldown: Self.handoffCommittedCooldownSecs, nowSecs: nowSecs) else {
                return nil
            }
            seenHandoffKeys.insert(dedupeKey)
            lastEmittedAt[key] = nowSecs
            let fromLabel = accountLabel(receipt.fromAccount)
            let toLabel = accountLabel(receipt.toAccount)
            return NotificationIntent(
                identifier: "handoff:\(receipt.sessionId):\(receipt.swapEpoch)",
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
        nowSecs: UInt64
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
        let message = attention.message.trimmingCharacters(in: .whitespacesAndNewlines)
        return NotificationIntent(
            identifier: "needs_you:\(task.hostIdentity)",
            title: "Needs you · \(TaskPresentation.title(task))",
            body: message.isEmpty ? attention.kind.label : "\(attention.kind.label): \(message)",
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
    public static let maxActivityEntries = 100
    public static let maxRecentActivity = maxActivityEntries
    public static let maxTrackedTasks = 100

    public var connection: ConnectionState
    public var accounts: [AccountRecord]
    public var leases: [Lease]
    public var tasks: [TaskRecord]
    public var projects: [ProjectInfo]
    public var hosts: [HostSummary]
    public var selectedHostId: String?
    public var subscriptionRequired: Bool
    public var upgradeURL: URL?
    public var metadata: [String: String]
    public var lastSnapshotAtSecs: UInt64?
    public var recentActivity: [ActivityEntry]
    public var nextActivitySeq: UInt64
    public var notificationPolicy: NotificationPolicy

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
        recentActivity: [ActivityEntry] = [],
        nextActivitySeq: UInt64 = 1,
        notificationPolicy: NotificationPolicy = NotificationPolicy()
    ) {
        self.connection = connection
        self.accounts = accounts
        self.leases = leases
        self.tasks = tasks
        self.projects = projects
        self.hosts = hosts
        self.selectedHostId = selectedHostId
        self.subscriptionRequired = subscriptionRequired
        self.upgradeURL = upgradeURL
        self.metadata = metadata
        self.lastSnapshotAtSecs = lastSnapshotAtSecs
        self.recentActivity = recentActivity
        self.nextActivitySeq = nextActivitySeq
        self.notificationPolicy = notificationPolicy
    }

    public var filteredTasks: [TaskRecord] {
        guard let selectedHostId else { return tasks }
        return tasks.filter { $0.hostId == selectedHostId }
    }

    public var filteredAccounts: [AccountRecord] {
        guard let selectedHostId else { return accounts }
        return accounts.filter { ($0.hostId ?? $0.pinnedHost) == selectedHostId }
    }

    public var filteredProjects: [ProjectInfo] {
        guard let selectedHostId else { return projects }
        return projects.filter { $0.hostId == selectedHostId }
    }

    public func hostName(for hostId: String?) -> String? {
        guard let hostId, !hostId.isEmpty else { return nil }
        return hosts.first(where: { $0.hostId == hostId })?.name ?? hostId
    }

    public var hasInitialSnapshot: Bool {
        if case .connected(let hasSnapshot) = connection {
            return hasSnapshot
        }
        return false
    }

    /// Tasks stopped on a request only a person can answer, oldest request first.
    public var needsYouTasks: [TaskRecord] {
        VaporAppCoreBridge.shared.sessionGroups(tasks, query: "").needsYou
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

    public func accountLabel(for accountId: String, hostId: String? = nil) -> String {
        accounts.first(where: { $0.id == accountId && (hostId == nil || ($0.hostId ?? $0.pinnedHost) == hostId) })?.label ?? accountId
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
        var deduped: [String: TaskRecord] = [:]
        deduped.reserveCapacity(tasks.count)
        for task in tasks {
            if let existing = deduped[task.hostIdentity] {
                if task.updatedAtSecs >= existing.updatedAtSecs {
                    deduped[task.hostIdentity] = task
                }
            } else {
                deduped[task.hostIdentity] = task
            }
        }
        state.tasks = sortAndCapTasks(Array(deduped.values))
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
    public static func removeDismissedTask(state: inout PoolState, taskId: String, hostId: String?, nowSecs: UInt64) {
        // An exact match first; a row captured before its host was known matches leniently.
        if let idx = state.tasks.firstIndex(where: { $0.id == taskId && $0.hostId == hostId })
            ?? state.tasks.firstIndex(where: { sameTask($0, id: taskId, hostId: hostId) }) {
            removeTask(state: &state, at: idx, nowSecs: nowSecs)
        }
    }

    /// Matches by host as well as ID when both sides know the host (Cloud Relay); a local
    /// daemon reports no host, and then the ID alone identifies the task.
    private static func sameTask(_ task: TaskRecord, id: String, hostId: String?) -> Bool {
        guard task.id == id else { return false }
        guard let hostId, let taskHost = task.hostId else { return true }
        return taskHost == hostId
    }

    private static func removeTask(state: inout PoolState, at idx: Int, nowSecs: UInt64) {
        let removed = state.tasks.remove(at: idx)
        appendActivity(
            to: &state,
            entry: ActivityEntry(
                id: "task_removed:\(removed.id):\(nowSecs)",
                timestampSecs: nowSecs,
                kind: "task_removed",
                category: .tasks,
                summary: "Dismissed \(taskDisplayTitle(removed))",
                detail: taskDetailTag(removed)
            )
        )
    }

    /// Replaces the connected Mac host list, ordering online hosts first then alphabetically.
    public static func setHosts(state: inout PoolState, hosts: [HostSummary]) {
        state.hosts = hosts.sorted { lhs, rhs in
            if lhs.online != rhs.online {
                return lhs.online && !rhs.online
            }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.hostId < rhs.hostId
        }
        if let selected = state.selectedHostId,
           !state.hosts.isEmpty,
           !state.hosts.contains(where: { $0.hostId == selected }) {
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

    /// Deterministically sorts tasks: active tasks first (`updatedAtSecs` desc), then
    /// exited/failed tasks (`updatedAtSecs` desc), tie-breaking by `createdAtSecs` desc and `id` asc,
    /// capped at `limit`.
    public static func sortAndCapTasks(
        _ tasks: [TaskRecord],
        limit: Int = PoolState.maxTrackedTasks
    ) -> [TaskRecord] {
        let sorted = tasks.sorted { lhs, rhs in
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
            return lhs.id < rhs.id
        }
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
        hostId: String? = nil
    ) -> [NotificationIntent] {
        if let hostId {
            // A rejected origin must never be applied by the forward-compatible reducer.
            let matches: Bool = switch event {
            case .snapshot(let snapshot): snapshot.accounts.allSatisfy { $0.hostId == nil || $0.hostId == hostId } && snapshot.leases.allSatisfy { $0.hostId == hostId }
            case .leaseAcquired(let row): row.hostId == hostId
            case .accountUpdated(let row): row.hostId == nil || row.hostId == hostId
            case .taskUpdated(let row): row.hostId == nil || row.hostId == hostId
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
        case .leaseAcquired, .leaseReleased, .accountUpdated, .usageObserved:
            return []

        case .sessionStarted(let sessionId, let accountId, let provider, let cwd, let startedAtSecs):
            let label = state.accountLabel(for: accountId, hostId: hostId)
            let dirName = shortDirectoryName(cwd)
            appendActivity(
                to: &state,
                entry: ActivityEntry(
                    id: "session_started:\(sessionId):\(startedAtSecs)",
                    timestampSecs: startedAtSecs,
                    kind: "session_started",
                    category: .tasks,
                    summary: "Started \(provider.displayName) session in \(dirName)",
                    detail: label
                )
            )
            return []

        case .sessionEnded(let sessionId, let accountId, let provider, _, let exitCode, _, let durationSecs):
            let label = state.accountLabel(for: accountId, hostId: hostId)
            let durationLabel = DurationFormatter.formatElapsed(since: 0, nowSecs: durationSecs)
            appendActivity(
                to: &state,
                entry: ActivityEntry(
                    id: "session_ended:\(sessionId):\(nowSecs)",
                    timestampSecs: nowSecs,
                    kind: "session_ended",
                    category: .tasks,
                    summary: "Ended \(provider.displayName) session (exit \(exitCode), \(durationLabel))",
                    detail: label
                )
            )
            return []

        case .limitHit(let sessionId, let accountId, let provider, let reason):
            let label = state.accountLabel(for: accountId, hostId: hostId)
            appendActivity(
                to: &state,
                entry: ActivityEntry(
                    id: "limit_hit:\(sessionId):\(accountId):\(nowSecs)",
                    timestampSecs: nowSecs,
                    kind: "limit_hit",
                    category: .pool,
                    summary: "\(provider.displayName) limit hit: \(reason)",
                    detail: label
                )
            )

        case .handoffCommitted(let receipt):
            let fromLabel = state.accountLabel(for: receipt.fromAccount, hostId: hostId)
            let toLabel = state.accountLabel(for: receipt.toAccount, hostId: hostId)
            appendActivity(
                to: &state,
                entry: ActivityEntry(
                    id: "handoff:\(receipt.sessionId):\(receipt.swapEpoch)",
                    timestampSecs: receipt.committedAtSecs,
                    kind: "handoff_committed",
                    category: .pool,
                    summary: "Rotated \(fromLabel) → \(toLabel)",
                    detail: receipt.toProvider.displayName
                )
            )

        case .resetEligible(let accountId, let provider, _):
            let label = state.accountLabel(for: accountId, hostId: hostId)
            appendActivity(
                to: &state,
                entry: ActivityEntry(
                    id: "reset_eligible:\(accountId):\(nowSecs)",
                    timestampSecs: nowSecs,
                    kind: "reset_eligible",
                    category: .pool,
                    summary: "\(provider.displayName) earned reset available",
                    detail: label
                )
            )

        case .taskUpdated(var task):
            let eventHost = task.hostId ?? hostId
            task.hostId = eventHost
            let existingIdx = state.tasks.firstIndex(where: { sameTask($0, id: task.id, hostId: eventHost) })
            let previousState: TaskState?
            let previousTask: TaskRecord?
            if let idx = existingIdx {
                guard task.updatedAtSecs >= state.tasks[idx].updatedAtSecs else {
                    return []
                }
                previousTask = state.tasks[idx]
                previousState = state.tasks[idx].state
                state.tasks[idx] = task
            } else {
                previousTask = nil
                previousState = nil
                state.tasks.append(task)
            }
            state.tasks = sortAndCapTasks(state.tasks)
            let needsYouIntent = state.notificationPolicy.evaluateNeedsYou(
                task: task,
                previous: previousTask,
                hasInitialSnapshot: state.hasInitialSnapshot,
                nowSecs: nowSecs
            )

            let taskLabel = taskDisplayTitle(task)
            let tag = taskDetailTag(task)
            if previousState == nil {
                appendActivity(
                    to: &state,
                    entry: ActivityEntry(
                        id: "task_launched:\(task.id):\(task.updatedAtSecs)",
                        timestampSecs: task.updatedAtSecs,
                        kind: "task_launched",
                        category: .tasks,
                        summary: "Launched \(taskLabel)",
                        detail: tag
                    )
                )
            } else if previousState != task.state {
                let verb: String? = switch task.state {
                case .working: "Working"
                case .waiting: task.needsYou ? "Needs you" : "Waiting"
                case .exited: "Finished"
                case .failed: "Failed"
                case .launching, .idle, .unknown: nil
                }
                if let verb {
                    appendActivity(
                        to: &state,
                        entry: ActivityEntry(
                            id: "task_\(task.state.rawValue):\(task.id):\(task.updatedAtSecs):\(nowSecs)",
                            timestampSecs: nowSecs,
                            kind: "task_\(task.state.rawValue)",
                            category: .tasks,
                            summary: "\(verb): \(taskLabel)",
                            detail: tag
                        )
                    )
                }
            }
            return needsYouIntent.map { [$0] } ?? []

        case .taskRemoved(let taskId):
            if let idx = state.tasks.firstIndex(where: { sameTask($0, id: taskId, hostId: hostId) }) {
                removeTask(state: &state, at: idx, nowSecs: nowSecs)
            }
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
            accountLabel: { id in accountsCopy.first(where: { $0.id == id && (hostId == nil || ($0.hostId ?? $0.pinnedHost) == hostId) })?.label ?? id }
        ) {
            return [intent]
        }
        return []
    }

    private static func applyPoolEvent(state: inout PoolState, event: PoolEvent, hostId: String?) {
        #if canImport(VaporCoreBindings)
        let snapshot = PoolSnapshot(generatedAtSecs: state.lastSnapshotAtSecs ?? 0,
                                    accounts: state.accounts, leases: state.leases, metadata: state.metadata)
        if let next = try? reducedSnapshot(snapshot, event: event, hostId: hostId) {
            state.accounts = next.accounts
            state.leases = next.leases
            state.metadata = next.metadata
            return
        }
        #endif
        // Keep newer, unknown wire enum cases readable on an older client and support Linux without the XCFramework.
        switch event {
        case .snapshot(let snapshot):
            if let hostId {
                state.accounts.removeAll { ($0.hostId ?? $0.pinnedHost) == hostId }
                state.accounts += snapshot.accounts.map { var row = $0; row.hostId = hostId; return row }
                state.leases.removeAll { $0.hostId == hostId }
                state.leases += snapshot.leases
                state.metadata.merge(snapshot.metadata) { _, incoming in incoming }
            } else {
                state.accounts = snapshot.accounts
                state.leases = snapshot.leases
                state.metadata = snapshot.metadata
            }

        case .leaseAcquired(let lease):
            if let idx = state.leases.firstIndex(where: { $0.token == lease.token && $0.hostId == lease.hostId }) {
                state.leases[idx] = lease
            } else {
                state.leases.append(lease)
            }

        case .leaseReleased(let token, let session):
            state.leases.removeAll { $0.token == token && $0.sessionId == session && (hostId == nil || $0.hostId == hostId) }

        case .accountUpdated(var account):
            if let hostId { account.hostId = hostId }
            if let idx = state.accounts.firstIndex(where: { $0.hostIdentity == account.hostIdentity }) {
                state.accounts[idx] = account
            } else {
                state.accounts.append(account)
            }

        case .usageObserved(let accountId, _, let usage):
            if let idx = state.accounts.firstIndex(where: { $0.id == accountId && (hostId == nil || ($0.hostId ?? $0.pinnedHost) == hostId) }) {
                state.accounts[idx].usage = usage
            }

        case .limitHit(_, let accountId, _, let reason):
            if let idx = state.accounts.firstIndex(where: { $0.id == accountId && (hostId == nil || ($0.hostId ?? $0.pinnedHost) == hostId) }) {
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
    static func reducedSnapshot(_ snapshot: PoolSnapshot, event: PoolEvent, hostId: String?) throws -> PoolSnapshot {
        let encoder = JSONEncoder()
        let next = try reducePoolEventJson(snapshotJson: String(decoding: encoder.encode(snapshot), as: UTF8.self),
                                           eventJson: String(decoding: encoder.encode(event), as: UTF8.self), hostId: hostId)
        return try JSONDecoder().decode(PoolSnapshot.self, from: Data(next.utf8))
    }
    #endif

    /// Clears all recorded activity entries from `state`.
    public static func clearActivity(state: inout PoolState) {
        state.recentActivity.removeAll()
    }

    /// Returns activity entries filtered by `category`.
    public static func filteredActivity(
        state: PoolState,
        category: ActivityCategory
    ) -> [ActivityEntry] {
        switch category {
        case .all:
            return state.recentActivity
        case .tasks, .pool:
            return state.recentActivity.filter { $0.category == category }
        }
    }

    private static func appendActivity(to state: inout PoolState, entry: ActivityEntry) {
        let seq = state.nextActivitySeq
        state.nextActivitySeq &+= 1
        let sequenced = ActivityEntry(
            id: "\(entry.id)#\(seq)",
            timestampSecs: entry.timestampSecs,
            kind: entry.kind,
            category: entry.category,
            summary: entry.summary,
            detail: entry.detail
        )
        state.recentActivity.insert(sequenced, at: 0)
        if state.recentActivity.count > PoolState.maxActivityEntries {
            state.recentActivity.removeLast(state.recentActivity.count - PoolState.maxActivityEntries)
        }
    }

    private static func taskDisplayTitle(_ task: TaskRecord) -> String {
        let trimmedTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            return trimmedTitle
        }
        let firstLine = task.prompt
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return firstLine.isEmpty ? task.id : firstLine
    }

    private static func taskDetailTag(_ task: TaskRecord) -> String? {
        let proj = task.project.trimmingCharacters(in: .whitespacesAndNewlines)
        if !proj.isEmpty {
            return proj
        }
        if let accountId = task.accountId, !accountId.isEmpty {
            return accountId
        }
        return nil
    }

    private static func shortDirectoryName(_ cwd: String) -> String {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "~" }
        let last = URL(fileURLWithPath: trimmed).lastPathComponent
        return last.isEmpty ? trimmed : last
    }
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
    public static func appleScript(session: String, label: String?) -> String {
        let id = escape(session)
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
            lines.append("\(indent)show \"\(name)\"")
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
