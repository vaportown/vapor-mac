// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension ProviderKind {
    /// A provider name from the session list is not necessarily a CLI argument.
    public var localLaunchArgument: String? {
        switch self {
        case .claude, .codex: rawValue
        case .antigravity: "agy"
        case .unknown: nil
        }
    }
}

/// A prompt the person sent that the daemon has not answered for yet. It is listed at once
/// as "Queued" so dispatch feels instant, and turns into the daemon's session in place: the
/// row keeps its identity, so the list animates one row changing state instead of one row
/// leaving and another arriving.
public struct PendingDispatch: Equatable, Hashable, Identifiable, Sendable {
    /// Why a prompt has no session, which decides whether one can yet appear for it.
    public enum FailureCause: String, CaseIterable, Equatable, Hashable, Sendable {
        /// The daemon answered with an error, or the prompt could not be sent as written.
        case refused
        /// No connection was made, so nothing reached the daemon.
        case unreachable
        /// The request was sent and no answer came back in time.
        case timedOut
        /// The connection or command ended without a usable launch receipt.
        case unconfirmed
        /// Vapor quit while the prompt was queued.
        case interrupted

        /// The daemon may have taken the prompt: its session can appear after the app
        /// stopped waiting, so the outcome is unknown and not a failure yet. A relay
        /// answer of 504 or 408 is the same case: the host may have taken the prompt.
        public var mayStillStart: Bool { self == .timedOut || self == .interrupted || self == .unconfirmed }
    }

    public enum Phase: Equatable, Hashable, Sendable {
        /// On its way to the daemon, which is opening a pane in Rex.
        case queued
        /// No session came back, for the given reason. The prompt is kept so it can be
        /// sent again or put back in the composer.
        case failed(String, FailureCause)
    }

    /// A queued prompt is called slow after this long without an answer.
    public static let slowAfterSecs: UInt64 = 10

    /// Limit matching by prompt and time. A missing match cannot prove a launch failed.
    public static let lateSessionWindowSecs: UInt64 = 15 * 60

    /// Local row identity (`dispatch-<uuid>`), never sent to the daemon.
    public let id: String
    public let prompt: String
    /// The composer text and attachments exactly as they were, to restore on Edit.
    public let composerText: String
    public let attachments: [ComposerAttachment]
    public let project: String?
    public let provider: ProviderKind?
    public let route: SessionModelPreference?
    /// The Mac the prompt was aimed at; `nil` lets the daemon decide.
    public internal(set) var hostId: String?
    /// Set before the first local write. A surviving ID can only be checked.
    public internal(set) var launchID: String?
    /// Keep a lookup distinct from a second send. If a session may already be
    /// open, show the duplicate warning beside the action in the prompt panel.
    public enum Recovery: String, Sendable {
        case checkLaunch = "Check launch"
        case retry = "Retry"
        case sendAgain = "Send again"

        public var allowsQuickAction: Bool { self != .sendAgain }
    }

    public var recovery: Recovery {
        if launchID != nil { return .checkLaunch }
        return mayStillStart ? .sendAgain : .retry
    }

    public var retryLabel: String { recovery.rawValue }

    /// A provider choice and a model preference are separate launch requests.
    public var canTrackLaunch: Bool {
        guard let provider else { return route != nil }
        return route == nil && provider.localLaunchArgument != nil &&
            connection == RelayConnectionMode.local(.defaultLocal).connectionKey
    }

