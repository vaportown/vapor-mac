// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// MARK: - Wire

/// What a client asked permission to do (`ApprovalActionKind` in `vapor-proto`).
public enum ApprovalActionKind: Equatable, Hashable, Sendable, Codable {
    case command, edit, fetch, tool
    /// A kind a newer daemon sends that this app does not know yet.
    case other(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "command": self = .command
        case "edit": self = .edit
        case "fetch": self = .fetch
        case "tool": self = .tool
        default: self = .other(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireName)
    }

    public var wireName: String {
        switch self {
        case .command: return "command"
        case .edit: return "edit"
        case .fetch: return "fetch"
        case .tool: return "tool"
        case .other(let raw): return raw
        }
    }

    /// The verb for "approve to …": run a command, edit a file.
    var verb: String {
        switch self {
        case .command: return "run"
        case .edit: return "edit"
        case .fetch: return "fetch"
        case .tool, .other: return "use"
        }
    }
}

/// Where an approval request stands (`ApprovalState` in `vapor-proto`).
public enum ApprovalState: Equatable, Hashable, Sendable, Codable {
    /// Vapor's judge is deciding. The session does not need a person yet.
    case reviewing
    /// Vapor approved the request in the client.
    case approved
    /// Vapor left the request to a person: the session needs you.
    case escalated
    /// A person answered the request in the client.
    case answered
    /// The request closed before Vapor could confirm an answer.
    case withdrawn
    case other(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "reviewing": self = .reviewing
        case "approved": self = .approved
        case "escalated": self = .escalated
        case "answered": self = .answered
        case "withdrawn": self = .withdrawn
        default: self = .other(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireName)
    }

    public var wireName: String {
        switch self {
        case .reviewing: return "reviewing"
        case .approved: return "approved"
        case .escalated: return "escalated"
        case .answered: return "answered"
        case .withdrawn: return "withdrawn"
        case .other(let raw): return raw
        }
    }

    /// A wrapper's confirmed answer also settles a request previously withdrawn at session close.
    var rank: Int {
        switch self {
        case .reviewing, .other: return 0
        case .escalated: return 1
        case .withdrawn: return 2
        case .approved, .answered: return 3
        }
    }

    /// Nothing more will happen to the request.
    public var isFinal: Bool {
        switch self {
        case .approved, .answered, .withdrawn: return true
        case .reviewing, .escalated, .other: return false
        }
    }
}

/// The model that judged an approval request, and the harness it ran on.
public struct ApprovalJudge: Codable, Equatable, Hashable, Sendable {
    public let provider: ProviderKind
    public let model: String
    public let accountId: String

    enum CodingKeys: String, CodingKey {
        case provider, model
        case accountId = "account_id"
    }

    public init(provider: ProviderKind, model: String, accountId: String) {
        self.provider = provider
        self.model = model
        self.accountId = accountId
    }
}

/// What the client or host observed when the request closed without a confirmed answer.
/// spec[impl timeline.approval.shown]
public enum ApprovalWithdrawal: String, Codable, Sendable {
    case clientMovedOn = "client_moved_on"
    case differentRequest = "different_request"
    case menuDisappeared = "menu_disappeared"
    case otherDialog = "other_dialog"
    case clientExited = "client_exited"
    case clientSwitched = "client_switched"
    case interrupted
    case sessionEnded = "session_ended"
    case unmeasured

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        self = (try? value.decode(String.self)).flatMap(Self.init(rawValue:)) ?? .unmeasured
    }

    /// A wrapper can report its final screen after the host has seen the session end.
    fileprivate var rank: Int {
        switch self {
        case .unmeasured: return 0
        case .sessionEnded: return 1
        default: return 2
        }
    }
}

/// One approval request from a wrapped client (`approval_updated` on `/v1/events`). The
/// daemon sends the whole record each time it changes.
public struct ApprovalRecord: Codable, Equatable, Hashable, Sendable {
    public let approvalId: String
    /// The wrapper's session id, the same value as `TaskRecord.sessionId`.
    public let sessionId: String
    public let provider: ProviderKind
    public let accountId: String
    public let kind: ApprovalActionKind
    public let summary: String
    public let clientReason: String?
    public let cwd: String
    public let state: ApprovalState
    public let judge: ApprovalJudge?
    public let rationale: String?
    public let withdrawnOn: ApprovalWithdrawal?
    public let requestedAtSecs: UInt64
    public let decidedAtSecs: UInt64?

    /// Prefer a confirmed answer, then an observed withdrawal, then an inferred one.
    fileprivate var precedence: (Int, Int) {
        (state.rank, state == .withdrawn ? (withdrawnOn?.rank ?? 0) : 0)
    }

