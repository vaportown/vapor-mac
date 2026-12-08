import Foundation

/// A prompt the person sent that the daemon has not answered for yet. It is listed at once
/// as "Queued" so dispatch feels instant, and turns into the daemon's session in place: the
/// row keeps its identity, so the list animates one row changing state instead of one row
/// leaving and another arriving.
public struct PendingDispatch: Equatable, Hashable, Identifiable, Sendable {
    public enum Phase: Equatable, Hashable, Sendable {
        /// On its way to the daemon, which is opening a pane in Rex.
        case queued
        /// The daemon refused it or could not be reached. The prompt is kept so it can be
        /// sent again or put back in the composer.
        case failed(String)
    }

    /// Local row identity (`dispatch-<uuid>`), never sent to the daemon.
    public let id: String
    public let prompt: String
    /// The composer text and attachments exactly as they were, to restore on failure.
    public let composerText: String
    public let attachments: [ComposerAttachment]
    public let project: String?
    public let provider: ProviderKind
    /// The Mac the prompt was aimed at; `nil` lets the daemon decide.
    public let hostId: String?
    public let createdAtSecs: UInt64
    public var phase: Phase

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
        self.createdAtSecs = createdAtSecs
        self.phase = phase
    }

    public var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    public var failureMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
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
    public var metaLine: String {
        var parts: [String] = []
        if let project = project?.trimmingCharacters(in: .whitespacesAndNewlines), !project.isEmpty {
            parts.append(project)
        }
        switch phase {
        case .queued: parts.append("Queued")
        case .failed(let message):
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
/// - `resolve` (the daemon answered) drops the queued row and remembers the session's
///   `hostIdentity` → queued row id, so the session is drawn under the same row key.
/// - `reconcile` does the same when the session shows up in the task list (an event or a
///   refresh can beat the HTTP reply), matching on the exact prompt, and forgets links whose
///   session left the list.
/// - `fail` keeps the row, marked failed, until it is retried or dismissed.
public struct PendingDispatchLedger: Equatable, Sendable {
    /// Newest first, like the task list.
    public private(set) var pending: [PendingDispatch] = []
    /// Session `hostIdentity` → the queued row id it replaced.
    public private(set) var aliases: [String: String] = [:]

    /// How far a session's `created_at_secs` may sit before the prompt was queued (clock
    /// skew between this Mac and the daemon's) and still count as its match.
    public static let matchSlackSecs: UInt64 = 5

    public init() {}

    public var isEmpty: Bool { pending.isEmpty }

    public mutating func enqueue(_ dispatch: PendingDispatch) {
        pending.removeAll { $0.id == dispatch.id }
        pending.insert(dispatch, at: 0)
    }

    /// The daemon accepted `id` and answered with `task`. Returns false when the row was
    /// already gone (dismissed, or matched by `reconcile` first: then the link stands).
    @discardableResult
    public mutating func resolve(_ id: String, with task: TaskRecord) -> Bool {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return false }
        pending.remove(at: index)
        aliases[task.hostIdentity] = id
        return true
    }

    public mutating func fail(_ id: String, message: String) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending[index].phase = .failed(message)
    }

    /// Puts a failed row back to queued for a retry, returning it.
    public mutating func requeue(_ id: String) -> PendingDispatch? {
        guard let index = pending.firstIndex(where: { $0.id == id }), pending[index].isFailed else { return nil }
        pending[index].phase = .queued
        return pending[index]
    }

    @discardableResult
    public mutating func remove(_ id: String) -> PendingDispatch? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        return pending.remove(at: index)
    }

    public mutating func removeAll() {
        pending.removeAll()
        aliases.removeAll()
    }

    /// Links queued rows to sessions already in `tasks` and forgets links to sessions that
    /// are no longer listed. Each session and each row is matched at most once, oldest
    /// queued row to oldest matching session, so two identical prompts stay two rows.
    public mutating func reconcile(tasks: [TaskRecord]) {
        let present = Set(tasks.map(\.hostIdentity))
        aliases = aliases.filter { present.contains($0.key) }

        guard pending.contains(where: { !$0.isFailed }) else { return }
        var claimed = Set(aliases.keys)
        let candidates = tasks
            .filter { $0.origin == nil || $0.origin == .dispatch }
            .sorted { ($0.createdAtSecs, $0.id) < ($1.createdAtSecs, $1.id) }
        for row in pending.reversed() where !row.isFailed {
            guard let match = candidates.first(where: { task in
                !claimed.contains(task.hostIdentity)
                    && Self.matches(row, task)
            }) else { continue }
            claimed.insert(match.hostIdentity)
            pending.removeAll { $0.id == row.id }
            aliases[match.hostIdentity] = row.id
        }
    }

    /// The key a list should give `task`'s row: the queued row it grew from, else its own.
    public func rowKey(for task: TaskRecord) -> String {
        aliases[task.hostIdentity] ?? task.hostIdentity
    }

    /// Queued rows to draw for the Mac picker's current choice.
    public func visible(selectedHostId: String?) -> [PendingDispatch] {
        guard let selectedHostId else { return pending }
        return pending.filter { $0.hostId == nil || $0.hostId == selectedHostId }
    }

    static func matches(_ row: PendingDispatch, _ task: TaskRecord) -> Bool {
        guard task.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == row.prompt else { return false }
        guard task.createdAtSecs + matchSlackSecs >= row.createdAtSecs else { return false }
        if let host = row.hostId, let taskHost = task.hostId, host != taskHost { return false }
        return true
    }
}