    /// Disk recovery, the Check launch button, and the CLI require the same request ID and host.
    public static func isValidLaunchID(_ id: String, on host: String?) -> Bool {
        guard let host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A request and its read-only check share one row while waiting on this host.
    public var launchHelp: String? {
        guard launchID != nil else { return nil }
        return isFailed
            ? "Check launch looks up your request on this Mac. It never opens another pane. Editing and sending again can open a second session."
            : "Vapor is waiting for this Mac to confirm the launch."
    }
    /// The connection the prompt was sent on (`RelayConnectionMode.connectionKey`): the
    /// row is matched and retried only there. `nil` is unknown: the row is listed on
    /// every connection, so that it can be dismissed, and matches no session.
    public let connection: String?
    /// The sessions with this prompt that were listed when this attempt was sent
    /// (`TaskRecord.hostIdentity`). None of them can be this prompt's session, whatever
    /// the daemon's clock says. `nil` when the list was not current at the send: then
    /// nothing is known, and the row takes no session by guess.
    public internal(set) var knownSessions: Set<String>?
    /// When this attempt was sent. A retry moves it, so a retry never adopts the session
    /// an earlier attempt left behind.
    public internal(set) var sentAtSecs: UInt64
    public var phase: Phase
    /// The session already seen in the task list for this attempt, while its request is
    /// still open. The row is hidden then: the session is drawn under this row's key.
    public internal(set) var linkedTask: String?

    public init(
        id: String = "dispatch-\(UUID().uuidString.lowercased())",
        prompt: String,
        composerText: String,
        attachments: [ComposerAttachment] = [],
        project: String?,
        provider: ProviderKind?,
        route: SessionModelPreference? = nil,
        hostId: String?,
        launchID: String? = nil,
        connection: String? = nil,
        knownSessions: Set<String>? = nil,
        createdAtSecs: UInt64,
        phase: Phase = .queued
    ) {
        self.id = id
        self.prompt = prompt
        self.composerText = composerText
        self.attachments = attachments
        self.project = project
        self.route = route
        self.provider = provider
        self.hostId = hostId
        self.launchID = launchID
        self.connection = connection
        self.knownSessions = knownSessions
        self.sentAtSecs = createdAtSecs
        self.phase = phase
        self.linkedTask = nil
    }

    public var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    public var failureMessage: String? {
        if case .failed(let message, _) = phase { return message }
        return nil
    }

    public var failureCause: FailureCause? {
        if case .failed(_, let cause) = phase { return cause }
        return nil
    }

    /// No answer came back, so the daemon may have taken the prompt. Whether its session
    /// can yet appear depends on the time: see `awaitsSession(nowSecs:)`.
    public var mayStillStart: Bool { failureCause?.mayStillStart == true }

    /// No answer came back and the window for a late session is open: the row says the
    /// session may open late. Wait for a current list on this connection and keep
    /// waiting while a listed session may be this prompt's.
    public func awaitsSession(nowSecs: UInt64, sessionsListed: Bool = true, candidateListed: Bool = false) -> Bool {
        mayStillStart && (!sessionsListed || candidateListed || nowSecs <= sentAtSecs + Self.lateSessionWindowSecs)
    }

    /// Queued for longer than a dispatch takes on a responsive daemon.
    public func isSlow(nowSecs: UInt64) -> Bool {
        phase == .queued && nowSecs >= sentAtSecs + Self.slowAfterSecs
    }

    /// The state in a few words, for the panel and for VoiceOver.
    public var stateLabel: String { stateLabel(nowSecs: sentAtSecs) }

    public func stateLabel(nowSecs: UInt64, sessionsListed: Bool = true, candidateListed: Bool = false) -> String {
        if launchID != nil { return isFailed ? "Launch unconfirmed" : "Waiting for this Mac" }
        guard isFailed else { return "Queued" }
        guard mayStillStart else { return "Couldn't start" }
        if failureCause == .unconfirmed { return "Launch unconfirmed" }
        return awaitsSession(nowSecs: nowSecs, sessionsListed: sessionsListed, candidateListed: candidateListed)
            ? "No answer yet" : "Launch unconfirmed"
    }

    /// The row title: the first non-empty line of the prompt, like a session's.
    public var title: String {
        let firstLine = prompt
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        return firstLine.isEmpty ? "Untitled session" : String(firstLine.prefix(80))
    }

    /// The muted second line.
    public var metaLine: String { metaLine(nowSecs: sentAtSecs) }

    /// The second line at `nowSecs`: a prompt queued past `slowAfterSecs` says so, so a
    /// long wait is never silent.
    public func metaLine(nowSecs: UInt64, sessionsListed: Bool = true, candidateListed: Bool = false) -> String {
        var parts: [String] = []
        if let project = project?.trimmingCharacters(in: .whitespacesAndNewlines), !project.isEmpty {
            parts.append(project)
        }
        switch phase {
        case .queued where launchID != nil:
            parts.append(stateLabel)
        case .queued:
            parts.append(isSlow(nowSecs: nowSecs) ? "Queued · taking longer than usual" : "Queued")
        case .failed where connection == nil:
            parts.append("Original connection unknown · review prompt")
        case .failed where launchID != nil:
            parts.append("Launch unconfirmed · choose Check launch")
        case .failed where mayStillStart && candidateListed:
            parts.append("No answer yet · a listed session may be this one")
        case .failed(_, .unconfirmed):
            parts.append("Launch unconfirmed · check sessions before sending again")
        case .failed where mayStillStart && !awaitsSession(nowSecs: nowSecs, sessionsListed: sessionsListed):
            parts.append("Check sessions before sending again · no answer in \(Self.lateSessionWindowSecs / 60) minutes")
        case .failed(_, .timedOut):
            parts.append("No answer yet · the session may open late")
        case .failed(_, .interrupted):
            parts.append("Vapor quit before an answer · the session may open late")
        case .failed(let message, _):
            let line = TaskPresentation.oneLine(message)
            parts.append(line.isEmpty ? "Couldn't start" : "Couldn't start: \(line)")
        }
        return parts.joined(separator: " · ")
    }
}

/// Queued dispatches plus the link from each daemon session back to the row it grew from.
///
/// A row is a prompt the person sent, so it is never removed on a guess that could be
/// wrong. Three things remove one: the person dismisses it (`remove`), the daemon's
/// reply names its session (`resolve`), or `reconcile` adopts a session for it with no
/// other reading possible (`adoptable`). A row left beside its own session is a small
/// fault; a prompt that vanished is not acceptable.
///
/// Rules:
/// - `enqueue` lists the prompt immediately.
/// - `reconcile` links a queued row to its session when the session reaches the list
///   before the HTTP reply (vapord stores it before opening the pane). The link is for
///   display only: the row is hidden behind the session and stays in the ledger and in
///   the file until its request settles.
/// - `resolve` (the daemon answered) drops the row and links the answered session. A row
///   that was shown as that session by a guess is listed again.
/// - `fail` keeps the row with Retry and undoes its display link. A failed session the
///   daemon stored for the same attempt is hidden behind it: one prompt, one row. A
///   session that is not failed is never hidden.
/// - A row whose request went unanswered (`FailureCause.mayStillStart`) is an unknown
///   outcome. `reconcile` turns it into its session only when the match is unambiguous.
/// - A session is this row's only if it was not listed when the prompt was sent
///   (`PendingDispatch.knownSessions`). The daemon's clock is a second, wide guard.
/// - An unanswered attempt whose row is gone or was sent again (`ghosts`) may yet open a
///   session. No other row takes a session that could be such an attempt's.
/// - A row is matched only on the connection it was sent on.
/// - Links are forgotten once their session has left the list or finished.
public struct PendingDispatchLedger: Equatable, Sendable {
    /// What the list shows: the connection in use, the Macs it reaches, and whether its
    /// session list has loaded.
    public struct Scope: Equatable, Sendable {
        /// `RelayConnectionMode.connectionKey`.
        public var connection: String
        /// The Macs a relay connection lists. Zero means they have not loaded, which is
        /// not one Mac.
        public var hostCount: Int
        /// The session list was loaded on this connection and is being kept up to date.
        /// Without it nothing is adopted: a session that is not listed yet could be the
        /// better match.
        public var sessionsCurrent: Bool