    enum CodingKeys: String, CodingKey {
        case approvalId = "approval_id"
        case sessionId = "session_id"
        case provider
        case accountId = "account_id"
        case kind, summary
        case clientReason = "client_reason"
        case cwd, state, judge, rationale
        case withdrawnOn = "withdrawn_on"
        case requestedAtSecs = "requested_at_secs"
        case decidedAtSecs = "decided_at_secs"
    }

    public init(
        approvalId: String,
        sessionId: String,
        provider: ProviderKind,
        accountId: String,
        kind: ApprovalActionKind,
        summary: String,
        clientReason: String? = nil,
        cwd: String,
        state: ApprovalState,
        judge: ApprovalJudge? = nil,
        rationale: String? = nil,
        withdrawnOn: ApprovalWithdrawal? = nil,
        requestedAtSecs: UInt64,
        decidedAtSecs: UInt64? = nil
    ) {
        self.approvalId = approvalId
        self.sessionId = sessionId
        self.provider = provider
        self.accountId = accountId
        self.kind = kind
        self.summary = summary
        self.clientReason = clientReason
        self.cwd = cwd
        self.state = state
        self.judge = judge
        self.rationale = rationale
        self.withdrawnOn = withdrawnOn
        self.requestedAtSecs = requestedAtSecs
        self.decidedAtSecs = decidedAtSecs
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(approvalId, forKey: .approvalId)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(provider, forKey: .provider)
        try container.encode(accountId, forKey: .accountId)
        try container.encode(kind, forKey: .kind)
        try container.encode(summary, forKey: .summary)
        try container.encodeIfPresent(clientReason, forKey: .clientReason)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(judge, forKey: .judge)
        try container.encodeIfPresent(rationale, forKey: .rationale)
        try container.encodeIfPresent(withdrawnOn, forKey: .withdrawnOn)
        try container.encode(requestedAtSecs, forKey: .requestedAtSecs)
        try container.encodeIfPresent(decidedAtSecs, forKey: .decidedAtSecs)
    }
}

// MARK: - What Vapor did in each session

/// A host-scoped wrapper session: session ids are unique per Mac only.
public struct SessionKey: Equatable, Hashable, Sendable {
    public let hostId: String?
    public let sessionId: String

    public static func == (lhs: Self, rhs: Self) -> Bool {
        SessionIdentity.same(lhs.hostId, rhs.hostId) && SessionIdentity.same(lhs.sessionId, rhs.sessionId)
    }

    public init(hostId: String?, sessionId: String) {
        self.hostId = hostId
        self.sessionId = sessionId
    }

    public init?(task: TaskRecord) {
        guard let sessionId = task.sessionId, !sessionId.isEmpty else { return nil }
        self.init(hostId: task.hostId, sessionId: sessionId)
    }

    /// A local event can omit the host stamped on its session list entry.
    fileprivate func matches(_ other: Self) -> Bool {
        SessionIdentity.same(sessionId, other.sessionId)
            && (hostId == nil || other.hostId == nil || SessionIdentity.same(hostId, other.hostId))
    }
}

/// One row in a session's account of what Vapor did: an approval request, or a move to
/// another harness.
public struct SessionActivityEntry: Equatable, Hashable, Sendable, Identifiable {
    public enum Kind: Equatable, Hashable, Sendable {
        case approval(ApprovalRecord)
        case switched(HandoffReceipt)
        case copied(NativeSessionCopy)
    }

    public let kind: Kind

    public var id: String {
        switch kind {
        case .approval(let record): return "approval:\(record.approvalId)"
        case .switched(let receipt): return "switch:\(receipt.sessionId):\(receipt.swapEpoch)"
        case .copied(let copy): return "copy:\(copy.sessionId):\(copy.accountId):\(copy.fromId):\(copy.copiedAtSecs)"
        }
    }

    /// When the row happened: a request's decision (or its arrival), a switch's commit.
    public var atSecs: UInt64 {
        switch kind {
        case .approval(let record): return record.decidedAtSecs ?? record.requestedAtSecs
        case .switched(let receipt): return receipt.committedAtSecs
        case .copied(let copy): return copy.copiedAtSecs
        }
    }

    /// Vapor moved the session along by itself, so the row carries the Vapor mark.
    public var byVapor: Bool {
        switch kind {
        case .approval(let record): return record.state == .approved || record.state == .reviewing
        // A committed handoff is the rotation Vapor runs at a usage limit.
        case .switched: return true
        // Vapor answered the client's question to make the copy.
        case .copied: return true
        }
    }
}

