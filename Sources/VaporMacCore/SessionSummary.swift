// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The local person endpoint accepts a batch of references. It never needs the
/// prompt, title, folder, or any other part of the conversation in its request.
public struct SessionSummaryRequest: Encodable, Hashable, Sendable {
    public static let limit = 32
    package static let boundFeature = "history-session-summaries-v2"
    package static let replyFeature = "history-reply-excerpt-v1"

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
        private let visit: SessionChapterVisit

        public init?(_ task: TaskRecord, host: String) {
            guard task.hostId == nil || task.hostId?.utf8.elementsEqual(host.utf8) == true, SessionSummaryRequest.validID(task.id),
                  task.sessionId.map(SessionSummaryRequest.validID) ?? true,
                  let visit = SessionChapterVisit(task) else { return nil }
            self.visit = visit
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

        enum CodingKeys: String, CodingKey {
            case taskID = "task_id", sessionID = "session_id", trailID = "trail_session_id", reply = "reply_excerpt"
        }

        public func encode(to encoder: Encoder) throws {
            try encode(to: encoder, reply: false)
        }

        fileprivate func encode(to encoder: Encoder, reply: Bool) throws {
            guard let source else { throw CocoaError(.coderInvalidValue) }
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(taskID, forKey: .taskID)
            try fields.encodeIfPresent(sessionID, forKey: .sessionID)
            try fields.encodeIfPresent(source.trailID, forKey: .trailID)
            if reply { try fields.encode(true, forKey: .reply) }
        }
    }