        public init(connection: String, hostCount: Int, sessionsCurrent: Bool) {
            self.connection = connection
            self.hostCount = hostCount
            self.sessionsCurrent = sessionsCurrent
        }

        /// A direct connection to one daemon reaches one Mac.
        public var isLocal: Bool { connection.hasPrefix(RelayConnectionMode.localKeyPrefix) }
    }

    /// Newest first, like the task list. Includes rows hidden behind a linked session
    /// and rows sent on other connections.
    public private(set) var pending: [PendingDispatch] = []
    /// Session `hostIdentity` → the queued row id it is drawn under.
    public private(set) var aliases: [String: String] = [:]
    /// Failed daemon sessions shown as a failed queued row instead: session
    /// `hostIdentity` → that row's id. Only a failed session is ever here.
    private var hidden: [String: String] = [:]
    /// Session `hostIdentity` → the unanswered row it replaced, kept while the link
    /// lasts. If the session turns out to answer another row, this one is listed again.
    private var adopted: [String: PendingDispatch] = [:]
    /// Unanswered attempts that no row stands for any more: the row was dismissed, sent
    /// again, or became another session. Each may yet open a session, which is not to be
    /// taken for another row's, so a session that could be a ghost's is adopted by no
    /// row but the ghost's own (same id). The latest few are kept, in memory only.
    private var ghosts: [PendingDispatch] = []
    private static let ghostsKept = 32
    /// Sessions that are accounted for (`hostIdentity`): named by a reply, or adopted.
    /// None is taken again by guess if the list is emptied and loaded again. The latest
    /// few are kept.
    private var claimed: [String] = []
    private static let claimedKept = 64