/// The approvals, switches, and native session copies each wrapper session has seen since
/// the app connected.
///
/// Bounded: each session keeps its newest `perSessionLimit` rows, and the whole log at most
/// `sessionLimit` sessions, so a long-lived app holds a fixed amount.
public struct SessionActivityLog: Equatable, Sendable {
    public static let perSessionLimit = 60
    public static let sessionLimit = 200

    public private(set) var approvals: [SessionKey: [String: ApprovalRecord]] = [:]
    public private(set) var switches: [SessionKey: [HandoffReceipt]] = [:]
    public private(set) var copies: [SessionKey: [NativeSessionCopy]] = [:]
    /// Last time each session changed, used to drop the oldest session past the limit.
    private var touchedAt: [SessionKey: UInt64] = [:]

    // A new socket can replace its feed and visible tasks. Keep evidence
    // beside the open records it describes, never a prompt or transcript.
    fileprivate struct Pending: Equatable, Sendable {
        struct Wait: Equatable, Sendable {
            let taskID: String
            let hostID: String?
            let request: TaskAttention
            let ids: Set<String>
        }
        var ids: Set<String>
        var wait: Wait?
    }
    fileprivate var pending: [SessionKey: Pending] = [:]
    var hasPendingApprovals: Bool { !pending.isEmpty }

    mutating func rememberOpenApprovals(_ tasks: [TaskRecord]) {
        guard !approvals.isEmpty else { pending.removeAll(); return }
        let waiting = tasks.filter { $0.needsYou && $0.attention?.kind == .permission }
        var next: [SessionKey: Pending] = [:]
        for (key, records) in approvals {
            let ids = Set(records.values.lazy.filter { !$0.state.isFinal }.map(\.approvalId))
            guard !ids.isEmpty else { continue }
            let matches = waiting.filter { SessionKey(task: $0)?.matches(key) == true }
            let current = matches.first { SessionKey(task: $0) == key } ?? (matches.count == 1 ? matches.first : nil)
            // A new record can arrive before its task and then lose the
            // socket again. Never attach that record to the older wait.
            var wait = pending[key]?.wait
            if wait?.ids.isDisjoint(with: ids) == true { wait = nil }
            if let current, let request = current.attention,
               !SessionIdentity.same(current.id, wait?.taskID) || !SessionIdentity.same(current.hostId, wait?.hostID)
                || request.sinceSecs != wait?.request.sinceSecs || !SessionIdentity.same(request.message, wait?.request.message) {
                wait = Pending.Wait(taskID: current.id, hostID: current.hostId, request: request, ids: ids)
            }
            next[key] = Pending(ids: ids, wait: wait)
        }
        pending = next
    }

    mutating func confirmOpenApprovals(keeping waiting: [SessionKey]) {
        dropOpen(keeping: waiting, among: pending.mapValues(\.ids))
        pending.removeAll()
    }

    public init() {}

    /// Applies a newer copy of a request. A copy that would undo a final answer, such as a
    /// `reviewing` that arrives after `approved`, is out of order and ignored.
    public mutating func apply(_ record: ApprovalRecord, hostId: String?) {
        let key = SessionKey(hostId: hostId, sessionId: record.sessionId)
        // A record delivered by this socket is independent of the older wait.
        pending[key]?.ids.remove(record.approvalId)
        if pending[key]?.ids.isEmpty == true { pending[key] = nil }
        var rows = approvals[key] ?? [:]
        if let existing = rows[record.approvalId] {
            if existing.state == .approved || existing.state == .answered { return }
            if record.precedence < existing.precedence { return }
            if record.precedence == existing.precedence,
               let old = existing.decidedAtSecs, let new = record.decidedAtSecs, new < old { return }
        }
        rows[record.approvalId] = record
        if rows.count > Self.perSessionLimit {
            let oldest = rows.values.sorted { ($0.requestedAtSecs, $0.approvalId) < ($1.requestedAtSecs, $1.approvalId) }
            for record in oldest.prefix(rows.count - Self.perSessionLimit) {
                rows[record.approvalId] = nil
            }
        }
        approvals[key] = rows
        touch(key, at: record.decidedAtSecs ?? record.requestedAtSecs)
    }

