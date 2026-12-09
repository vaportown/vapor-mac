import Foundation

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
        /// Vapor quit while the prompt was queued.
        case interrupted

        /// The daemon may have taken the prompt: its session can appear after the app
        /// stopped waiting, so the outcome is unknown and not a failure yet. A relay
        /// answer of 504 or 408 is the same case: the host may have taken the prompt.
        public var mayStillStart: Bool { self == .timedOut || self == .interrupted }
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

    /// How long after an unanswered prompt was sent its session may appear. Past it, the
    /// row says no session opened, and one created later is another dispatch.
    public static let lateSessionWindowSecs: UInt64 = 15 * 60

    /// Local row identity (`dispatch-<uuid>`), never sent to the daemon.
    public let id: String
    public let prompt: String
    /// The composer text and attachments exactly as they were, to restore on Edit.
    public let composerText: String
    public let attachments: [ComposerAttachment]
    public let project: String?
    public let provider: ProviderKind
    /// The Mac the prompt was aimed at; `nil` lets the daemon decide.
    public let hostId: String?
    /// The connection the prompt was sent on (`RelayConnectionMode.connectionKey`): the
    /// row is listed, matched, and retried only there. `nil` in a row from before this
    /// was recorded, which belongs to any connection.
    public let connection: String?
    /// The ids of the sessions listed when this attempt was sent. None of them can be
    /// this prompt's session, whatever the daemon's clock says. `nil` when not recorded.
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
        provider: ProviderKind,
        hostId: String?,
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
        self.provider = provider
        self.hostId = hostId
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
    /// session may open late, and turns into it when it does. After the window the
    /// outcome is known: no session opened, and Retry cannot make a second one.
    ///
    /// That is known only while the session list is current (`sessionsListed`, the app
    /// is connected). Without it a session that opened in time may be waiting unseen.
    public func awaitsSession(nowSecs: UInt64, sessionsListed: Bool = true) -> Bool {
        mayStillStart && (!sessionsListed || nowSecs <= sentAtSecs + Self.lateSessionWindowSecs)
    }

    /// Queued for longer than a dispatch takes on a responsive daemon.
    public func isSlow(nowSecs: UInt64) -> Bool {
        phase == .queued && nowSecs >= sentAtSecs + Self.slowAfterSecs
    }

    /// The state in a few words, for the panel and for VoiceOver.
    public var stateLabel: String { stateLabel(nowSecs: sentAtSecs) }

    public func stateLabel(nowSecs: UInt64, sessionsListed: Bool = true) -> String {
        guard isFailed else { return "Queued" }
        guard mayStillStart else { return "Couldn't start" }
        return awaitsSession(nowSecs: nowSecs, sessionsListed: sessionsListed) ? "No answer yet" : "No session opened"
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
    public func metaLine(nowSecs: UInt64, sessionsListed: Bool = true) -> String {
        var parts: [String] = []
        if let project = project?.trimmingCharacters(in: .whitespacesAndNewlines), !project.isEmpty {
            parts.append(project)
        }
        switch phase {
        case .queued:
            parts.append(isSlow(nowSecs: nowSecs) ? "Queued · taking longer than usual" : "Queued")
        case .failed where mayStillStart && !awaitsSession(nowSecs: nowSecs, sessionsListed: sessionsListed):
            parts.append("No answer in \(Self.lateSessionWindowSecs / 60) minutes · no session opened")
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
/// Rules:
/// - `enqueue` lists the prompt immediately.
/// - `reconcile` links a queued row to its session when the session reaches the task list
///   before the HTTP reply (vapord stores it before opening the pane). The row stays here,
///   hidden, until its request settles, so a refresh that briefly drops the session cannot
///   make the row vanish.
/// - `resolve` (the daemon answered) drops the row and always links the answered session.
///   A row that was shown as that session by a guess is listed again.
/// - `fail` keeps the row with Retry. A failed session the daemon stored for the same
///   attempt is hidden: one prompt, one row. A session that is not failed is never hidden.
/// - A row whose request went unanswered (`FailureCause.mayStillStart`) is an unknown
///   outcome. When its session appears, `reconcile` drops the row and draws the session
///   under the row's key, exactly as for a queued row, so a late session never shows
///   beside the row it came from.
/// - A session is this row's only if it was not listed when the prompt was sent
///   (`PendingDispatch.knownSessions`). The daemon's clock is a second, wide guard, so a
///   daemon whose clock differs from this Mac's is matched all the same.
/// - A row is listed and matched only on the connection it was sent on.
/// - Links are forgotten once their session has left the list or finished, so the ledger
///   costs nothing once dispatched sessions are done.
public struct PendingDispatchLedger: Equatable, Sendable {
    /// What the list shows: the connection in use and how many Macs it reaches.
    public struct Scope: Equatable, Sendable {
        /// `RelayConnectionMode.connectionKey`; `nil` matches rows of every connection.
        public var connection: String?
        /// With more than one Mac, an unanswered prompt aimed at none of them cannot be
        /// told from a prompt another Mac was sent: it adopts no session.
        public var hostCount: Int

        public init(connection: String? = nil, hostCount: Int = 1) {
            self.connection = connection
            self.hostCount = hostCount
        }
    }

    /// Newest first, like the task list. Includes rows hidden behind a linked session.
    public private(set) var pending: [PendingDispatch] = []
    /// Session `hostIdentity` → the queued row id it is drawn under.
    public private(set) var aliases: [String: String] = [:]
    /// Daemon sessions shown as a failed queued row instead (`hostIdentity`). Only a
    /// failed session is ever here.
    public private(set) var hiddenTasks: Set<String> = []
    /// Session `hostIdentity` → the unanswered row it replaced, kept while the link
    /// lasts. If the session turns out to answer another row, this one is listed again.
    private var adopted: [String: PendingDispatch] = [:]

    /// How far a session's `created_at_secs` may sit before the prompt was sent and count
    /// as its match, for a row that did not record the sessions listed at the time.
    public static let matchSlackSecs: UInt64 = 5

    /// The same bound for a row that recorded them. The record is the evidence; the clock
    /// only rules out sessions far from the send, so it allows for a relay or remote
    /// daemon whose clock is minutes away from this Mac's.
    public static let clockToleranceSecs: UInt64 = 5 * 60

    /// How long after an unanswered prompt was sent a new session may be its own.
    public static var lateAdoptionWindowSecs: UInt64 { PendingDispatch.lateSessionWindowSecs }

    public init() {}

    public var isEmpty: Bool { pending.isEmpty }

    /// Nothing to reconcile: no rows, links or hidden sessions.
    public var isIdle: Bool { pending.isEmpty && aliases.isEmpty && hiddenTasks.isEmpty }

    public mutating func enqueue(_ dispatch: PendingDispatch) {
        pending.removeAll { $0.id == dispatch.id }
        pending.insert(dispatch, at: 0)
    }

    /// The daemon accepted `id` and answered with `task`. The session is drawn under the
    /// row's key from here on, even if the row was already linked or is gone.
    ///
    /// The answer outranks every guess `reconcile` made: a session guessed for this row
    /// is free for another, and a row that was shown as `task` is listed again.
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
        aliases[key] = id
    }

    /// The request for `id` failed.
    ///
    /// An unanswered request (`cause.mayStillStart`) whose session is already listed did
    /// start: only the answer was lost. The row is dropped and the session keeps its key.
    ///
    /// Otherwise the row stays with Retry and gives up the session it was linked to. If
    /// that session is the daemon's failed copy of this attempt (its state in `tasks`),
    /// it is hidden behind the row. A session in any other state is another attempt's,
    /// such as the first try of a retried prompt: it shows as its own row.
    public mutating func fail(_ id: String, message: String, cause: PendingDispatch.FailureCause = .refused,
                              tasks: [TaskRecord] = []) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        if let linked = pending[index].linkedTask {
            if cause.mayStillStart {
                pending.remove(at: index)
                return
            }
            if aliases[linked] == id { aliases[linked] = nil }
            if tasks.contains(where: { $0.hostIdentity == linked && $0.state == .failed }) {
                hiddenTasks.insert(linked)
            }
        }
        pending[index].linkedTask = nil
        pending[index].phase = .failed(message, cause)
    }

    /// Lists rows kept from an earlier run of the app, oldest last. A row that was queued
    /// when the app quit never heard back: it returns as unanswered, with `message`, so
    /// `reconcile` can turn it into its session.
    public mutating func restore(_ rows: [PendingDispatch], interruptedMessage message: String) {
        for var row in rows.reversed() where !pending.contains(where: { $0.id == row.id }) {
            row.linkedTask = nil
            if row.phase == .queued { row.phase = .failed(message, .interrupted) }
            pending.insert(row, at: 0)
        }
    }

    /// The rows worth keeping across a relaunch: every prompt with no session yet.
    public var unsettled: [PendingDispatch] {
        pending.filter { $0.linkedTask == nil }
    }

    /// Puts a failed row back to queued for another attempt sent at `nowSecs`, with the
    /// sessions listed at that moment (`knownSessions`, session ids). None of them can be
    /// the retry's session, so a retry never adopts what an earlier attempt left behind.
    public mutating func requeue(_ id: String, nowSecs: UInt64, knownSessions: Set<String>? = nil) -> PendingDispatch? {
        guard let index = pending.firstIndex(where: { $0.id == id }), pending[index].isFailed else { return nil }
        pending[index].phase = .queued
        pending[index].sentAtSecs = max(nowSecs, pending[index].sentAtSecs)
        pending[index].knownSessions = knownSessions
        return pending[index]
    }

    @discardableResult
    public mutating func remove(_ id: String) -> PendingDispatch? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        let row = pending.remove(at: index)
        if let linked = row.linkedTask, aliases[linked] == id { aliases[linked] = nil }
        return row
    }

    public mutating func removeAll() {
        guard !isIdle else { return }
        pending.removeAll()
        aliases.removeAll()
        hiddenTasks.removeAll()
        adopted.removeAll()
    }

    /// Drops the rows sent on a connection that is gone for good, such as vapor.town
    /// after a sign-out. Rows sent on other connections stay.
    public mutating func removeAll(where gone: (PendingDispatch) -> Bool) {
        guard pending.contains(where: gone) else { return }
        for row in pending where gone(row) {
            if let linked = row.linkedTask, aliases[linked] == row.id { aliases[linked] = nil }
        }
        pending.removeAll(where: gone)
    }

    /// Links queued rows to the sessions in `tasks`, turns an unanswered row into its
    /// session, hides the daemon's failed copy of a failed row, and forgets links to
    /// sessions that left the list or finished. Rows and sessions match at most once
    /// each, so two identical prompts stay two rows. Writes only what changes.
    ///
    /// A session goes to a request in flight before one that went unanswered: the one in
    /// flight is what the daemon is answering. Requests in flight match oldest first, the
    /// order the daemon takes them. Unanswered rows match latest first.
    public mutating func reconcile(tasks: [TaskRecord], scope: Scope = Scope()) {
        guard !isIdle else { return }
        var byKey: [String: TaskRecord] = [:]
        for task in tasks { byKey[task.hostIdentity] = task }
        let linkedKeys = Set(pending.compactMap(\.linkedTask))

        // Forget links whose session left, or finished once its request settled. A
        // finished session is listed in Closed, where nothing is left to morph.
        let staleAliases = aliases.filter { key, _ in
            guard let task = byKey[key] else { return !linkedKeys.contains(key) }
            return !task.state.isActive && !linkedKeys.contains(key)
        }
        for key in staleAliases.keys { aliases[key] = nil }
        if adopted.keys.contains(where: { aliases[$0] == nil }) {
            adopted = adopted.filter { aliases[$0.key] != nil }
        }
        // Only a failed session is drawn as its failed row: one that left, or is in any
        // other state, shows as itself.
        let shownAgain = hiddenTasks.filter { byKey[$0]?.state != .failed }
        if !shownAgain.isEmpty { hiddenTasks.subtract(shownAgain) }

        guard !pending.isEmpty else { return }
        let claimed = Set(aliases.keys).union(hiddenTasks)
        let candidates = tasks
            .filter { ($0.origin == nil || $0.origin == .dispatch) && !claimed.contains($0.hostIdentity) }
            .sorted { ($0.createdAtSecs, $0.id) < ($1.createdAtSecs, $1.id) }
        for task in candidates {
            guard let index = Self.row(for: task, in: pending, scope: scope) else { continue }
            let row = pending[index]
            let key = task.hostIdentity
            if !row.isFailed {
                pending[index].linkedTask = key
                aliases[key] = row.id
            } else if task.state == .failed {
                hiddenTasks.insert(key)
                // The daemon did answer, with a failure: the outcome is known after all.
                if row.mayStillStart {
                    let report = TaskPresentation.oneLine(task.headline)
                    pending[index].phase = .failed(report.isEmpty ? (row.failureMessage ?? "") : report, .refused)
                }
            } else {
                // The session opened after the app stopped waiting: the row becomes it.
                aliases[key] = row.id
                adopted[key] = row
                pending.remove(at: index)
            }
        }
    }

    /// The row `task` belongs to, if any: in flight first (oldest sent), then unanswered
    /// (latest sent), then a failed row whose failed copy this is (latest sent).
    private static func row(for task: TaskRecord, in pending: [PendingDispatch], scope: Scope) -> Int? {
        var best: (index: Int, rank: Int, sentAtSecs: UInt64)?
        for (index, row) in pending.enumerated() where row.linkedTask == nil {
            let rank: Int
            if !row.isFailed {
                rank = 0
            } else if row.mayStillStart {
                rank = 1
            } else if task.state == .failed {
                rank = 2
            } else {
                continue
            }
            guard matches(row, task, scope: scope) else { continue }
            if let current = best {
                guard rank <= current.rank else { continue }
                if rank == current.rank {
                    // `pending` is newest first: a later index is an older row.
                    let better = rank == 0 ? row.sentAtSecs <= current.sentAtSecs : row.sentAtSecs > current.sentAtSecs
                    guard better else { continue }
                }
            }
            best = (index, rank, row.sentAtSecs)
        }
        return best?.index
    }

    /// The key a list should give `task`'s row: the queued row it grew from, else its own.
    public func rowKey(for task: TaskRecord) -> String {
        aliases[task.hostIdentity] ?? task.hostIdentity
    }

    /// The session is drawn as a failed queued row instead.
    public func hides(_ task: TaskRecord) -> Bool {
        hiddenTasks.contains(task.hostIdentity)
    }

    /// Queued rows to draw for the Mac picker's current choice on `connection`, leaving
    /// out rows whose session is already listed and rows sent on another connection.
    public func visible(selectedHostId: String?, connection: String? = nil) -> [PendingDispatch] {
        pending.filter { row in
            row.linkedTask == nil
                && Self.belongs(row, to: connection)
                && (selectedHostId == nil || row.hostId == nil || row.hostId == selectedHostId)
        }
    }

    static func belongs(_ row: PendingDispatch, to connection: String?) -> Bool {
        connection == nil || row.connection == nil || row.connection == connection
    }

    static func matches(_ row: PendingDispatch, _ task: TaskRecord, scope: Scope = Scope()) -> Bool {
        guard belongs(row, to: scope.connection) else { return false }
        guard task.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == row.prompt else { return false }
        // A session listed before the prompt was sent is never its own. With that
        // recorded, the daemon's clock only has to be within minutes of this Mac's.
        let tolerance: UInt64
        if let known = row.knownSessions {
            guard !known.contains(task.id) else { return false }
            tolerance = clockToleranceSecs
        } else {
            tolerance = 0
        }
        guard task.createdAtSecs + max(tolerance, matchSlackSecs) >= row.sentAtSecs else { return false }
        if row.mayStillStart {
            guard task.createdAtSecs <= row.sentAtSecs + PendingDispatch.lateSessionWindowSecs + tolerance else { return false }
            // Aimed at no Mac among several: any of them could hold another prompt's session.
            if row.hostId == nil, scope.hostCount > 1 { return false }
        }
        if let host = row.hostId, let taskHost = task.hostId, host != taskHost { return false }
        return true
    }
}
