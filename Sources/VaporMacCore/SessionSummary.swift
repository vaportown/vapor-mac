// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The local person endpoint accepts a batch of references. It never needs the
/// prompt, title, folder, or any other part of the conversation in its request.
public struct SessionSummaryRequest: Encodable, Hashable, Sendable {
    public static let limit = 32
    package static let boundFeature = "history-session-summaries-v2"
    public struct Selection: Encodable, Hashable, Sendable {
        public let taskID: String
        public let sessionID: String?
        // A wrapper can reattach in the same second under a different login,
        // provider, or native conversation. Only the opaque Trail ID goes
        // on the wire alongside the task and wrapper.
        // Health can identify a wrapper before it can request chapters.
        let source: ChapterSource?
        private let created: UInt64
        private let provider: ProviderKind
        private let account: Data?
        private let native: SessionIdentity.Native
        private let pid: UInt32?
        private let project: Data

        public init?(_ task: TaskRecord, host: String) {
            guard task.hostId == nil || task.hostId?.utf8.elementsEqual(host.utf8) == true, SessionSummaryRequest.validID(task.id),
                  task.sessionId.map(SessionSummaryRequest.validID) ?? true else { return nil }
            source = ChapterSource(task)
            taskID = task.id
            sessionID = task.sessionId
            created = task.createdAtSecs
            provider = task.provider
            account = task.accountId.map { Data($0.utf8) }
            native = SessionIdentity.Native(task)
            pid = task.pid
            project = Data(task.project.utf8)
        }

        // spec[impl naming.compat.features] spec[impl session.timeline.from-trail]
        package func canReadBatch(on features: DaemonFeatures) -> Bool {
            guard let source else { return false }
            if features.features.contains(SessionSummaryRequest.boundFeature) { return true }
            // A Mission can have a pass receipt without a native conversation
            // on the task. Only that case can use the older request.
            guard case .mission = source else { return false }
            return features.features.contains("history-session-summaries-v1")
        }

        package var trailID: String? { source?.trailID }

        enum CodingKeys: String, CodingKey { case taskID = "task_id", sessionID = "session_id", trailID = "trail_session_id" }

        public func encode(to encoder: Encoder) throws {
            guard let source else { throw CocoaError(.coderInvalidValue) }
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(taskID, forKey: .taskID)
            try fields.encodeIfPresent(sessionID, forKey: .sessionID)
            try fields.encodeIfPresent(source.trailID, forKey: .trailID)
        }
    }

    public let hostID: String
    public let tasks: [Selection]
    enum CodingKeys: String, CodingKey { case hostID = "host_id", tasks }

    public init?(tasks: [TaskRecord], features: DaemonFeatures?, local: Bool) {
        guard local, let features,
              let host = features.host, Self.validID(host), (1...Self.limit).contains(tasks.count),
              Set(tasks.map(\.id)).count == tasks.count else { return nil }
        hostID = host
        self.tasks = tasks.compactMap { Selection($0, host: host) }
        guard self.tasks.count == tasks.count, self.tasks.allSatisfy({ $0.canReadBatch(on: features) }) else { return nil }
    }

    // Match the CLI's ASCII identifier grammar before comparing echoed IDs.
    static func validID(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && value.utf8.allSatisfy {
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 46, 58, 64, 95: true
            default: false
            }
        }
    }

    /// Missing rows are ordinary. Unexpected rows, duplicate IDs, and wrapper
    /// substitutions invalidate the entire response, including earlier rows.
    public func read(_ data: Data) throws -> [SessionSummary] {
        struct Result: Decodable {
            let hostID: String
            let sessions: [SessionSummary.Row]
            enum CodingKeys: String, CodingKey { case hostID = "host_id", sessions }
        }
        guard data.count <= 2 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let result = try JSONDecoder().decode(Result.self, from: data)
        guard result.hostID.utf8.elementsEqual(hostID.utf8), result.sessions.count <= tasks.count else { throw CocoaError(.fileReadCorruptFile) }
        var seen: Set<String> = []
        return try result.sessions.map { row in
            guard Self.validID(row.taskID), row.sessionID.map(Self.validID) ?? true,
                  seen.insert(row.taskID).inserted,
                  let selection = tasks.first(where: { $0.taskID == row.taskID && $0.sessionID == row.sessionID }),
                  SessionIdentity.same(selection.trailID, row.trailID),
                  row.chapter.valid, row.chapter.turns == nil, row.latest.valid, row.latest.turn == row.chapter.last,
                  SessionChapters.validPending(source: row.source, last: row.latest.turn,
                                               from: row.pendingFrom, preview: row.pendingTurn)
            else { throw CocoaError(.fileReadCorruptFile) }
            return SessionSummary(hostID: hostID, selection: selection, row: row)
        }
    }
}

/// A private, in-memory projection. Nothing here is written into a session
/// record or handed to a plugin, the relay, or a notification.
public struct SessionSummary: Sendable, Equatable {
    fileprivate struct Row: Decodable, Equatable, Sendable {
        let taskID: String
        let sessionID: String?
        let trailID: String?
        let source: SessionChapters.Source
        let chapter: SessionChapters.Chapter
        let latest: SessionChapters.Turn
        let pendingFrom: Int?
        var pendingTurn: SessionChapters.PendingTurn?
        enum CodingKeys: String, CodingKey {
            case taskID = "task_id", sessionID = "session_id", trailID = "trail_session_id", source, chapter, latest = "latest_turn"
            case pendingFrom = "pending_from", pendingTurn = "pending_turn"
        }
    }

