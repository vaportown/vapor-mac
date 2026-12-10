// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// One row of the project picker.
public struct ProjectChoice: Identifiable, Equatable, Hashable, Sendable {
    /// The name sent to the daemon when this project is chosen.
    public let name: String
    /// Where it lives, shortened (`~/src/acme-api`).
    public let location: String
    /// A Rex session is open for it right now.
    public let isActiveInRex: Bool
    /// The repository this checkout is a worktree of, if it is one.
    public let worktreeOf: String?
    /// For a repository: how many worktrees of it are known.
    public let worktreeCount: Int

    public var id: String { name }
    public var isWorktree: Bool { worktreeOf != nil }

    /// Muted context beside the name: where a repository lives, or what a worktree belongs to.
    public var detail: String {
        if let worktreeOf {
            return "worktree of \(worktreeOf)"
        }
        return location
    }

    public init(
        name: String,
        location: String,
        isActiveInRex: Bool,
        worktreeOf: String? = nil,
        worktreeCount: Int = 0
    ) {
        self.name = name
        self.location = location
        self.isActiveInRex = isActiveInRex
        self.worktreeOf = worktreeOf
        self.worktreeCount = worktreeCount
    }
}

/// Turns the daemon's flat project list into a short, meaningful picker list.
///
/// A machine that works in git worktrees has dozens of look-alike directories
/// (`acme-api-fix-login-1203`, …) next to each real repository. Listed flat they bury the
/// repositories and nothing says what they are. Here worktrees are folded into their
/// repository and only surface when they are in use or searched for.
public enum ProjectCatalog {
    /// Rows for the picker.
    ///
    /// - With an empty `query`: open Rex sessions first, then recently used projects in the
    ///   order given, then the remaining repositories by name. A worktree is listed only if
    ///   it has an open Rex session, was used recently, or is the current selection.
    /// - With a `query`: every project and worktree that matches, best match first.
    public static func choices(
        projects: [ProjectInfo],
        recentProjectNames: [String] = [],
        selected: String? = nil,
        query: String = "",
        homeDirectory: String? = nil
    ) -> [ProjectChoice] {
        let all = projectRows(projects, homeDirectory: homeDirectory)

        var recentRank: [String: Int] = [:]
        for (index, name) in recentProjectNames.enumerated() {
            let key = name.lowercased()
            if recentRank[key] == nil {
                recentRank[key] = index
            }
        }
        let selectedKey = selected?.lowercased()

        func baseOrder(_ lhs: ProjectChoice, _ rhs: ProjectChoice) -> Bool {
            if lhs.isActiveInRex != rhs.isActiveInRex {
                return lhs.isActiveInRex
            }
            let lhsRecent = recentRank[lhs.name.lowercased()]
            let rhsRecent = recentRank[rhs.name.lowercased()]
            switch (lhsRecent, rhsRecent) {
            case let (l?, r?) where l != r: return l < r
            case (.some, nil): return true
            case (nil, .some): return false
            default: break
            }
            if lhs.isWorktree != rhs.isWorktree {
                return !lhs.isWorktree
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            return all
                .filter { choice in
                    guard choice.isWorktree else { return true }
                    let key = choice.name.lowercased()
                    return choice.isActiveInRex || recentRank[key] != nil || key == selectedKey
                }
                .sorted(by: baseOrder)
        }

        let candidates = Array(Set(all.flatMap { [$0.name, $0.worktreeOf].compactMap { $0 } }))
        let scores = fuzzyScores(query: trimmedQuery, candidates: candidates)
        return all
            .compactMap { choice -> (ProjectChoice, Int)? in
                let nameScore = scores[choice.name]
                // A match on the repository name also finds its worktrees, ranked below it.
                let parentScore = choice.worktreeOf
                    .flatMap { scores[$0] }
                    .map { $0 / 2 }
                guard let score = [nameScore, parentScore].compactMap({ $0 }).max() else {
                    return nil
                }
                return (choice, score)
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 {
                    return lhs.1 > rhs.1
                }
                return baseOrder(lhs.0, rhs.0)
            }
            .map(\.0)
    }

    private static func projectRows(_ projects: [ProjectInfo], homeDirectory: String?) -> [ProjectChoice] {
        let counts: [String: Int]
        #if canImport(VaporCoreBindings)
        if let groups = try? foldedProjects(projects) {
            counts = Dictionary(groups.map { ($0.primary.id, $0.worktrees.count) }, uniquingKeysWith: max)
        } else {
            counts = compatibleWorktreeCounts(projects)
        }
        #else
        counts = compatibleWorktreeCounts(projects)
        #endif
        // Rust may generate a display-only header for orphan worktrees. Dispatch targets must
        // always retain the names in the host's catalog, along with their original tie order.
        let items = projects.map { ($0, $0.worktreeOf == nil ? counts[$0.id, default: 0] : 0) }
        var seen = Set<String>()
        return items.compactMap { project, count in
            let key = project.name.lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            return ProjectChoice(name: project.name, location: abbreviatePath(project.path, homeDirectory: homeDirectory),
                                 isActiveInRex: project.activeRexSession, worktreeOf: project.worktreeOf, worktreeCount: count)
        }
    }

    private static func compatibleWorktreeCounts(_ projects: [ProjectInfo]) -> [String: Int] {
        var byHostAndName: [String?: [String: Int]] = [:]
        for project in projects {
            if let parent = project.worktreeOf { byHostAndName[project.hostId, default: [:]][parent.lowercased(), default: 0] += 1 }
        }
        return Dictionary(projects.map { ($0.id, byHostAndName[$0.hostId]?[$0.name.lowercased()] ?? 0) }, uniquingKeysWith: max)
    }

    #if canImport(VaporCoreBindings)
    struct FoldedProjects: Decodable {
        let primary: ProjectInfo
        let worktrees: [ProjectInfo]
    }
    static func foldedProjects(_ projects: [ProjectInfo]) throws -> [FoldedProjects] {
        let input = String(decoding: try JSONEncoder().encode(projects), as: UTF8.self)
        let json = try foldProjectsJson(projectsJson: input)
        return try JSONDecoder().decode([FoldedProjects].self, from: Data(json.utf8))
    }
    #endif

    /// Project names of the most recent tasks, newest first, without repeats.
    public static func recentProjectNames(tasks: [TaskRecord], limit: Int = 5) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for task in tasks.sorted(by: { $0.updatedAtSecs > $1.updatedAtSecs }) {
            let name = task.project.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
            if names.count >= limit {
                break
            }
        }
        return names
    }

