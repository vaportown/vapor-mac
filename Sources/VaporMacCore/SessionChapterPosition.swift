// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The selection already covers the host, task, wrapper, start time, project,
/// account and native session. Mirror the host's remaining visit fields locally.
/// A title or progress update can refresh a row without replacing its reader.
/// The prompt, folder and facets never travel in a chapter or summary request.
// spec[impl session.timeline.one-across-harnesses] spec[impl session.live.revocation]
struct SessionChapterVisit: Hashable, Sendable {
    private let prompt, folder, origin: String
    private let facets: Data?

    init?(_ task: TaskRecord) {
        prompt = task.prompt
        folder = task.cwd
        origin = (task.origin ?? .dispatch).rawValue
        var resume = task.facets["vapor.resume"]
        if case .object(var fields) = resume {
            fields["id"] = nil
            fields["account_id"] = nil
            resume = .object(fields)
        }
        let mission = task.facets["vapor.mission"], workflow = task.facets["vapor.workflow"]
        if mission == nil, workflow == nil, resume == nil {
            facets = nil
        } else {
            var fields: [String: JSONValue] = [:]
            fields["mission"] = mission
            fields["workflow"] = workflow
            fields["resume"] = resume
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let bytes = try? encoder.encode(fields) else { return nil }
            facets = bytes
        }
    }

    static func == (a: Self, b: Self) -> Bool {
        SessionIdentity.same(a.prompt, b.prompt) && SessionIdentity.same(a.folder, b.folder)
            && SessionIdentity.same(a.origin, b.origin) && a.facets == b.facets
    }
}

/// Turn numbering restarts when a session switches harnesses.
package struct SessionChapterPosition: Hashable, Sendable {
    package let first: Int
    package let earlier: String?

    package init(_ first: Int, earlier: String? = nil) {
        self.first = first
        self.earlier = earlier
    }
}

extension SessionChapters {
    package var currentProvider: ProviderKind? { Earlier.provider(trailSessionID) }

    /// An earlier source contains only completed chapters. It cannot supply
    /// an in-progress preview, a grant to open an original or a session target.
    package struct Earlier: Decodable, Sendable {
        package let trail: String
        package let source: Source
        package let chapters: [Chapter]
        let latest: Turn?

        enum CodingKeys: String, CodingKey {
            case trail = "trail_session_id", source, chapters, latest = "latest_turn"
        }

        static func provider(_ trail: String) -> ProviderKind? {
            guard let colon = trail.firstIndex(of: ":") else { return nil }
            let key = trail[trail.index(after: colon)...].utf8
            let provider = ProviderKind(rawValue: String(trail[..<colon]))
            guard key.count == 24, key.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            if case .unknown = provider { return nil }
            return provider
        }

        package var name: String { Self.provider(trail)?.displayName ?? "Earlier session" }
    }

    // spec[impl session.timeline.one-across-harnesses]
    func validateExpansion(_ query: SessionChapterRequest, data: Data) throws {
        let invalid = CocoaError(.fileReadCorruptFile)
        var expanded = chapters.filter { $0.turns != nil }.map { SessionChapterPosition($0.first) }
        if let current = query.timeline {
            guard current == trailSessionID, let earlier, earlier.count <= 4,
                  earlier.reduce(0, { $0 + $1.chapters.count }) <= 128 else { throw invalid }
            if !earlier.isEmpty {
                // Even without quotes, keys or escaping, these bytes must
                // fit. Reject a large reply before building another JSON
                // tree. The full encoded limit below also counts metadata.
                let limit = 256 * 1024
                var remaining = limit
                for row in earlier {
                    for chapter in row.chapters {
                        guard chapter.summary.utf8.count < remaining else { throw invalid }
                        remaining -= chapter.summary.utf8.count
                    }
                }
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = object["earlier"] as? [[String: Any]],
                      rows.count == earlier.count,
                      rows.allSatisfy({ Set($0.keys).isSubset(of: ["trail_session_id", "source", "chapters", "latest_turn"]) }),
                      try JSONSerialization.data(withJSONObject: rows, options: [.withoutEscapingSlashes]).count <= limit
                else { throw invalid }
            }
            var seen: Set<String> = [current]
            for row in earlier {
                guard Earlier.provider(row.trail) != nil, seen.insert(row.trail).inserted, !row.chapters.isEmpty,
                      Self.validSequence(row.chapters, latest: row.latest) else { throw invalid }
                for chapter in row.chapters where chapter.turns != nil {
                    expanded.append(SessionChapterPosition(chapter.first, earlier: row.trail))
                }
            }
        } else if earlier != nil || query.earlier != nil {
            throw invalid
        }
        let requested = query.expand.map { [SessionChapterPosition($0, earlier: query.earlier)] } ?? []
        guard expanded == requested, query.earlier == nil || query.expand != nil else { throw invalid }
    }
}
