// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Identifies one version of a session list without retaining any session data.
/// Copies share it until a mutation, including a write to a nested field.
public final class SessionListRevision: Sendable, Equatable {
    public static func == (lhs: SessionListRevision, rhs: SessionListRevision) -> Bool { lhs === rhs }
}

struct SessionProjectionSource: Equatable, Sendable {
    var rows: [TaskRecord] {
        didSet { revision = SessionListRevision() }
    }
    private(set) var revision = SessionListRevision()

    init(rows: [TaskRecord]) { self.rows = rows }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.rows == rhs.rows }
}

/// Rust chooses membership, order, and labels. Decode only those fields and
/// join each row to the caller's complete record, including newer wire fields.
struct SessionProjection: Decodable {
    private struct Section: Decodable {
        struct Row: Decodable {
            struct Identity: Decodable {
                let id: String
                let hostId: String?

                enum CodingKeys: String, CodingKey { case id, hostId = "host_id" }
            }
            let task: Identity
            let projectLabel: String?

            enum CodingKeys: String, CodingKey { case task, projectLabel = "project_label" }

            init(from decoder: any Decoder) throws {
                let box = try decoder.container(keyedBy: CodingKeys.self)
                task = try box.decode(Identity.self, forKey: .task)
                // Older presenters omit the optional display label.
                projectLabel = try? box.decode(String.self, forKey: .projectLabel)
            }
        }
        let bucket: String
        let rows: [Row]
    }
    private let sections: [Section]

    /// Retain positions, never copies of the caller's records. Two client values
    /// may encode to identical JSON, such as integer and floating point facets.
    struct Order {
        var needsYou: [Int] = []
        var working: [Int] = []
        var ready: [Int] = []
        var done: [Int] = []
        var projectLabels: [String: String] = [:]

        func groups(_ tasks: [TaskRecord]) -> TaskGroups {
            var result = TaskGroups()
            result.needsYou = needsYou.map { tasks[$0] }
            result.working = working.map { tasks[$0] }
            result.ready = ready.map { tasks[$0] }
            result.done = done.map { tasks[$0] }
            result.projectLabels = projectLabels
            return result
        }
    }

    func order(_ tasks: [TaskRecord]) -> Order? {
        var originals: [String: Int] = [:]
        originals.reserveCapacity(tasks.count)
        for (index, task) in tasks.enumerated() {
            guard originals.updateValue(index, forKey: task.hostIdentity) == nil else { return nil }
        }
        var groups = Order()
        var seen: Set<String> = []
        for section in sections {
            guard seen.insert(section.bucket).inserted else { return nil }
            var projected: [Int] = []
            projected.reserveCapacity(section.rows.count)
            for row in section.rows {
                let key = SessionIdentity.key(host: row.task.hostId, id: row.task.id)
                guard let original = originals.removeValue(forKey: key) else { return nil }
                let project = tasks[original].project
                if !project.isEmpty, let label = row.projectLabel, !label.isEmpty {
                    groups.projectLabels[project] = label
                }
                projected.append(original)
            }
            switch section.bucket {
            case "needs_you": groups.needsYou = projected
            case "working": groups.working = projected
            case "ready": groups.ready = projected
            case "recent": groups.done = projected
            default: return nil
            }
        }
        return groups
    }
}

/// The menu, grid, and filtered grid share one input. Keep only the latest
/// search and unfiltered result per viewport. Compare the same bytes sent to
/// the SDK, including opaque identifiers, query spelling, and nested facets.
struct SessionProjectionCache {
    private struct Slot: Hashable {
        let viewport: VaporViewportClass
        let filtered: Bool
    }
    private struct Entry {
        let width: Float
        let query: String
        let order: SessionProjection.Order
    }
    private var revision: SessionListRevision?
    private var input: Data?
    private var entries: [Slot: Entry] = [:]
    var retainsInput: Bool { input != nil }

    mutating func groups(
        _ tasks: [TaskRecord], query: String, width: Float, revision: SessionListRevision? = nil,
        project: (Data, Bool) throws -> Data?
    ) -> TaskGroups? {
        let bytes: Data
        let changed: Bool
        if let revision, self.revision == revision, let input {
            bytes = input
            changed = false
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let encoded = try? encoder.encode(tasks) else {
                self = Self()
                return nil
            }
            bytes = encoded
            changed = input != bytes
            if changed { self = Self() }
            if let revision { self.revision = revision }
        }
        let slot = Slot(viewport: .resolve(widthPoints: Double(width)), filtered: !query.isEmpty)
        if let hit = entries[slot], hit.width == width, hit.query.utf8.elementsEqual(query.utf8) {
            return TaskPresentation.rehomeLanding(hit.order.groups(tasks))
        }
        guard let data = try? project(bytes, changed),
              let projection = try? JSONDecoder().decode(SessionProjection.self, from: data),
              let order = projection.order(tasks) else {
            self = Self()
            return nil
        }
        if tasks.count <= PoolState.maxTrackedTasks, bytes.count <= 1024 * 1024,
           data.count <= 2 * 1024 * 1024, query.utf8.count <= 4096 {
            input = bytes
            entries[slot] = Entry(width: width, query: query, order: order)
        } else {
            self = Self()
        }
        return TaskPresentation.rehomeLanding(order.groups(tasks))
    }
}