    public let hostID: String
    public let selection: SessionSummaryRequest.Selection
    fileprivate var row: Row
    public var taskID: String { row.taskID }
    public var sessionID: String? { row.sessionID }
    public var hasDigest: Bool { row.source == .summaries }
    public var chapter: SessionChapters.Chapter { row.chapter }
    public var latest: SessionChapters.Turn { row.latest }
    public var pendingTurn: SessionChapters.PendingTurn? { row.pendingTurn }
    public var pendingFrom: Int? { row.pendingFrom }

    /// A confirmed title and latest turn can outlive a short-lived preview.
    public func withoutPreview() -> Self {
        var result = self
        result.row.pendingTurn = nil
        return result
    }

    public func matches(_ task: TaskRecord) -> Bool {
        SessionSummaryRequest.Selection(task, host: hostID) == selection
    }

    /// Expanding a chapter includes its turns. Compare the parts shared with
    /// the grid, including corrections that keep the same exchange ID.
    fileprivate func matches(_ page: SessionChapters) -> Bool {
        guard let current = page.current else { return false }
        return row.source == page.source && latest == page.latestTurn
            && chapter.first == current.first && chapter.last == current.last
            && chapter.title == current.title && chapter.summary == current.summary
    }

    /// A correction or redaction can preserve every ID. Compare the full
    /// in-memory value without adding any text or digest to a request.
    public struct Head: Equatable, Sendable {
        fileprivate let summary: SessionSummary
    }

    public var head: Head { Head(summary: self) }
}

/// spec[impl session.summary.generated+2] spec[impl summary.pending.original]
/// A missing or superseded history page leaves the current batch available.
/// Indexed activity can include a visible original before the first summary.
public struct SessionChapterDisplay: Sendable {
    public let history: SessionChapters?
    public let chapter: SessionChapters.Chapter?
    public let latest: SessionChapters.Turn?
    public let preview: SessionChapters.PendingTurn?

    public init(summary: SessionSummary?, history: SessionChapters? = nil, displayedHead: SessionSummary.Head? = nil,
                request: SessionChapterRequest? = nil) {
        // Two missing heads do not authorize a delayed digest after an empty
        // batch. Older hosts and activity-only pages have no batch to match.
        if let history, displayedHead == summary?.head,
           summary?.matches(history) ?? (history.source == .activity || request?.tracksSummary == false) {
            self.history = history
        } else {
            self.history = nil
        }
        let fallback = self.history == nil && summary?.hasDigest == true ? summary : nil
        chapter = fallback?.chapter
        latest = fallback?.latest
        preview = summary?.pendingTurn
    }
}

/// spec[impl session.summary.one] spec[impl session.summary.older-daemon]
/// Use the same fallback on the grid, in the menu, and in a session. A working
/// label comes only from public activity markers emitted by the host.
public struct SessionDisplay: Equatable, Sendable {
    public let title: String
    public let latestTurn: String?
    public let activity: String?
    public let pending: SessionChapters.PendingTurn?
    public let status: String?
    public let showingPreview: Bool
    /// Only completed summaries and questions can contain formatted prose.
    public let statusIsProse: Bool

    /// A helper may finish one turn while the next is running.
    public var progress: String? { activity ?? (showingPreview ? "Summarizing" : nil) }

    public init(_ task: TaskRecord, summary: SessionSummary? = nil) {
        let row = summary.flatMap { $0.matches(task) ? $0.row : nil }
        let summarized = row?.source == .summaries
        // spec[impl session.title.generated+2] spec[impl session.title.regenerated]
        let generated = summarized ? row?.chapter.title.map(TaskPresentation.oneLine) : nil
        title = generated ?? TaskPresentation.title(task)
        latestTurn = summarized ? row?.latest.summary : nil
        pending = row?.pendingTurn
        if task.state == .working, !task.needsYou {
            activity = TaskPresentation.activity(task.headline) ?? "Working"
        } else {
            activity = nil
        }
        // Requests for a person, launch failures, and landing updates keep priority.
        let priority = task.needsYou || task.state == .failed || TaskPresentation.landingStatus(task) != nil
        showingPreview = pending != nil && !priority
        // spec[impl markdown.rich.shared]
        statusIsProse = priority
            ? task.needsYou && task.attention?.kind == .question
            : pending == nil && latestTurn != nil
        if priority {
            status = TaskPresentation.statusText(task)
        } else if let pending {
            let excerpt = TaskPresentation.oneLine(pending.response.isEmpty ? pending.request : pending.response)
            status = activity == nil ? excerpt : "Summarizing · \(excerpt)"
        } else if let latestTurn {
            status = TaskPresentation.oneLine(latestTurn)
        } else {
            let report = TaskPresentation.statusText(task)
            status = report == activity || report == title ? nil : report
        }
    }
}