    /// How far a session's `created_at_secs` may sit before the prompt was sent and count
    /// as its match, for a row that did not record the sessions listed at the time.
    public static let matchSlackSecs: UInt64 = 5

    /// The same bound for a row that recorded them. The record is the evidence; the clock
    /// only rules out sessions far from the send, so it allows for a relay or remote
    /// daemon whose clock is minutes away from this Mac's.
    public static let clockToleranceSecs: UInt64 = 5 * 60

    /// How long after a prompt was sent a new session may be its own.
    public static var lateAdoptionWindowSecs: UInt64 { PendingDispatch.lateSessionWindowSecs }

    /// A row sent on a connection that is not in use cannot be seen or dismissed. It is
    /// dropped once it is this old.
    public static let otherConnectionKeptSecs: UInt64 = 7 * 24 * 60 * 60

    public init() {}

    public var isEmpty: Bool { pending.isEmpty }

    /// Nothing at all: no rows, links or hidden sessions.
    public var isIdle: Bool { pending.isEmpty && aliases.isEmpty && hidden.isEmpty }

    /// Nothing to reconcile on `connection`: rows sent on other connections do not count.
    public func isIdle(on connection: String) -> Bool {
        aliases.isEmpty && hidden.isEmpty && !pending.contains { $0.connection == connection }
    }

    /// The sessions drawn as a failed queued row (`hostIdentity`).
    public var hiddenTasks: Set<String> { Set(hidden.keys) }

    /// Bind the prompt to the host that advertised receipt support. A task with
    /// the same prompt cannot confirm a launch when the host tracks its ID.
    public mutating func beginLaunch(_ id: String, on host: String) -> PendingDispatch? {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let index = pending.firstIndex(where: { $0.id == id }),
              !pending[index].isFailed, pending[index].launchID == nil,
              pending[index].canTrackLaunch,
              pending[index].hostId.map({ $0.utf8.elementsEqual(host.utf8) }) ?? true else { return nil }
        if let guess = pending[index].linkedTask, aliases[guess] == id { aliases[guess] = nil }
        pending[index].linkedTask = nil
        pending[index].hostId = host
        pending[index].launchID = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return pending[index]
    }

    /// A lookup or start may outlive its row while waiting for the host or disk.
    public func hasQueuedLaunch(_ id: String, launchID: String) -> Bool {
        pending.contains { $0.id == id && $0.launchID == launchID && !$0.isFailed }
    }

    /// Only a refusal before the first write can release this ID for a new attempt.
    public mutating func releaseUnsentLaunch(_ id: String, launchID: String) {
        guard let index = pending.firstIndex(where: { $0.id == id && $0.launchID == launchID }) else { return }
        pending[index].launchID = nil
    }

    public mutating func enqueue(_ dispatch: PendingDispatch) {
        pending.removeAll { $0.id == dispatch.id }
        pending.insert(dispatch, at: 0)
    }

    /// The daemon accepted `id` and answered with `task`. The session is drawn under the
    /// row's key from here on, even if the row is gone.
    ///
    /// The answer outranks every guess `reconcile` made: a session guessed for this row
    /// is free for another, a row that was shown as `task` is listed again, and the
    /// failed sessions this row stood for show as themselves.
    public mutating func resolve(_ id: String, with task: TaskRecord) {
        let key = task.hostIdentity
        if let index = pending.firstIndex(where: { $0.id == id }) {
            let row = pending.remove(at: index)
            if let guess = row.linkedTask, guess != key, aliases[guess] == id { aliases[guess] = nil }
        }
        for index in pending.indices where pending[index].linkedTask == key {
            pending[index].linkedTask = nil
        }
        if let displaced = adopted.removeValue(forKey: key), displaced.id != id,
           !pending.contains(where: { $0.id == displaced.id }) {
            let index = pending.firstIndex { $0.sentAtSecs <= displaced.sentAtSecs } ?? pending.endIndex
            pending.insert(displaced, at: index)
        }
        hidden = hidden.filter { $0.key != key && $0.value != id }
        aliases[key] = id
        claim(key)
    }

