// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A chapter request is meaningful only for a task on the authenticated local host.
public struct SessionChapterRequest: Encodable, Hashable, Sendable {
    public let hostID: String
    public let taskID: String
    public let sessionID: String?
    public var expand: Int?
    // The panel's SwiftUI identity follows the same local binding as the grid.
    private let selection: SessionSummaryRequest.Selection
    let tracksSummary: Bool

    public init?(task: TaskRecord, features: DaemonFeatures?, local: Bool) {
        guard local, let features, features.features.contains("history-chapters-v1"),
              let host = features.host, SessionSummaryRequest.validID(host),
              let selection = SessionSummaryRequest.Selection(task, host: host) else { return nil }
        hostID = host
        taskID = task.id
        sessionID = task.sessionId
        self.selection = selection
        tracksSummary = features.features.contains(SessionSummaryRequest.feature)
    }

    enum CodingKeys: String, CodingKey {
        case hostID = "host_id", taskID = "task_id", sessionID = "session_id", expand
    }

    public func read(_ data: Data) throws -> SessionChapters? {
        struct State: Decodable { let state: String }
        let decoder = JSONDecoder()
        let state = try decoder.decode(State.self, from: data).state
        if state == "unavailable" { return nil }
        guard state == "ready" else { throw CocoaError(.fileReadCorruptFile) }
        let result = try decoder.decode(SessionChapters.self, from: data)
        guard result.hostID.utf8.elementsEqual(hostID.utf8), result.taskID.utf8.elementsEqual(taskID.utf8),
              result.sessionID == sessionID, result.sessionID.map(SessionSummaryRequest.validID) ?? true,
              !result.trailSessionID.isEmpty, result.valid else { throw CocoaError(.fileReadCorruptFile) }
        let expanded = result.chapters.filter { $0.turns != nil }.map(\.first)
        guard expanded == expand.map({ [$0] }) ?? [] else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }
}

public struct SessionChapters: Decodable, Sendable {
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
    fileprivate let hostID: String
    fileprivate let taskID: String
    fileprivate let sessionID: String?

    enum CodingKeys: String, CodingKey {
        case source, chapters, latest = "latest_turn", pendingFrom = "pending_from", pendingTurn = "pending_turn"
        case hostID = "host_id", taskID = "task_id", sessionID = "session_id", trailSessionID = "trail_session_id"
    }

    /// spec[impl session.timeline.chapter-reader] spec[impl session.summary.generated+2]
    /// Expanding the current chapter moves its latest turn into the turn list
    /// on the wire. Keep the same reading order and show that turn only once.
    public var current: Chapter? { chapters.last }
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

    fileprivate var valid: Bool {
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
        return Self.validPending(source: source, last: previous, from: pendingFrom, preview: pendingTurn)
    }
}
