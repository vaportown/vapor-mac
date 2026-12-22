// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A wrapper can change native conversations before its update reaches the app.
/// The daemon resolves Mission passes without a native facet from its local receipts.
/// spec[impl session.timeline.from-trail]
enum ChapterSource: Hashable, Sendable {
    case conversation(provider: String, id: String)
    case mission(provider: String)

    init?(_ task: TaskRecord) {
        if case .unknown = task.provider { return nil }
        let provider = task.provider.rawValue
        let facet = task.facets["vapor.native_session"]
        if let wrapper = task.sessionId, wrapper.hasPrefix("mission-") {
            let pass = wrapper.dropFirst("mission-".count)
            guard pass.utf8.count == 32, pass.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            if facet == nil {
                self = .mission(provider: provider)
                return
            }
        }
        guard facet?["provider"]?.stringValue == provider, let id = facet?["id"]?.stringValue,
              id.utf8.count == 36, UUID(uuidString: id) != nil else { return nil }
        self = .conversation(provider: provider, id: id)
    }

    /// Hash the original UUID spelling only when encoding or checking a reply.
    var trailID: String? {
        guard case let .conversation(provider, id) = self else { return nil }
        let digest = TelemetryHash.sha256(Array("\(provider):\(id)".utf8))
        return "\(provider):\(TelemetryHash.hex(Array(digest.prefix(12))))"
    }