    private mutating func claim(_ key: String) {
        guard !claimed.contains(key) else { return }
        claimed.append(key)
        if claimed.count > Self.claimedKept { claimed.removeFirst(claimed.count - Self.claimedKept) }
    }

    private mutating func addGhost(_ row: PendingDispatch) {
        var row = row
        row.linkedTask = nil
        ghosts.append(row)
        if ghosts.count > Self.ghostsKept { ghosts.removeFirst(ghosts.count - Self.ghostsKept) }
    }

    /// The request for `id` failed. The row always stays, with Retry.
    ///
    /// A session the row was shown as is given up: the link was a guess. If that session
    /// is the daemon's failed copy of this attempt (its state in `tasks`) and the failure
    /// is a known one, it is hidden behind the row. Any other session shows as its own
    /// row, and `reconcile` decides whether an unanswered row may take it.
    public mutating func fail(_ id: String, message: String, cause: PendingDispatch.FailureCause = .refused,
                              tasks: [TaskRecord] = []) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        if let linked = pending[index].linkedTask {
            if aliases[linked] == id { aliases[linked] = nil }
            if !cause.mayStillStart, tasks.contains(where: { $0.hostIdentity == linked && $0.state == .failed }) {
                hidden[linked] = id
            }
        }
        pending[index].linkedTask = nil
        pending[index].phase = .failed(message, cause)
    }

    /// Lists rows kept from an earlier run of the app, oldest last. A row that was queued
    /// when the app quit never heard back: it returns as unanswered, with `message`.
    public mutating func restore(_ rows: [PendingDispatch], interruptedMessage message: String) {
        for var row in rows.reversed() where !pending.contains(where: { $0.id == row.id }) {
            row.linkedTask = nil
            if row.phase == .queued { row.phase = .failed(message, .interrupted) }
            pending.insert(row, at: 0)
        }
    }

    /// The rows to keep across a relaunch: all of them, as the file holds them (without
    /// the display link). A row leaves the file only once its prompt is accounted for.
    public var unsettled: [PendingDispatch] {
        guard pending.contains(where: { $0.linkedTask != nil }) else { return pending }
        return pending.map { row in
            var row = row
            row.linkedTask = nil
            return row
        }
    }

    /// Puts a failed row back to queued for another attempt sent at `nowSecs`, with the
    /// same-prompt sessions listed at that moment (`knownSessions`; nil when the list is
    /// not current). None of them can be the retry's session.
    public mutating func requeue(_ id: String, nowSecs: UInt64, knownSessions: Set<String>? = nil) -> PendingDispatch? {
        guard let index = pending.firstIndex(where: { $0.id == id }), pending[index].isFailed else { return nil }
        if pending[index].launchID != nil {
            pending[index].phase = .queued
            return pending[index]
        }
        // The attempt that went unanswered may still open its own session.
        if pending[index].mayStillStart { addGhost(pending[index]) }
        pending[index].phase = .queued
        pending[index].sentAtSecs = max(nowSecs, pending[index].sentAtSecs)
        pending[index].knownSessions = knownSessions
        return pending[index]
    }