    public mutating func apply(_ receipt: HandoffReceipt, hostId: String?) {
        let key = SessionKey(hostId: hostId, sessionId: receipt.sessionId)
        var rows = switches[key] ?? []
        guard !rows.contains(where: { $0.swapEpoch == receipt.swapEpoch }) else { return }
        rows.append(receipt)
        if rows.count > Self.perSessionLimit {
            rows.sort { $0.committedAtSecs < $1.committedAtSecs }
            rows.removeFirst(rows.count - Self.perSessionLimit)
        }
        switches[key] = rows
        touch(key, at: receipt.committedAtSecs)
    }

    public mutating func apply(_ copy: NativeSessionCopy, hostId: String?) {
        let key = SessionKey(hostId: hostId, sessionId: copy.sessionId)
        var rows = copies[key] ?? []
        // A later report of the same copy replaces the row, which keeps its identity.
        let id = SessionActivityEntry(kind: .copied(copy)).id
        if let at = rows.firstIndex(where: { SessionActivityEntry(kind: .copied($0)).id == id }) {
            rows[at] = copy
        } else {
            rows.append(copy)
        }
        if rows.count > Self.perSessionLimit {
            rows.sort { $0.copiedAtSecs < $1.copiedAtSecs }
            rows.removeFirst(rows.count - Self.perSessionLimit)
        }
        copies[key] = rows
        touch(key, at: copy.copiedAtSecs)
    }

    /// The keys a session's rows may sit under. A local daemon sends events with no host
    /// but stamps its host id on the session records it lists, and a session listed with no
    /// host matches any host: the same leniency `PoolReducer` gives task ids.
    func keys(sessionId: String, hostId: String?) -> [SessionKey] {
        let all = Set(approvals.keys).union(switches.keys).union(copies.keys)
        let session = SessionKey(hostId: hostId, sessionId: sessionId)
        return all.filter { $0.matches(session) }.sorted {
            ($0.hostId ?? "").utf8.lexicographicallyPrecedes(($1.hostId ?? "").utf8)
        }
    }

    /// The session's rows, newest first.
    public func entries(for key: SessionKey) -> [SessionActivityEntry] {
        var rows: [SessionActivityEntry] = []
        for key in keys(sessionId: key.sessionId, hostId: key.hostId) {
            rows += (approvals[key]?.values).map { $0.map { SessionActivityEntry(kind: .approval($0)) } } ?? []
            rows += (switches[key] ?? []).map { SessionActivityEntry(kind: .switched($0)) }
            rows += (copies[key] ?? []).map { SessionActivityEntry(kind: .copied($0)) }
        }
        return rows.sorted { lhs, rhs in
            lhs.atSecs != rhs.atSecs ? lhs.atSecs > rhs.atSecs : lhs.id > rhs.id
        }
    }

    /// The newest escalated request in this session.
    public func escalated(for key: SessionKey) -> ApprovalRecord? {
        keys(sessionId: key.sessionId, hostId: key.hostId)
            .flatMap { approvals[$0]?.values.filter { $0.state == .escalated } ?? [] }
            .max { ($0.requestedAtSecs, $0.approvalId) < ($1.requestedAtSecs, $1.approvalId) }
    }

    /// How many requests Vapor approved by itself in this session.
    public func approvedByVaporCount(for key: SessionKey) -> Int {
        keys(sessionId: key.sessionId, hostId: key.hostId)
            .reduce(0) { $0 + (approvals[$1]?.values.filter { $0.state == .approved }.count ?? 0) }
    }

    /// Drops requests that were still open when the connection was lost, unless their
    /// session is waiting on the person now. The daemon does not resend a request's final
    /// copy after a reconnect, so an open copy kept past one would never close.
    public mutating func dropOpen(keeping waiting: [SessionKey], among candidates: [SessionKey: Set<String>]? = nil) {
        for key in Array(approvals.keys) {
            let stillWaiting = waiting.contains { $0.matches(key) }
            guard !stillWaiting, var rows = approvals[key] else { continue }
            if let candidates {
                guard let ids = candidates[key] else { continue }
                rows = rows.filter { $0.value.state.isFinal || !ids.contains($0.key) }
            } else {
                rows = rows.filter { $0.value.state.isFinal }
            }
            approvals[key] = rows.isEmpty ? nil : rows
        }
    }

    private mutating func touch(_ key: SessionKey, at secs: UInt64) {
        touchedAt[key] = max(touchedAt[key] ?? 0, secs)
        guard touchedAt.count > Self.sessionLimit,
              let oldest = touchedAt.min(by: { $0.value < $1.value })?.key else { return }
        touchedAt[oldest] = nil
        approvals[oldest] = nil
        pending[oldest] = nil
        switches[oldest] = nil
        copies[oldest] = nil
    }
}

// MARK: - Words