    func accepts(_ trail: String) -> Bool {
        guard case let .mission(provider) = self else { return SessionIdentity.same(trailID, trail) }
        let prefix = provider + ":"
        let suffix = trail.utf8.dropFirst(prefix.utf8.count)
        return trail.hasPrefix(prefix) && suffix.count == 24
            && suffix.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// A chapter request is meaningful only for a task on the authenticated local host.
public struct SessionChapterRequest: Encodable, Hashable, Sendable {
    public let hostID: String
    public let taskID: String
    public let sessionID: String?
    public var expand: Int?
    // The panel's SwiftUI identity follows the same local binding as the grid.
    private let selection: SessionSummaryRequest.Selection
    package let tracksSummary: Bool
    private let originals: Bool
    private let supportsTimeline: Bool
    package private(set) var timeline: String?
    package private(set) var earlier: String?

    package enum ReadFailure: Error { case conversationChanged, earlierBusy }

    public init?(task: TaskRecord, features: DaemonFeatures?, local: Bool) {
        guard local, let features, features.features.contains("history-chapters-v1"),
              let host = features.host, SessionSummaryRequest.validID(host),
              let selection = SessionSummaryRequest.Selection(task, host: host), selection.source != nil else { return nil }
        hostID = host
        taskID = task.id
        sessionID = task.sessionId
        self.selection = selection
        tracksSummary = selection.canReadBatch(on: features)
        originals = features.features.contains("history-turn-original-v1")
        supportsTimeline = features.features.contains("history-session-timeline-v1")
    }

    /// Only the local reader opts in. Nearby sharing and original-turn
    /// requests remain confined to the current native conversation.
    // spec[impl session.timeline.one-across-harnesses]
    package func localHistory(expanding position: SessionChapterPosition?) throws -> Self {
        var query = self
        query.timeline = supportsTimeline && sessionID != nil ? selection.trailID : nil
        query.earlier = position?.earlier
        query.expand = position?.first
        if let prior = query.earlier {
            guard let current = query.timeline, prior != current,
                  SessionChapters.Earlier.provider(prior) != nil, let first = query.expand,
                  (1...8192).contains(first) else { throw ReadFailure.conversationChanged }
        }
        return query
    }

    package func original(_ turn: SessionChapters.Turn, trail: String? = nil) -> OriginalTurnRequest? {
        guard !SessionChapters.hasNoReply(turn.summary) else { return nil }
        return request(for: turn, trail: trail)
    }

    // spec[impl summary.final.fallback] spec[impl summary.reader.disclosure]
    package func originalReply(_ summary: SessionSummary) -> OriginalTurnRequest? {
        // The chapter may cover an older exchange. Only use the excerpt's own
        // identity, even when its text happens to match a local status label.
        guard SessionIdentity.same(hostID, summary.hostID), selection == summary.selection,
              let turn = summary.replyTurn else { return nil }
        return request(for: turn, trail: nil)
    }

    private func request(for turn: SessionChapters.Turn, trail: String?) -> OriginalTurnRequest? {
        guard earlier == nil, originals, let sessionID, let trail = trail ?? selection.trailID,
              selection.source?.accepts(trail) == true, let number = UInt32(exactly: turn.turn), number > 0,
              !turn.exchangeID.isEmpty, turn.exchangeID.utf8.count <= 256 else { return nil }
        return OriginalTurnRequest(host: hostID, row: taskID, session: sessionID, trail: trail,
                                   turn: number, exchange: turn.exchangeID)
    }

    enum CodingKeys: String, CodingKey {
        case hostID = "host_id", taskID = "task_id", sessionID = "session_id", expand, timeline, earlier
    }

    public func read(_ data: Data) throws -> SessionChapters? {
        enum Response: Decodable {
            case unavailable(String?)
            case ready(SessionChapters)

            init(from decoder: Decoder) throws {
                struct State: Decodable { let state: String; let reason: String? }
                let status = try State(from: decoder)
                switch status.state {
                case "unavailable": self = .unavailable(status.reason)
                case "ready": self = .ready(try SessionChapters(from: decoder))
                default: throw CocoaError(.fileReadCorruptFile)
                }
            }
        }

        let result: SessionChapters
        switch try JSONDecoder().decode(Response.self, from: data) {
        case .unavailable(let reason):
            if timeline != nil, reason == "scope_changed" { throw ReadFailure.conversationChanged }
            if earlier != nil, reason == "reader_busy" || reason == "host_unavailable" {
                throw ReadFailure.earlierBusy
            }
            return nil
        case .ready(let page):
            result = page
        }
        guard result.hostID.utf8.elementsEqual(hostID.utf8), result.taskID.utf8.elementsEqual(taskID.utf8),
              result.sessionID == sessionID, result.sessionID.map(SessionSummaryRequest.validID) ?? true,
              result.valid else { throw CocoaError(.fileReadCorruptFile) }
        guard selection.source?.accepts(result.trailSessionID) == true else { throw ReadFailure.conversationChanged }
        try result.validateExpansion(self, data: data)
        return result
    }
}

public struct SessionChapters: Decodable, Sendable {
    /// The host may repair a gap with a labelled excerpt of the reply.
    /// Its presence in the summary timeline does not imply generation.
    package static let excerptPrefix = "Excerpt · "
    public static func isExcerpt(_ text: String) -> Bool { text.hasPrefix(excerptPrefix) }

    /// Only these complete host labels describe a turn. A reply excerpt can
    /// contain the same words and must never be interpreted as a status.
    package enum SummaryStatus: String, Sendable {
        case failed = "Summary unavailable. Turn failed."
        case interrupted = "Summary unavailable. Turn interrupted."
        case oversized = "Summary unavailable. Turn exceeds the size limit."
        case original = "Summary unavailable. Open the original reply."
        case fuel = "Summary unavailable. This turn exceeds the helper fuel limit."
        case first = "The first turn has no generated summary."
    }

    /// A missing summary can refer to a completed reply. The regular reader
    /// cannot retrieve failed, interrupted or oversized originals.
    fileprivate static func hasNoReply(_ text: String) -> Bool {
        switch SummaryStatus(rawValue: text) {
        case .failed, .interrupted, .oversized: true
        default: false
        }
    }

    package static func isStatus(_ text: String) -> Bool { SummaryStatus(rawValue: text) != nil }

    package static func isGenerated(_ text: String) -> Bool { !isExcerpt(text) && !isStatus(text) }

    public enum Source: String, Decodable, Sendable {
        case summaries = "supplied_digests", activity = "indexed_activity"
    }

    public struct Turn: Decodable, Equatable, Sendable {
        public let turn: Int
        public let exchangeID: String
        public let summary: String
        enum CodingKeys: String, CodingKey { case turn, exchangeID = "exchange_id", summary }

        var valid: Bool {
            turn > 0 && !exchangeID.isEmpty && SessionChapters.validText(summary, limit: 512)
        }
    }

    /// Visible conversation text, returned only while an authorized summary is running.
    public struct PendingTurn: Decodable, Equatable, Sendable {
        public let turn: Int
        public let exchangeID: String
        public let request: String
        public let response: String
        enum CodingKeys: String, CodingKey { case turn, exchangeID = "exchange_id", request, response }
    }

    public struct Chapter: Decodable, Equatable, Sendable {
        public let first: Int
        public let last: Int
        public let title: String?
        public let summary: String
        public let turns: [Turn]?
        enum CodingKeys: String, CodingKey { case first = "first_turn", last = "last_turn", title, summary, turns }

        var valid: Bool {
            first > 0 && last >= first && last <= Int(UInt32.max)
                && (title.map { SessionChapters.validText($0, limit: 96) } ?? true)
                && SessionChapters.validText(summary, limit: 2048)
        }
    }

    public let source: Source
    public let chapters: [Chapter]
    public let latest: Turn?
    public let pendingFrom: Int?
    public let pendingTurn: PendingTurn?
    public let trailSessionID: String
    package let earlier: [Earlier]?
    fileprivate let hostID: String
    fileprivate let taskID: String
    fileprivate let sessionID: String?

    enum CodingKeys: String, CodingKey {
        case source, chapters, latest = "latest_turn", pendingFrom = "pending_from", pendingTurn = "pending_turn"
        case earlier
        case hostID = "host_id", taskID = "task_id", sessionID = "session_id", trailSessionID = "trail_session_id"
    }

    /// spec[impl session.timeline.chapter-reader] spec[impl session.summary.generated+2]
    /// Expanding the current chapter moves its latest turn into the turn list
    /// on the wire. Keep the same reading order and show that turn only once.
    public var current: Chapter? { chapters.last }
    package func belongs(to request: SessionChapterRequest) -> Bool {
        valid && SessionIdentity.same(hostID, request.hostID)
            && SessionIdentity.same(taskID, request.taskID) && SessionIdentity.same(sessionID, request.sessionID)
    }
    public var latestTurn: Turn? { latest ?? current?.turns?.last }

    public func expandedTurns(for chapter: Chapter) -> [Turn] {
        guard let turns = chapter.turns else { return [] }
        return current?.first == chapter.first ? Array(turns.dropLast()) : turns
    }

    private static func validText(_ value: String, limit: Int) -> Bool {
        value.unicodeScalars.count <= limit && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func validPending(source: Source, last: Int, from: Int?, preview: PendingTurn?) -> Bool {
        guard let from else { return preview == nil }
        // Indexed activity can include turns whose summary is catching up.
        guard from > 0, from <= Int(UInt32.max), last < .max,
              from == last + 1 || (source == .activity && from <= last) else { return false }
        guard let preview else { return true }
        return preview.turn == from && !preview.exchangeID.isEmpty
            && preview.request.unicodeScalars.count <= 2048 && preview.response.unicodeScalars.count <= 2048
    }

    static func validSequence(_ chapters: [Chapter], latest: Turn?) -> Bool {
        var previous = 0
        for chapter in chapters {
            guard previous < .max, chapter.first == previous + 1, chapter.valid else { return false }
            if let turns = chapter.turns {
                guard turns.count == chapter.last - chapter.first + 1 else { return false }
                for (offset, entry) in turns.enumerated() {
                    guard entry.turn == chapter.first + offset, entry.valid
                    else { return false }
                }
            }
            previous = chapter.last
        }
        if let last = chapters.last, last.turns == nil {
            guard let latest, latest.turn == last.last, latest.valid else { return false }
        } else if latest != nil { return false }
        return true
    }

    fileprivate var valid: Bool {
        Self.validSequence(chapters, latest: latest)
            && Self.validPending(source: source, last: chapters.last?.last ?? 0, from: pendingFrom, preview: pendingTurn)
    }
}
