// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A chapter request is meaningful only for a task on the authenticated local host.
public struct SessionChapterRequest: Encodable, Hashable, Sendable {
    public let hostID: String
    public let taskID: String
    public let sessionID: String?
    public var expand: Int?

    public init?(task: TaskRecord, features: DaemonFeatures?, local: Bool) {
        guard local, let features, features.features.contains("history-chapters-v1"),
              let host = features.host, !host.isEmpty, task.hostId == nil || task.hostId == host,
              !task.id.isEmpty else { return nil }
        hostID = host
        taskID = task.id
        sessionID = task.sessionId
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
        guard result.hostID == hostID, result.taskID == taskID,
              sessionID == nil || result.sessionID == sessionID,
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

    public struct Turn: Decodable, Sendable {
        public let turn: Int
        public let exchangeID: String
        public let summary: String
        enum CodingKeys: String, CodingKey { case turn, exchangeID = "exchange_id", summary }
    }

    public struct Chapter: Decodable, Sendable {
        public let first: Int
        public let last: Int
        public let summary: String
        public let turns: [Turn]?
        enum CodingKeys: String, CodingKey { case first = "first_turn", last = "last_turn", summary, turns }
    }

    public let source: Source
    public let chapters: [Chapter]
    public let latest: Turn?
    public let pendingFrom: Int?
    public let trailSessionID: String
    fileprivate let hostID: String
    fileprivate let taskID: String
    fileprivate let sessionID: String?

    enum CodingKeys: String, CodingKey {
        case source, chapters, latest = "latest_turn", pendingFrom = "pending_from"
        case hostID = "host_id", taskID = "task_id", sessionID = "session_id", trailSessionID = "trail_session_id"
    }

    fileprivate var valid: Bool {
        var previous = 0
        for chapter in chapters {
            guard previous < .max, chapter.first == previous + 1,
                  chapter.last >= chapter.first, !chapter.summary.isEmpty else { return false }
            if let turns = chapter.turns {
                guard turns.count == chapter.last - chapter.first + 1 else { return false }
                for (offset, entry) in turns.enumerated() {
                    guard entry.turn == chapter.first + offset, !entry.exchangeID.isEmpty, !entry.summary.isEmpty
                    else { return false }
                }
            }
            previous = chapter.last
        }
        if let last = chapters.last, last.turns == nil {
            guard let latest, latest.turn == last.last, !latest.exchangeID.isEmpty, !latest.summary.isEmpty else { return false }
        } else if latest != nil { return false }
        return pendingFrom.map { previous < .max && $0 == previous + 1 } ?? true
    }
}