/// Interface text for approval rows. Uses the glossary's "needs you", never "blocked".
public enum ApprovalPresentation {
    /// The client's request on one line, cut to fit a row.
    public static func summaryLine(_ record: ApprovalRecord, limit: Int = 160) -> String {
        oneLine(record.summary, limit: limit)
    }

    /// Joins a text's lines into one line and cuts it to `limit` characters.
    static func oneLine(_ text: String, limit: Int) -> String {
        let flat = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard flat.count > limit else { return flat }
        return String(flat.prefix(max(1, limit - 1))) + "…"
    }

    /// The host reports whole seconds. Only an automatic approval gives
    /// us an end time that excludes the wait for a person.
    /// spec[impl approval-request.review-not-needs-you]
    public static func outcome(_ record: ApprovalRecord, nowSecs: UInt64? = nil) -> String {
        func elapsed(until end: UInt64?) -> String? {
            guard let end, record.requestedAtSecs > 0, end > record.requestedAtSecs else { return nil }
            return DurationFormatter.formatElapsed(since: record.requestedAtSecs, nowSecs: end)
        }

        switch record.state {
        case .reviewing:
            guard let age = elapsed(until: nowSecs) else { return "Vapor is reviewing" }
            return "In review for \(age)"
        case .approved:
            guard let duration = elapsed(until: record.decidedAtSecs) else { return "Vapor approved" }
            return "Vapor approved in \(duration)"
        case .escalated: return "Needs you"
        case .answered: return "You answered"
        case .withdrawn: return "No answer confirmed"
        case .other(let raw): return raw.capitalized
        }
    }

    /// A review explains the handoff. Only an observed event can explain how it ended.
    /// spec[impl timeline.approval.shown]
    public static func closingEvent(_ record: ApprovalRecord) -> String? {
        guard record.state == .withdrawn, let event = record.withdrawnOn else { return nil }
        switch event {
        case .clientMovedOn: return "The client moved on"
        case .differentRequest: return "Another request replaced this one"
        case .menuDisappeared: return "The menu disappeared"
        case .otherDialog: return "Another dialog replaced the request"
        case .clientExited: return "The client exited"
        case .clientSwitched: return "The session switched clients"
        case .interrupted: return "The session ended without a complete final screen"
        case .sessionEnded: return "The session ended"
        case .unmeasured: return nil
        }
    }

    /// The host can keep an earlier handoff instruction after the request closes.
    /// Quote it as history in the activity details and in recent decisions.
    /// spec[impl approval-request.left-needs-you]
    public static func reviewMessage(_ record: ApprovalRecord, characterLimit: Int? = nil) -> String? {
        guard let rationale = record.rationale else { return nil }
        let message = characterLimit.map { oneLine(rationale, limit: $0) }
            ?? rationale.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return nil }
        if record.state == .withdrawn || record.state == .answered {
            return "Vapor last reported “\(message)”"
        }
        return message
    }

    /// Leave the full review and the client's reason for asking in the activity details.
    public static func lastReason(_ record: ApprovalRecord, limit: Int = 160) -> String? {
        guard record.state == .withdrawn || record.state == .escalated else { return nil }
        return reviewMessage(record, characterLimit: limit)
    }

    /// "Approve to run" and so on, for the request a person is asked to answer.
    public static func question(_ record: ApprovalRecord) -> String {
        "Approve to \(record.kind.verb): \(summaryLine(record, limit: 120))"
    }

    /// "sol on Codex": which model judged the request.
    public static func judgeLine(_ judge: ApprovalJudge) -> String {
        "\(judge.model) on \(judge.provider.displayName)"
    }

    /// One line for a switch: "Moved from A to B (Claude)".
    public static func switchLine(_ receipt: HandoffReceipt, label: (String) -> String) -> String {
        "Moved from \(label(receipt.fromAccount)) to \(label(receipt.toAccount)) (\(receipt.toProvider.displayName))"
    }

    /// Why Vapor switched the session, on one line cut to fit a row, or `nil` when the
    /// daemon sent no reason.
    public static func switchReason(_ receipt: HandoffReceipt, limit: Int = 160) -> String? {
        let line = oneLine(receipt.reason ?? "", limit: limit)
        return line.isEmpty ? nil : line
    }

    /// The row title for a native session copy, by what became of it.
    public static func copyOutcome(_ copy: NativeSessionCopy) -> String {
        switch copy.outcome {
        case .continued: return "Vapor copied the session's history"
        case .removed: return "Vapor removed an unused copy"
        case .kept: return "Vapor left a copy in place"
        case .placementKept: return "Vapor left the session's history in place"
        case .unknown: return "Vapor made a copy"
        }
    }

    /// Where the copy went, on one line.
    public static func copyLine(_ copy: NativeSessionCopy, label: (String) -> String) -> String {
        switch copy.outcome {
        case .continued: return "Copied from another login to \(label(copy.accountId)) (\(copy.provider.displayName))"
        case .removed: return "On \(label(copy.accountId)), which the switch passed over"
        case .kept: return "On \(label(copy.accountId)), left where it was made; the session does not continue on it"
        case .placementKept: return "On \(label(copy.accountId)), kept because Vapor could not show it was unused"
        case .unknown: return "On \(label(copy.accountId)) (\(copy.provider.displayName))"
        }
    }
}

