// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public enum ComposerHistoryKind: String, Codable, Sendable {
    case prompt
    case turnSummary = "turn_summary"
    case chapterSummary = "chapter_summary"

    public var label: String {
        switch self {
        case .prompt: "Prompt"
        case .turnSummary: "Turn summary"
        case .chapterSummary: "Chapter summary"
        }
    }
}

public struct ComposerHistoryItem: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: ComposerHistoryKind
    public let sessionID: String
    public let project: String?
    public let startedAtSecs: UInt64
    public let excerpt: String

    enum CodingKeys: String, CodingKey {
        case id, kind, project, excerpt, sessionID = "session_id", startedAtSecs = "started_at_secs"
    }
}

public struct ComposerHistoryPage: Decodable, Sendable {
    public let items: [ComposerHistoryItem]
    public let nextCursor: String?
    public let projects: [String]
    public let usedVectors: Bool
    enum CodingKeys: String, CodingKey { case items, projects, nextCursor = "next_cursor", usedVectors = "used_vectors" }
}

public struct ComposerHistoryFilter: Equatable, Sendable {
    public var query = ""
    public var similarMeaning = false
    public var project: String?
    public var after: UInt64?
    public var before: UInt64?

    public init() {}

    /// The host binds its cursor to the exact query and project bytes.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.query.utf8.elementsEqual(rhs.query.utf8) && SessionIdentity.same(lhs.project, rhs.project)
            && lhs.similarMeaning == rhs.similarMeaning && lhs.after == rhs.after && lhs.before == rhs.before
    }

    /// A calendar day can last 23 or 25 hours. The upper bound is the first instant of the next day.
    public mutating func setDays(from first: Date, through last: Date, calendar: Calendar = .current) {
        let lower = calendar.startOfDay(for: min(first, last))
        let upperDay = calendar.startOfDay(for: max(first, last))
        after = UInt64(max(0, lower.timeIntervalSince1970))
        before = calendar.date(byAdding: .day, value: 1, to: upperDay).map { UInt64(max(0, $0.timeIntervalSince1970)) }
    }

    /// Older hosts and paired clients may only have the session rows already on this device.
    public func available(on records: [TaskRecord], limit: Int) -> ComposerHistoryPage {
        guard query.utf8.count <= 256 else {
            return ComposerHistoryPage(items: [], nextCursor: nil, projects: [], usedVectors: false)
        }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let prompts = records.filter { !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let projects = Set(prompts.map(\.project).filter { !$0.isEmpty }).sorted()
        let ranked = prompts.compactMap { record -> (TaskRecord, Int, String.Index?)? in
            guard !Task.isCancelled, project == nil || project == record.project,
                  after.map({ record.createdAtSecs >= $0 }) ?? true,
                  before.map({ record.createdAtSecs < $0 }) ?? true else { return nil }
            let text = record.prompt
            var first: String.Index?
            var score = 0
            for word in words {
                if let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                    first = min(first ?? range.lowerBound, range.lowerBound)
                    score += 4
                } else if record.project.localizedCaseInsensitiveContains(word) {
                    score += 2
                } else if word.count >= 4, let match = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .first(where: { Self.oneEdit(word.lowercased(), String($0).lowercased()) }) {
                    first = min(first ?? match.startIndex, match.startIndex)
                    score += 1
                } else {
                    return nil
                }
            }
            return (record, score, first)
        }.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            if $0.0.createdAtSecs != $1.0.createdAtSecs { return $0.0.createdAtSecs > $1.0.createdAtSecs }
            if $0.0.id != $1.0.id { return $0.0.id < $1.0.id }
            // Activity can reorder equal-time sessions on different Macs.
            return $0.0.hostIdentity < $1.0.hostIdentity
        }
        let items = ranked.prefix(max(0, limit)).map { record, _, match in
            let text = record.prompt
            let start = match.flatMap { text.index($0, offsetBy: -100, limitedBy: text.startIndex) } ?? text.startIndex
            let excerpt = text[start...].prefix(480)
            return ComposerHistoryItem(id: record.hostIdentity, kind: .prompt, sessionID: record.id,
                project: record.project, startedAtSecs: record.createdAtSecs,
                excerpt: (start > text.startIndex ? "…" : "") + excerpt + (excerpt.endIndex < text.endIndex ? "…" : ""))
        }
        return ComposerHistoryPage(items: items, nextCursor: nil, projects: projects, usedVectors: false)
    }

    /// One insertion, deletion, substitution or neighboring transposition in a word.
    static func oneEdit(_ lhs: String, _ rhs: String) -> Bool {
        guard abs(lhs.utf8.count - rhs.utf8.count) <= 4, lhs.count <= 64, rhs.count <= 65 else { return false }
        let a = Array(lhs), b = Array(rhs)
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0, j = 0
        while i < a.count, j < b.count, a[i] == b[j] { i += 1; j += 1 }
        if i == a.count || j == b.count { return true }
        if a.count == b.count {
            if a[(i + 1)...].elementsEqual(b[(j + 1)...]) { return true }
            return i + 1 < a.count && a[i] == b[j + 1] && a[i + 1] == b[j]
                && a[(i + 2)...].elementsEqual(b[(j + 2)...])
        }
        if a.count > b.count { i += 1 } else { j += 1 }
        return a[i...].elementsEqual(b[j...])
    }
}

public struct ComposerHistoryRequest: Encodable, Sendable {
    public let q: String
    public let project: String?
    public let after: UInt64?
    public let before: UInt64?
    public let cursor: String?
    public let hybrid: Bool?
    public let limit = 25

    public init(filter: ComposerHistoryFilter, cursor: String?) throws {
        guard filter.query.utf8.count <= 256, (filter.project?.utf8.count ?? 0) <= 256,
              (cursor?.utf8.count ?? 0) <= 4096,
              filter.after.flatMap({ a in filter.before.map { a < $0 } }) ?? true else { throw VaporClientError.invalidURL }
        hybrid = filter.similarMeaning && !filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? true : nil
        self.q = filter.query
        self.project = filter.project
        self.after = filter.after
        self.before = filter.before
        self.cursor = cursor
    }

    public func decodePage(_ data: Data) throws -> ComposerHistoryPage {
        guard data.count <= 512 * 1024 else { throw VaporClientError.invalidResponse }
        let page = try JSONDecoder().decode(ComposerHistoryPage.self, from: data)
        guard !page.usedVectors || hybrid == true, page.items.count <= limit, Set(page.items.map(\.id)).count == page.items.count,
              page.items.allSatisfy({ !$0.id.isEmpty && !$0.sessionID.isEmpty && $0.excerpt.utf8.count <= 16384 }),
              page.nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 && $0 != cursor }) ?? true
        else { throw VaporClientError.invalidResponse }
        return page
    }
}
