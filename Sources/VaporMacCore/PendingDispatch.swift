import Foundation

/// A prompt the person sent that the daemon has not answered for yet. It is listed at once
/// as "Queued" so dispatch feels instant, and turns into the daemon's session in place: the
/// row keeps its identity, so the list animates one row changing state instead of one row
/// leaving and another arriving.
public struct PendingDispatch: Equatable, Hashable, Identifiable, Sendable {
    /// Why a prompt has no session, which decides whether one can still appear for it.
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
        /// stopped waiting, so the outcome is unknown and not a failure yet.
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

    /// No answer came back, so the daemon may still open this prompt's session. The row
    /// then turns into that session.
    public var mayStillStart: Bool { failureCause?.mayStillStart == true }

    /// Queued for longer than a dispatch takes on a responsive daemon.
    public func isSlow(nowSecs: UInt64) -> Bool {
        phase == .queued && nowSecs >= sentAtSecs + Self.slowAfterSecs
    }

    /// The state in a few words, for the panel and for VoiceOver.
    public var stateLabel: String {
        switch failureCause {
        case nil: return "Queued"
        case .timedOut, .interrupted: return "No answer yet"
        case .refused, .unreachable: return "Couldn't start"
        }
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
    public func metaLine(nowSecs: UInt64) -> String {
        var parts: [String] = []
        if let project = project?.trimmingCharacters(in: .whitespacesAndNewlines), !project.isEmpty {
            parts.append(project)
        }
        switch phase {
        case .queued:
            parts.append(isSlow(nowSecs: nowSecs) ? "Queued · taking longer than usual" : "Queued")
        case .failed(_, .timedOut):
            parts.append("No answer yet · the session may still open")
        case .failed(_, .interrupted):
            parts.append("Vapor quit before an answer · the session may still open")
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
/// - `fail` keeps the row with Retry. A failed session the daemon stored for the same
///   attempt is hidden: one prompt, one row.
/// - A row whose request went unanswered (`FailureCause.mayStillStart`) is an unknown
///   outcome. When its session appears, `reconcile` drops the row and draws the session
///   under the row's key, exactly as for a queued row, so a late session never shows
///   beside the row it came from.
/// - Links are forgotten once their session has left the list or finished, so the ledger
///   costs nothing once dispatched sessions are done.
public struct PendingDispatchLedger: Equatable, Sendable {
    /// Newest first, like the task list. Includes rows hidden behind a linked session.
    public private(set) var pending: [PendingDispatch] = []
    /// Session `hostIdentity` → the queued row id it is drawn under.
    public private(set) var aliases: [String: String] = [:]
    /// Daemon sessions shown as a failed queued row instead (`hostIdentity`).
    public private(set) var hiddenTasks: Set<String> = []

    /// How far a session's `created_at_secs` may sit before the prompt was sent (clock skew
    /// between this Mac and the daemon's) and still count as its match.
    public static let matchSlackSecs: UInt64 = 5

    /// How long after an unanswered prompt was sent a new session may still be its own.
    /// A session with the same prompt created later than this is another dispatch.
    public static let lateAdoptionWindowSecs: UInt64 = 15 * 60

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
    public mutating func resolve(_ id: String, with task: TaskRecord) {
        let linked = pending.first { $0.id == id }?.linkedTask
        pending.removeAll { $0.id == id }
        if let linked, linked != task.hostIdentity { aliases[linked] = nil }
        if !aliases.values.contains(id) || aliases[task.hostIdentity] == id {
            aliases[task.hostIdentity] = id
        }
    }

    /// The request for `id` failed. A session the daemon stored for it is hidden behind
    /// the failed row, which offers Retry.
    ///
    /// An unanswered request (`cause.mayStillStart`) whose session is already listed did
    /// start: only the answer was lost. The row is dropped and the session keeps its key.
    public mutating func fail(_ id: String, message: String, cause: PendingDispatch.FailureCause = .refused) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        if let linked = pending[index].linkedTask {
            if cause.mayStillStart {
                pending.remove(at: index)
                return
            }
            aliases[linked] = nil
            hiddenTasks.insert(linked)
        }
        pending[index].linkedTask = nil
        pending[index].phase = .failed(message, cause)
    }

    /// Lists rows kept from an earlier run of the app, oldest last. A row that was queued
    /// when the app quit never heard back: it returns as unanswered, with `message`, so
    /// `reconcile` can still turn it into its session.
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

    /// Puts a failed row back to queued for another attempt sent at `nowSecs`.
    public mutating func requeue(_ id: String, nowSecs: UInt64) -> PendingDispatch? {
        guard let index = pending.firstIndex(where: { $0.id == id }), pending[index].isFailed else { return nil }
        pending[index].phase = .queued
        pending[index].sentAtSecs = max(nowSecs, pending[index].sentAtSecs)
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
    }

    /// Links queued rows to sessions now in `tasks`, turns an unanswered row into its
    /// session, hides the daemon's failed copy of a failed row, and forgets links to
    /// sessions that left the list or finished. Rows and sessions match at most once each,
    /// oldest row to oldest session, so two identical prompts stay two rows. Writes only
    /// what changes.
    public mutating func reconcile(tasks: [TaskRecord]) {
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
        let goneHidden = hiddenTasks.filter { byKey[$0] == nil }
        if !goneHidden.isEmpty { hiddenTasks.subtract(goneHidden) }

        guard !pending.isEmpty else { return }
        var claimed = Set(aliases.keys).union(hiddenTasks)
        let candidates = tasks
            .filter { $0.origin == nil || $0.origin == .dispatch }
            .sorted { ($0.createdAtSecs, $0.id) < ($1.createdAtSecs, $1.id) }
        for index in pending.indices.reversed() where pending[index].linkedTask == nil {
            let row = pending[index]
            guard let match = candidates.first(where: { task in
                !claimed.contains(task.hostIdentity) && Self.matches(row, task)
                    && (!row.isFailed || row.mayStillStart || task.state == .failed)
            }) else { continue }
            claimed.insert(match.hostIdentity)
            if !row.isFailed {
                pending[index].linkedTask = match.hostIdentity
                aliases[match.hostIdentity] = row.id
            } else if match.state == .failed {
                hiddenTasks.insert(match.hostIdentity)
                // The daemon did answer, with a failure: the outcome is known after all.
                if row.mayStillStart {
                    let report = TaskPresentation.oneLine(match.headline)
                    pending[index].phase = .failed(report.isEmpty ? (row.failureMessage ?? "") : report, .refused)
                }
            } else {
                // The session opened after the app stopped waiting: the row becomes it.
                aliases[match.hostIdentity] = row.id
                pending.remove(at: index)
            }
        }
    }

    /// The key a list should give `task`'s row: the queued row it grew from, else its own.
    public func rowKey(for task: TaskRecord) -> String {
        aliases[task.hostIdentity] ?? task.hostIdentity
    }

    /// The session is drawn as a failed queued row instead.
    public func hides(_ task: TaskRecord) -> Bool {
        hiddenTasks.contains(task.hostIdentity)
    }

    /// Queued rows to draw for the Mac picker's current choice, leaving out rows whose
    /// session is already listed.
    public func visible(selectedHostId: String?) -> [PendingDispatch] {
        pending.filter { row in
            row.linkedTask == nil
                && (selectedHostId == nil || row.hostId == nil || row.hostId == selectedHostId)
        }
    }

    static func matches(_ row: PendingDispatch, _ task: TaskRecord) -> Bool {
        guard task.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == row.prompt else { return false }
        guard task.createdAtSecs + matchSlackSecs >= row.sentAtSecs else { return false }
        if row.mayStillStart, task.createdAtSecs > row.sentAtSecs + lateAdoptionWindowSecs { return false }
        if let host = row.hostId, let taskHost = task.hostId, host != taskHost { return false }
        return true
    }
}