// MARK: - Notifications that stay until answered

/// Compact session evidence for notifications. The display keeps the most recent rows, but
/// a delivered notification can belong to an older session. Keep enough of an open question
/// to recognize a redraw without retaining its entire task.
public struct NeedsYouNotificationSnapshot: Sendable {
    private final class Question: Equatable, Sendable {
        let session: String
        let created: UInt64
        let request: TaskAttention

        init?(_ task: TaskRecord) {
            guard let request = task.attention, request.kind == .question,
                  let session = task.sessionId, !session.isEmpty else { return nil }
            self.session = session
            created = task.createdAtSecs
            self.request = request
        }

        static func == (lhs: Question, rhs: Question) -> Bool {
            lhs.created == rhs.created && SessionIdentity.same(lhs.session, rhs.session)
                && lhs.request.sinceSecs == rhs.request.sinceSecs
                && SessionIdentity.same(lhs.request.message, rhs.request.message)
        }
    }

    private struct Row: Sendable {
        let updated: UInt64
        let open: Bool
        let host: String?
        var question: Question?
    }
    private var rows: [String: Row] = [:]
    // A long session list usually spans only a few Macs. During replay,
    // probe one key per host instead of scanning the list on every event
    // that omits its host. A stale host cannot match without a current row.
    // Limit both the retained prefixes and the work to build lookup keys.
    // Longer IDs and lists with more than 16 hosts use the full scan.
    private static let maxComponentBytes = 256
    private var hostComponents: Set<String>?
    // A list can be decoded before the feed knows whether there was a gap.
    // The feed consumes or discards this evidence before tracking notifications.
    private var permissionWaits: [String: (session: SessionKey, request: TaskAttention)]?

    public init(_ tasks: [TaskRecord]) {
        self.init(tasks, collectingPermissionWaits: false)
    }

    init(_ tasks: [TaskRecord], collectingPermissionWaits: Bool) {
        if collectingPermissionWaits { permissionWaits = [:] }
        if tasks.count > PoolState.maxTrackedTasks { hostComponents = [] }
        rows.reserveCapacity(tasks.count)
        for task in tasks { update(task, onlyTracked: false) }
    }

    mutating func discardPermissionWaits() {
        permissionWaits = nil
    }

    mutating func takePermissionWaits() -> [SessionKey] {
        defer { permissionWaits = nil }
        return permissionWaits?.values.map(\.session) ?? []
    }

    // spec[impl approval-request.left-needs-you]
    // A wrapper can replace a permission during a disconnect, even within one
    // second. The text distinguishes those waits. The socket removes fresh
    // records from the set of unconfirmed IDs.
    func retireReplacedPermissions(in activity: inout SessionActivityLog, removedFrom previous: [TaskRecord] = []) {
        var retired: [SessionKey: Set<String>] = [:]
        for (key, held) in activity.pending {
            guard let wait = held.wait,
                  let id = identifier(id: wait.taskID, host: wait.hostID, onlyTracked: false) else { continue }
            let before = wait.request
            if let current = permissionWaits?[id] {
                if current.session.matches(key), current.request.sinceSecs == before.sinceSecs,
                   SessionIdentity.same(current.request.message, before.message) { continue }
            } else if !previous.contains(where: { SessionIdentity.same($0.id, wait.taskID) && SessionKey(task: $0)?.matches(key) == true }) {
                // Absence from a fallback list alone cannot settle a request.
                continue
            }
            retired[key] = held.ids.intersection(wait.ids)
            let remaining = held.ids.subtracting(wait.ids)
            activity.pending[key] = remaining.isEmpty ? nil : .init(ids: remaining, wait: nil)
        }
        if !retired.isEmpty { activity.dropOpen(keeping: [], among: retired) }
    }

    public var openIdentifiers: Set<String> {
        Set(rows.compactMap { $0.value.open ? $0.key : nil })
    }