    private static func fuzzyScores(query: String, candidates: [String]) -> [String: Int] {
        #if canImport(VaporCoreBindings)
        if let input = try? JSONEncoder().encode(candidates),
           let raw = try? projectFuzzyScoresJson(query: query, candidatesJson: String(decoding: input, as: UTF8.self)),
           let scores = try? JSONDecoder().decode([Int?].self, from: Data(raw.utf8)), scores.count == candidates.count {
            return Dictionary(uniqueKeysWithValues: zip(candidates, scores).compactMap { candidate, score in
                score.map { (candidate, $0) }
            })
        }
        #endif
        return Dictionary(uniqueKeysWithValues: candidates.compactMap { name in
            fuzzyScore(query: query, candidate: name).map { (name, $0) }
        })
    }

    /// Case-insensitive match score, or `nil` when `query` does not match at all:
    /// exact 1000, prefix 850, contains 700 (earlier is better), in-order letters 100.
    public static func fuzzyScore(query: String, candidate: String) -> Int? {
        let needle = query.lowercased()
        let haystack = candidate.lowercased()
        guard !needle.isEmpty else { return 0 }
        if haystack == needle {
            return 1000
        }
        if haystack.hasPrefix(needle) {
            return 850
        }
        if let range = haystack.range(of: needle) {
            let offset = haystack.distance(from: haystack.startIndex, to: range.lowerBound)
            return 700 - min(offset, 100)
        }
        var cursor = haystack.startIndex
        for character in needle {
            guard let found = haystack[cursor...].firstIndex(of: character) else {
                return nil
            }
            cursor = haystack.index(after: found)
        }
        return 100
    }

    /// `/home/me/src/acme-api` → `~/src/acme-api` when the home folder is `/home/me`.
    public static func abbreviatePath(_ path: String, homeDirectory: String?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let home = homeDirectory?.trimmingCharacters(in: .whitespaces), !home.isEmpty else {
            return trimmed
        }
        let normalizedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        if trimmed == normalizedHome {
            return "~"
        }
        if trimmed.hasPrefix(normalizedHome + "/") {
            return "~" + trimmed.dropFirst(normalizedHome.count)
        }
        return trimmed
    }
}