    /// The person dismissed `id`, or took its prompt back to edit. The failed sessions it
    /// stood for show as themselves again.
    @discardableResult
    public mutating func remove(_ id: String) -> PendingDispatch? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        let row = pending.remove(at: index)
        if let linked = row.linkedTask, aliases[linked] == id { aliases[linked] = nil }
        if hidden.values.contains(id) { hidden = hidden.filter { $0.value != id } }
        if row.mayStillStart { addGhost(row) }
        return row
    }

    public mutating func removeAll() {
        guard !isIdle || !ghosts.isEmpty || !claimed.isEmpty else { return }
        pending.removeAll()
        aliases.removeAll()
        hidden.removeAll()
        adopted.removeAll()
        ghosts.removeAll()
        claimed.removeAll()
    }

    /// Drops the rows sent on a connection that is gone for good, such as vapor.town
    /// after a sign-out. Rows sent on other connections stay.
    public mutating func removeAll(where gone: (PendingDispatch) -> Bool) {
        if ghosts.contains(where: gone) { ghosts.removeAll(where: gone) }
        if adopted.values.contains(where: gone) { adopted = adopted.filter { !gone($0.value) } }
        guard pending.contains(where: gone) else { return }
        let ids = Set(pending.filter(gone).map(\.id))
        aliases = aliases.filter { !ids.contains($0.value) }
        hidden = hidden.filter { !ids.contains($0.value) }
        pending.removeAll(where: gone)
    }

    /// A local launch receipt belongs to its original host until resolved or dismissed.
    /// Keep the retention period for other disconnected queues.
    public mutating func dropStale(nowSecs: UInt64, connection: String) {
        removeAll { row in
            if row.launchID != nil, row.connection?.hasPrefix(RelayConnectionMode.localKeyPrefix) == true { return false }
            return row.connection != connection && nowSecs > row.sentAtSecs
                && nowSecs - row.sentAtSecs > Self.otherConnectionKeptSecs
        }
    }

    /// Brings the ledger up to date with `tasks`, the sessions listed on `scope`:
    ///
    /// 1. A queued row is shown as a new session with its prompt (display only; oldest
    ///    request first, the order the daemon takes them).
    /// 2. A row that is known to have failed hides the daemon's failed copy of it.
    /// 3. An unanswered row becomes its session when `adoptable` holds for exactly one
    ///    session, and that session could be no other unanswered attempt's.
    ///
    /// Links to sessions that left the list or finished are forgotten. Writes only what
    /// changes.
    public mutating func reconcile(tasks: [TaskRecord], scope: Scope) {
        guard !isIdle(on: scope.connection) else { return }
        // Each session's key is built once: this runs on every change to the list.
        let keys = tasks.map(\.hostIdentity)
        var listed: [String: Int] = [:]
        listed.reserveCapacity(keys.count)
        for (index, key) in keys.enumerated() { listed[key] = index }
        // A display link lasts while its session is listed: without the session the row
        // is the only thing on screen for its prompt.
        for index in pending.indices {
            guard let key = pending[index].linkedTask, listed[key] == nil else { continue }
            pending[index].linkedTask = nil
            if aliases[key] == pending[index].id { aliases[key] = nil }
        }

        // Forget links whose session left, or finished once its request settled. A
        // finished session is listed in Closed, where nothing is left to morph.
        if !aliases.isEmpty {
            let stale = aliases.keys.filter { key in
                guard !pending.contains(where: { $0.linkedTask == key }) else { return false }
                guard let index = listed[key] else { return true }
                return !tasks[index].state.isActive
            }
            for key in stale { aliases[key] = nil }
        }
        if adopted.keys.contains(where: { aliases[$0] == nil }) {
            adopted = adopted.filter { aliases[$0.key] != nil }
        }
        // Only a failed session is drawn as its failed row.
        func hasFailed(_ key: String) -> Bool { listed[key].map { tasks[$0].state == .failed } ?? false }
        if hidden.keys.contains(where: { !hasFailed($0) }) {
            hidden = hidden.filter { hasFailed($0.key) }
        }

        guard pending.contains(where: { $0.connection == scope.connection }) else { return }
        var free = tasks.indices
            .filter { index in
                let task = tasks[index], key = keys[index]
                return (task.origin == nil || task.origin == .dispatch) && aliases[key] == nil && hidden[key] == nil
                    && !claimed.contains(key)
            }
            .sorted { (tasks[$0].createdAtSecs, tasks[$0].id) < (tasks[$1].createdAtSecs, tasks[$1].id) }
        guard !free.isEmpty else { return }

        // 1. Requests in flight.
        free.removeAll { at in
            var best: Int?
            for (index, row) in pending.enumerated()
            where !row.isFailed && row.linkedTask == nil && Self.matches(row, tasks[at], key: keys[at], scope: scope) {
                if let current = best, pending[current].sentAtSecs < row.sentAtSecs { continue }
                best = index
            }
            guard let best else { return false }
            pending[best].linkedTask = keys[at]
            aliases[keys[at]] = pending[best].id
            return true
        }

        // 2. Known failures and the daemon's failed copy, latest row first.
        free.removeAll { at in
            guard tasks[at].state == .failed else { return false }
            guard let row = pending.first(where: {
                $0.isFailed && !$0.mayStillStart && Self.matches($0, tasks[at], key: keys[at], scope: scope)
            }) else { return false }
            hidden[keys[at]] = row.id
            return true
        }

        // 3. Unanswered rows, only where one row and one session fit each other alone.
        guard scope.sessionsCurrent, !free.isEmpty, pending.contains(where: \.mayStillStart) else { return }
        let inFlight = pending.filter { !$0.isFailed && $0.connection == scope.connection }
        var adoptions: [(row: PendingDispatch, at: Int)] = []
        for row in pending where row.mayStillStart {
            let fits = free.filter { Self.adoptable(row, tasks[$0], key: keys[$0], scope: scope, inFlight: inFlight) }
            guard fits.count == 1, let at = fits.first else { continue }
            // The session could be no other unanswered attempt's, listed or gone.
            func rival(_ other: PendingDispatch) -> Bool {
                other.id != row.id && Self.couldOwn(other, tasks[at], key: keys[at], scope: scope)
            }
            guard !pending.contains(where: { $0.mayStillStart && rival($0) }), !ghosts.contains(where: rival) else { continue }
            adoptions.append((row, at))
        }
        for (row, at) in adoptions {
            guard let index = pending.firstIndex(where: { $0.id == row.id }) else { continue }
            let key = keys[at]
            if tasks[at].state == .failed {
                // The daemon did answer, with a failure: the outcome is known after all.
                // That is a guess too, so the attempt still counts as one that may open
                // a session, and no other row takes it.
                addGhost(row)
                hidden[key] = row.id
                let report = TaskPresentation.oneLine(tasks[at].headline)
                pending[index].phase = .failed(report.isEmpty ? (row.failureMessage ?? "") : report, .refused)
            } else {
                // The session opened after the app stopped waiting: the row becomes it.
                aliases[key] = row.id
                adopted[key] = row
                claim(key)
                pending.remove(at: index)
                // The failed sessions it stood for show as themselves.
                if hidden.values.contains(row.id) { hidden = hidden.filter { $0.value != row.id } }
                // One of several attempts opened this session. The others may open theirs.
                if ghosts.contains(where: { $0.id == row.id }) { addGhost(row) }
            }
        }
    }

    /// The key a list should give `task`'s row: the queued row it grew from, else its own.
    public func rowKey(for task: TaskRecord) -> String {
        aliases[task.hostIdentity] ?? task.hostIdentity
    }

    /// The session is drawn as a failed queued row instead.
    public func hides(_ task: TaskRecord) -> Bool {
        hidden[task.hostIdentity] != nil
    }

    /// Queued rows to draw for the Mac picker's current choice on `connection`, leaving
    /// out rows shown as a listed session and rows sent on another connection.
    public func visible(selectedHostId: String?, connection: String? = nil) -> [PendingDispatch] {
        pending.filter { row in
            row.linkedTask == nil
                && (connection == nil || Self.belongs(row, to: connection ?? ""))
                && (selectedHostId == nil || row.hostId == nil || SessionIdentity.same(row.hostId, selectedHostId))
        }
    }

    /// A listed session may be the unanswered row `id`'s, and `reconcile` has not adopted
    /// it. The row then says so, and never that no session opened.
    public func candidateListed(for id: String, tasks: [TaskRecord], scope: Scope) -> Bool {
        guard let row = pending.first(where: { $0.id == id }), row.mayStillStart else { return false }
        // The daemon may list the session under another project name than the one sent
        // (a Rex session's label), so the project is not compared here.
        return tasks.contains { task in
            guard task.origin == nil || task.origin == .dispatch else { return false }
            let key = task.hostIdentity
            return aliases[key] == nil && hidden[key] == nil && !claimed.contains(key)
                && Self.couldOwn(row, task, key: key, scope: scope, anyProject: true)
        }
    }

    /// Each hidden session (`hostIdentity`) with the failed row it is drawn as.
    var hiding: [String: String] { hidden }

    /// The failed row `task` is drawn as, when it is hidden.
    func hidingRow(for task: TaskRecord) -> String? {
        hidden[task.hostIdentity]
    }

    /// Listed on `connection`: sent there, or sent on a connection that was not recorded.
    static func belongs(_ row: PendingDispatch, to connection: String) -> Bool {
        row.connection == nil || row.connection == connection
    }

    /// `task` could be a session `row`'s prompt opened, read as widely as the evidence
    /// allows: sent on this connection, the same prompt and project, not listed when the
    /// prompt was sent, not on another Mac than the one the row named, and created within
    /// `clockToleranceSecs` of the row's window. This is the test for whether a session
    /// is in doubt between rows, so it errs toward yes.
    static func couldOwn(_ row: PendingDispatch, _ task: TaskRecord, key: String, scope: Scope, anyProject: Bool = false) -> Bool {
        // Cheapest first: this runs for every row and session on every change to the list.
        guard row.connection == scope.connection else { return false }
        guard task.createdAtSecs + clockToleranceSecs >= row.sentAtSecs else { return false }
        // A request in flight is answered within the timeout. A row that failed stands
        // for sessions from its own window only, never one from a day later.
        if row.isFailed {
            guard task.createdAtSecs <= row.sentAtSecs + PendingDispatch.lateSessionWindowSecs + clockToleranceSecs else { return false }
        }
        if let host = row.hostId, let taskHost = task.hostId, !SessionIdentity.same(host, taskHost) { return false }
        guard samePrompt(task.prompt, row.prompt) else { return false }
        if !anyProject, !sameProject(row.project, task.project) { return false }
        // A session listed before the prompt was sent is never its own.
        // A saved request can predate escaped display keys. A legacy match may
        // exclude a candidate, but must never make a session eligible.
        if let known = row.knownSessions, !known.isEmpty,
           known.contains(key) || known.contains(task.legacyHostIdentity) { return false }
        return true
    }

    /// The current daemon can return exact Markdown. Older records may have been trimmed
    /// on either side of an upgrade. Never normalize whitespace inside a prompt.
    public static func samePrompt(_ listed: String, _ sent: String) -> Bool {
        if listed == sent { return true }
        let a = listed.utf8.count, b = sent.utf8.count
        guard a != b else { return false }
        let (longer, shorter) = a > b ? (listed, sent) : (sent, listed)
        guard longer.first?.isWhitespace == true || longer.last?.isWhitespace == true else { return false }
        return longer.trimmingCharacters(in: .whitespacesAndNewlines) == shorter
    }

    /// `task` is taken for the session `row`'s prompt opened: `couldOwn`, and for a row
    /// that did not record the sessions listed at its send, created no earlier than
    /// `matchSlackSecs` before it and inside its window by this Mac's clock.
    static func matches(_ row: PendingDispatch, _ task: TaskRecord, key: String, scope: Scope) -> Bool {
        guard row.launchID == nil, couldOwn(row, task, key: key, scope: scope) else { return false }
        guard row.knownSessions == nil else { return true }
        guard task.createdAtSecs + matchSlackSecs >= row.sentAtSecs else { return false }
        return !row.isFailed || task.createdAtSecs <= row.sentAtSecs + PendingDispatch.lateSessionWindowSecs
    }

    /// The conditions under which an unanswered `row` may be replaced by `task` on a
    /// guess. `reconcile` also requires that no other session fits the row and no other
    /// row fits the session.
    ///
    /// - `matches` holds, and the row recorded the sessions listed at its send.
    /// - No request with the same prompt and project is in flight: the session is more
    ///   likely that request's.
    /// - The Mac is not in doubt: the row named one, or the connection reaches one.
    static func adoptable(_ row: PendingDispatch, _ task: TaskRecord, key: String, scope: Scope, inFlight: [PendingDispatch]) -> Bool {
        guard row.mayStillStart, row.knownSessions != nil, matches(row, task, key: key, scope: scope) else { return false }
        guard scope.isLocal || scope.hostCount == 1 || (row.hostId != nil && SessionIdentity.same(task.hostId, row.hostId)) else { return false }
        return !inFlight.contains { other in
            samePrompt(task.prompt, other.prompt) && Self.sameProject(other.project, row.project)
        }
    }

    /// Two rows could have been sent to the same project, or a row to a session's: equal
    /// names, or one side left the choice to the daemon. vapord answers with the listed
    /// project's own spelling of the name, so case does not count.
    static func sameProject(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs, lhs != rhs else { return true }
        let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        return left.isEmpty || right.isEmpty || left.caseInsensitiveCompare(right) == .orderedSame
    }
}