    public mutating func retainOpen(among identifiers: Set<String>, continuing previous: Self? = nil) {
        rows = rows.filter { $0.value.open && identifiers.contains($0.key) }
        hostComponents = nil
        // Each session reuses its notification identifier. A list can reveal
        // a new question under it before the event that will post the alert.
        if let previous {
            for (id, row) in rows where row.question != previous.rows[id]?.question {
                rows[id]?.question = nil
            }
        }
    }

    // The system inventory runs once per connection. Keep a question posted
    // later until an answer, a removal or the next complete list retires it.
    package mutating func postedQuestion(_ task: TaskRecord) {
        guard task.needsYou, task.attention?.kind == .question else { return }
        update(task, onlyTracked: false)
    }

    /// A different pane can show the same request. Its location alone proves nothing
    /// about which wrapper asked the question or whether someone answered it.
    func containsQuestion(_ task: TaskRecord) -> Bool {
        guard task.attention?.kind == .question,
              let prior = rows[NeedsYouReminders.identifier(for: task)]?.question else { return false }
        return prior == Question(task)
    }

    /// Returns the identifier if the event resolves an open request. Host-qualified identity and
    /// the task's update clock still apply when the session falls outside the visible rows.
    @discardableResult
    public mutating func apply(_ event: PoolEvent, host: String?, onlyTracked: Bool = false) -> String? {
        switch event {
        case .taskUpdated(var task):
            if let host, let reported = task.hostId, !SessionIdentity.same(host, reported) { return nil }
            task.hostId = task.hostId ?? host
            guard let matched = identifier(id: task.id, host: task.hostId, onlyTracked: onlyTracked) else { return nil }
            task.hostId = task.hostId ?? rows[matched]?.host
            return update(task, onlyTracked: onlyTracked, matching: matched)
        case .taskRemoved(let id):
            guard let identifier = identifier(id: id, host: host, onlyTracked: onlyTracked) else { return nil }
            permissionWaits?[identifier] = nil
            return rows.removeValue(forKey: identifier)?.open == true ? identifier : nil
        default:
            return nil
        }
    }

    // spec[impl notification.needs-you.withdrawn]
    // A local socket can omit the host on a task from a host-qualified list.
    // Match PoolReducer.taskMatch while we have the whole list. After pruning,
    // a unique remaining notification cannot establish that the task is unique.
    private func identifier(id: String, host: String?, onlyTracked: Bool) -> String? {
        let exact = "needs_you:" + SessionIdentity.key(host: host, id: id)
        if onlyTracked || rows[exact] != nil { return exact }
        let suffix = ":" + SessionIdentity.component(id)
        let bare = "needs_you" + suffix
        if host != nil && rows[bare] == nil { return exact }
        if let hostComponents, id.utf8.count <= Self.maxComponentBytes {
            // The exact lookup and the guard above already checked the bare key.
            var candidate: String? = host == nil ? nil : bare
            for component in hostComponents {
                let key = "needs_you:" + component + suffix
                guard rows[key] != nil else { continue }
                if candidate != nil { return host == nil ? nil : exact }
                candidate = key
            }
            return candidate ?? exact
        }
        var candidate: String?
        for key in rows.keys where key.hasSuffix(suffix) {
            if candidate != nil { return host == nil ? nil : exact }
            candidate = key
        }
        return candidate ?? exact
    }

    private mutating func rememberHost(_ host: String?) {
        guard hostComponents != nil, let host else { return }
        guard host.utf8.count <= Self.maxComponentBytes else {
            hostComponents = nil
            return
        }
        hostComponents?.insert(SessionIdentity.component(host))
        if let count = hostComponents?.count, count > 16 { hostComponents = nil }
    }

    @discardableResult
    private mutating func update(_ task: TaskRecord, onlyTracked: Bool, matching: String? = nil) -> String? {
        let identifier = NeedsYouReminders.identifier(for: task)
        let prior = matching ?? identifier
        let previous = rows[prior]
        guard !onlyTracked || previous != nil,
              task.updatedAtSecs >= (previous?.updated ?? 0) else { return nil }
        if prior != identifier {
            rows[prior] = nil
            permissionWaits?[prior] = nil
        }
        if permissionWaits != nil, task.needsYou, let request = task.attention, request.kind == .permission,
           let key = SessionKey(task: task) {
            permissionWaits?[identifier] = (key, request)
        } else {
            permissionWaits?[identifier] = nil
        }
        if onlyTracked && !task.needsYou {
            rows.removeValue(forKey: identifier)
        } else {
            if previous == nil || prior != identifier { rememberHost(task.hostId) }
            let question = task.needsYou ? Question(task) : nil
            rows[identifier] = Row(updated: task.updatedAtSecs, open: task.needsYou, host: task.hostId,
                                   question: onlyTracked && question != previous?.question ? nil : question)
        }
        return previous?.open == true && (!task.needsYou || prior != identifier) ? prior : nil
    }
}