    public let hostID: String
    public let tasks: [Selection]
    // Keep a request for local reply text separate from the conversation identity.
    // A hidden search candidate can refresh its title without requesting an excerpt.
    package let replyIDs: Set<String>
    enum CodingKeys: String, CodingKey { case hostID = "host_id", tasks }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(hostID, forKey: .hostID)
        var selections = fields.nestedUnkeyedContainer(forKey: .tasks)
        for task in tasks {
            try task.encode(to: selections.superEncoder(), reply: replyIDs.contains(task.taskID))
        }
    }

    /// Bind a row once while deciding whether it can join a batch. Keep the
    /// validating host with it until we check the whole request.
    package struct Row {
        package let selection: Selection
        fileprivate let host: String
        fileprivate let visible: Bool

        package init?(_ task: TaskRecord, host: String, visible: Bool) {
            guard let selection = Selection(task, host: host) else { return nil }
            self.selection = selection
            self.host = host
            self.visible = visible
        }
    }

    public init?(tasks: [TaskRecord], features: DaemonFeatures?, local: Bool, visible: Set<String>? = nil) {
        guard local, let features, let host = features.host, Self.validID(host),
              (1...Self.limit).contains(tasks.count) else { return nil }
        let rows = tasks.compactMap { task in
            Row(task, host: host, visible: visible?.contains(task.hostIdentity) ?? true)
        }
        guard rows.count == tasks.count else { return nil }
        self.init(rows: rows[...], features: features, local: local)
    }

    package init?(rows: ArraySlice<Row>, features: DaemonFeatures, local: Bool) {
        guard local, let host = features.host, Self.validID(host), (1...Self.limit).contains(rows.count),
              rows.allSatisfy({ SessionIdentity.same($0.host, host) && $0.selection.canReadBatch(on: features) }),
              Set(rows.map(\.selection.taskID)).count == rows.count else { return nil }
        hostID = host
        tasks = rows.map(\.selection)
        // spec[impl naming.compat.features] spec[impl summary.final.fallback]
        if features.features.contains(Self.replyFeature) && features.features.contains(Self.boundFeature) {
            replyIDs = Set(rows.compactMap { row in
                guard row.visible, row.selection.sessionID != nil,
                      case .conversation = row.selection.source else { return nil }
                return row.selection.taskID
            })
        } else {
            replyIDs = []
        }
    }

    /// A follow-up may remove selections but cannot change their bindings
    /// or request an original that the first read did not authorize.
    package init?(following ids: Set<String>, in previous: Self) {
        let selected = previous.tasks.filter { ids.contains($0.taskID) }
        guard !selected.isEmpty else { return nil }
        hostID = previous.hostID
        tasks = selected
        replyIDs = previous.replyIDs.intersection(ids)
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
                  row.replyExcerpt == nil || (replyIDs.contains(row.taskID) && row.validReply),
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
        let replyExcerpt: SessionChapters.Turn?

        // spec[impl summary.final.fallback]
        var validReply: Bool {
            guard pendingTurn == nil, let reply = replyExcerpt, reply.valid,
                  reply.turn <= Int(UInt32.max), reply.exchangeID.utf8.count <= 256,
                  !reply.exchangeID.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
                  pendingFrom == nil || (latest.turn < Int.max && pendingFrom == latest.turn + 1)
            else { return false }
            let sameExchange = SessionIdentity.same(latest.exchangeID, reply.exchangeID)
            switch source {
            case .activity:
                guard reply.turn == latest.turn, sameExchange else { return false }
            case .summaries:
                // Several replies may have completed since the last chapter.
                guard pendingFrom != nil, reply.turn > latest.turn, !sameExchange else { return false }
            }
            let text = reply.summary
            return text.unicodeScalars.count <= 140
                && !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
                && TaskPresentation.oneLine(text) == text && text.split(separator: " ").count <= 40
        }

        enum CodingKeys: String, CodingKey {
            case taskID = "task_id", sessionID = "session_id", trailID = "trail_session_id", source, chapter, latest = "latest_turn"
            case pendingFrom = "pending_from", pendingTurn = "pending_turn", replyExcerpt = "reply_excerpt"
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
    package var replyTurn: SessionChapters.Turn? { row.replyExcerpt }
    public var replyExcerpt: String? { replyTurn?.summary }

    // spec[impl summary.final.fallback]
    /// Chapter metadata can change before the next reply reaches the index.
    /// This comparison is only for scheduling. Corrections replace the row.
    public func showsSameTurn(as other: Self) -> Bool {
        func identity(_ summary: Self) -> (number: Int, exchange: String) {
            if let pending = summary.pendingTurn { return (pending.turn, pending.exchangeID) }
            let turn = summary.row.replyExcerpt ?? summary.latest
            return (turn.turn, turn.exchangeID)
        }
        let a = identity(self), b = identity(other)
        return selection == other.selection && a.number == b.number && SessionIdentity.same(a.exchange, b.exchange)
    }

    /// A confirmed title and latest turn can outlive a short-lived preview.
    public func withoutPreview() -> Self {
        var result = self
        result.row.pendingTurn = nil
        return result
    }

    public func matches(_ task: TaskRecord) -> Bool {
        SessionSummaryRequest.Selection(task, host: hostID) == selection
    }

    /// Only a delayed page from this conversation may keep an earlier chapter
    /// selected. A withdrawal or a new outline drops the selection.
    package func earlierChapterToRetry(_ first: Int?, from page: SessionChapters?) -> Int? {
        guard let first, hasDigest, first < chapter.first, let page, page.source == .summaries,
              row.trailID == page.trailSessionID,
              page.chapters.contains(where: { $0.first == first && $0.last < chapter.first && $0.turns != nil }) else {
            return nil
        }
        return first
    }

    // spec[impl markdown.source.utf8] spec[impl session.timeline.live-history]
    // Equal-looking corrections can change a link or the original reply's identifier.
    private static func sameTurn(_ a: SessionChapters.Turn?, _ b: SessionChapters.Turn?) -> Bool {
        a?.turn == b?.turn && SessionIdentity.same(a?.exchangeID, b?.exchangeID)
            && SessionIdentity.same(a?.summary, b?.summary)
    }

    fileprivate static func samePreview(_ a: SessionChapters.PendingTurn?, _ b: SessionChapters.PendingTurn?) -> Bool {
        a?.turn == b?.turn && SessionIdentity.same(a?.exchangeID, b?.exchangeID)
            && SessionIdentity.same(a?.request, b?.request) && SessionIdentity.same(a?.response, b?.response)
    }

    /// The current chapter has the same outline whether or not the page includes its turns.
    private func matches(_ current: SessionChapters.Chapter, latest turn: SessionChapters.Turn?) -> Bool {
        chapter.first == current.first && chapter.last == current.last
            && SessionIdentity.same(chapter.title, current.title)
            && SessionIdentity.same(chapter.summary, current.summary) && Self.sameTurn(latest, turn)
    }

    fileprivate func matches(_ page: SessionChapters) -> Bool {
        guard let current = page.current else { return false }
        return row.source == page.source && matches(current, latest: page.latestTurn)
    }

    /// A correction or redaction can preserve every ID. Compare the full
    /// in-memory value without adding any text or digest to a request.
    public struct Head: Equatable, Sendable {
        fileprivate let summary: SessionSummary

        public static func == (lhs: Self, rhs: Self) -> Bool {
            let a = lhs.summary, b = rhs.summary
            return a.selection == b.selection && SessionIdentity.same(a.hostID, b.hostID)
                && a.row.source == b.row.source && a.matches(b.chapter, latest: b.latest)
                && a.pendingFrom == b.pendingFrom && SessionSummary.samePreview(a.pendingTurn, b.pendingTurn)
                && SessionSummary.sameTurn(a.replyTurn, b.replyTurn)
        }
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
    package let pendingFrom: Int?

    // spec[impl session.title.generated+2] spec[impl session.title.regenerated]
    /// Keep the verified generated title with its chapter, independent of
    /// the public session name. A withdrawn chapter has no title to show.
    public func currentTitle(excluding session: String?) -> String? {
        let current = history?.source == .summaries ? history?.current : chapter
        guard let title = current?.title.map(TaskPresentation.oneLine),
              !title.isEmpty, title != "Summary unavailable", title != session.map(TaskPresentation.oneLine) else { return nil }
        return title
    }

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
        // Keep the verified chapter while a delayed original catches up.
        let pending = summary?.pendingTurn
        // A confirmed page carries its own gap. Until then, keep the batch’s
        // first missing turn even if a later reply already has an excerpt.
        pendingFrom = self.history == nil && pending == nil ? summary?.pendingFrom : nil
        if let page = self.history, !SessionSummary.samePreview(page.pendingTurn, pending) {
            preview = nil
        } else {
            preview = pending
        }
    }
}

/// spec[impl session.summary.one] spec[impl session.summary.older-daemon]
/// Use the same fallback on the grid, in the menu, and in a session. A working
/// label comes only from public activity markers emitted by the host.
public struct SessionDisplay: Equatable, Sendable {
    public let title: String
    public let titleSource: String
    public let latestTurn: String?
    public let replyExcerpt: String?
    /// A row can report activity, a turn, and a pull request together.
    public enum Supplement: Equatable, Sendable {
        case turn(String)
        case reply(String)
        case report(String)

        public static let replyPrefix = "Reply · "

        public var text: String {
            switch self {
            case .turn(let text), .report(let text): text
            case .reply(let text): Self.replyPrefix + text
            }
        }
    }
    public let supplement: Supplement?
    public let activity: String?
    public var isSwitching: Bool { activity == TaskPresentation.switchingLogin }
    public let pending: SessionChapters.PendingTurn?
    public let status: String?
    public let showingPreview: Bool
    /// Keep UI labels and Markdown separate until layout. An activity
    /// marker, permission request, or landing state has no prose body.
    public struct Prose: Equatable, Sendable {
        public let prefix: String
        public let source: String

        public init(_ source: String, prefix: String = "") {
            self.prefix = prefix
            self.source = source
        }

        /// Only a generated turn receives a star. A host excerpt supplies
        /// its own label, separate from the Markdown that follows.
        package static func turn(_ text: String) -> Self {
            if SessionChapters.isExcerpt(text) {
                let prefix = SessionChapters.excerptPrefix
                return Self(String(text.dropFirst(prefix.count)), prefix: prefix)
            }
            return Self(text, prefix: "✦ ")
        }

        var line: String { prefix + TaskPresentation.oneLine(source) }
    }
    /// Older sessions report their last result in the headline. While a
    /// session works, that field carries a fixed activity or harness name.
    package static func authoredHeadline(_ task: TaskRecord, status: String?) -> Prose? {
        guard !task.needsYou, task.state != .working, let status, TaskPresentation.landingStatus(task) == nil,
              status != TaskPresentation.idleStatus, TaskPresentation.activity(status) == nil,
              !["Ready", "Launching", "Failed", "Finished", "Waiting for client status"].contains(status),
              !status.hasPrefix("Exited with status "), !status.hasPrefix("Running on "),
              !status.hasPrefix("Continued on "), !status.hasPrefix("Switching harness: "),
              status == TaskPresentation.oneLine(task.headline) else { return nil }
        return Prose(task.headline)
    }

    public let prose: Prose?
    public var statusIsProse: Bool { prose != nil }
    public let reportsLanding: Bool

    /// A helper may finish one turn while the next is running.
    public var progress: String? { activity ?? (showingPreview ? "Summarizing" : nil) }

    public init(_ task: TaskRecord, summary: SessionSummary? = nil, current: Bool = true) {
        let row = summary.flatMap { $0.matches(task) ? $0.row : nil }
        let summarized = row?.source == .summaries
        // Legacy sessions can have an empty name. Keep the same fallback
        // while the private chapter arrives, changes or is withdrawn.
        (title, titleSource) = TaskPresentation.sessionTitle(task.title, prompt: task.prompt, project: task.project, cwd: task.cwd)
        latestTurn = summarized && row?.replyExcerpt == nil ? row?.latest.summary : nil
        replyExcerpt = row?.replyExcerpt?.summary
        pending = row?.pendingTurn
        if !task.needsYou && (task.state == .working || task.state == .waiting) {
            if !current {
                activity = "Updates paused"
            } else if task.headline == "Waiting for client status" || task.state == .waiting {
                activity = "Waiting for client status"
            } else {
                activity = TaskPresentation.currentActivity(task.headline) ?? "Working"
            }
        } else {
            activity = nil
        }
        // spec[impl session.grid.activity] spec[impl summary.final.fallback]
        // A PR can outlive several turns. Keep the last result visible when
        // the next turn starts. A question or failure gets the first line.
        let landing = TaskPresentation.landingStatus(task)
        let blocked = landing != nil && task.landing?.isStuck == true
        let priority = task.needsYou || task.state == .failed || blocked
        showingPreview = pending != nil && !priority
        reportsLanding = blocked || (landing != nil && !showingPreview && latestTurn == nil && replyExcerpt == nil)
        if (priority || showingPreview), let latestTurn {
            supplement = SessionChapters.isStatus(latestTurn) ? .report(latestTurn) : .turn(latestTurn)
        } else if priority, let replyExcerpt {
            supplement = .reply(replyExcerpt)
        } else if !priority, (showingPreview || latestTurn != nil || replyExcerpt != nil), let landing {
            supplement = .report(landing)
        } else {
            supplement = nil
        }
        // spec[impl markdown.rich.shared]
        if priority {
            status = TaskPresentation.statusText(task)
            if task.needsYou, let question = task.attention, question.kind == .question, status != question.kind.label {
                prose = Prose(question.message, prefix: question.kind.label + ": ")
            } else {
                prose = Self.authoredHeadline(task, status: status)
            }
        } else if let pending {
            prose = Prose(pending.response.isEmpty ? pending.request : pending.response,
                          prefix: activity == nil ? "" : "Summarizing · ")
            status = prose?.line
        } else if let latestTurn {
            prose = SessionChapters.isStatus(latestTurn) ? nil : .turn(latestTurn)
            status = TaskPresentation.oneLine(latestTurn)
        } else if let replyExcerpt {
            prose = Prose(replyExcerpt, prefix: Supplement.replyPrefix)
            status = prose?.line
        } else {
            let report = current || activity == nil ? TaskPresentation.statusText(task) : landing
            status = report == activity || report == title ? nil : report
            prose = Self.authoredHeadline(task, status: status)
        }
    }
}