/// When to remind the person about a session that still needs them, and which delivered
/// notifications to withdraw because their request was answered.
///
/// Each session has one notification identifier, so a reminder replaces the earlier banner
/// instead of stacking. Reminders stop once the person has opened Vapor after the
/// notification was shown: they have seen it, and the badge keeps counting.
public struct NeedsYouReminders: Equatable, Sendable {
    /// Gaps before the first, second, and every later reminder.
    public static let schedule: [UInt64] = [10 * 60, 30 * 60]
    /// No more reminders after this many, so a session left overnight does not ring all night.
    public static let maxReminders = 4

    public struct Open: Equatable, Sendable {
        public let identifier: String
        public var sinceSecs: UInt64
        public var notifiedAtSecs: UInt64
        public var reminders: Int
        public var seen: Bool
    }

    public private(set) var open: [String: Open] = [:]

    public init() {}

    /// The notification identifier for a session that needs you.
    public static func identifier(for task: TaskRecord) -> String {
        "needs_you:\(task.hostIdentity)"
    }

    /// Records that a needs-you notification was posted.
    public mutating func posted(_ intent: NotificationIntent, sinceSecs: UInt64, nowSecs: UInt64) {
        open[intent.identifier] = Open(
            identifier: intent.identifier,
            sinceSecs: sinceSecs,
            notifiedAtSecs: nowSecs,
            reminders: 0,
            seen: false
        )
    }

    /// The person opened Vapor: every open notification has been seen.
    public mutating func markSeen() {
        for key in open.keys { open[key]?.seen = true }
    }

    /// Compares the sessions that need you now with the open notifications.
    ///
    /// Returns the identifiers to withdraw, for sessions whose request was answered on any
    /// path or that were removed, and the sessions whose request changed under an open
    /// notification. Those need their notification refreshed even when the reducer's
    /// cooldown held back a new one, or the banner would keep showing the old request.
    public mutating func reconcile(needsYou tasks: [TaskRecord]) -> (withdraw: [String], refresh: [TaskRecord]) {
        var current: [String: TaskRecord] = [:]
        for task in tasks where current[Self.identifier(for: task)] == nil {
            current[Self.identifier(for: task)] = task
        }
        var withdrawn: [String] = []
        var refresh: [TaskRecord] = []
        for (identifier, entry) in open {
            guard let task = current[identifier] else {
                open[identifier] = nil
                withdrawn.append(identifier)
                continue
            }
            let since = task.attention?.sinceSecs ?? 0
            if since != entry.sinceSecs {
                open[identifier]?.sinceSecs = since
                refresh.append(task)
            }
        }
        return (withdrawn.sorted(), refresh.sorted { $0.hostIdentity < $1.hostIdentity })
    }

    /// Reminders due at `nowSecs`, for sessions still waiting that nobody has looked at.
    /// `approval` gives the request a session waits on, so a reminder repeats what is asked.
    public mutating func due(
        needsYou tasks: [TaskRecord],
        nowSecs: UInt64,
        approval: (TaskRecord) -> ApprovalRecord? = { _ in nil }
    ) -> [NotificationIntent] {
        var intents: [NotificationIntent] = []
        for task in tasks {
            let identifier = Self.identifier(for: task)
            guard var entry = open[identifier], !entry.seen, entry.reminders < Self.maxReminders else { continue }
            let gap = Self.schedule[min(entry.reminders, Self.schedule.count - 1)]
            guard nowSecs >= entry.notifiedAtSecs, nowSecs - entry.notifiedAtSecs >= gap else { continue }
            entry.reminders += 1
            entry.notifiedAtSecs = nowSecs
            open[identifier] = entry
            let waited = nowSecs >= entry.sinceSecs ? nowSecs - entry.sinceSecs : 0
            let base = NotificationPolicy.needsYouIntent(task: task, approval: approval(task))
            intents.append(NotificationIntent(
                identifier: identifier,
                title: base.title,
                body: "Waiting \(Self.minutes(waited)). \(base.body)",
                category: base.category,
                accountId: base.accountId
            ))
        }
        return intents
    }

    static func minutes(_ secs: UInt64) -> String {
        let minutes = secs / 60
        if minutes < 60 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        let hours = minutes / 60
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }
}
