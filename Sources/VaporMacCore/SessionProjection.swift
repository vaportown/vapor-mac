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
        didSet {
            revision = SessionListRevision()
            ordered = false
        }
    }
    private(set) var revision = SessionListRevision()

    // The public list can be set or edited directly. Only trust the order
    // established by a previous event until the next such write.
    private var ordered = false

    mutating func update(_ task: TaskRecord, replacing index: Int?) {
        let wasOrdered = ordered
        Self.update(&rows, replacing: index, with: task, ordered: wasOrdered)
        ordered = true
    }

    private static func update(_ rows: inout [TaskRecord], replacing index: Int?, with task: TaskRecord, ordered: Bool) {
        let limit = PoolState.maxTrackedTasks
        guard ordered else {
            if let index { rows[index] = task } else { rows.append(task) }
            rows.sort(by: PoolReducer.precedes)
            if rows.count > limit { rows.removeLast(rows.count - limit) }
            return
        }

        // Binary search the list without its old occupant. Match a stable sort:
        // an equal row keeps its place before or after the edited one.
        let former = index ?? rows.endIndex
        var low = 0
        var high = index == nil ? rows.count : rows.count - 1
        while low < high {
            let mid = (low + high) / 2
            let before = mid < former
                ? !PoolReducer.precedes(task, rows[mid])
                : PoolReducer.precedes(rows[mid + 1], task)
            if before { low = mid + 1 } else { high = mid }
        }
        if let index, index == low {
            rows[index] = task
            return
        }
        if let index {
            rows.remove(at: index)
        } else if rows.count == limit {
            if low == limit { return }
            rows.removeLast()
        }
        rows.insert(task, at: low)
    }

    init(rows: [TaskRecord]) { self.rows = rows }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.rows == rhs.rows }
}

/// The presenter and the grid both join by byte-exact host and task, never by list position.
private func sessionPositions(_ tasks: [TaskRecord]) -> [String: Int]? {
    var positions: [String: Int] = [:]
    positions.reserveCapacity(tasks.count)
    for (index, task) in tasks.enumerated() {
        guard positions.updateValue(index, forKey: task.hostIdentity) == nil else { return nil }
    }
    return positions
}

extension SessionGridLayout {
    /// spec[impl session.grid.stable-order]
    /// The base grid combines all three open buckets before applying marks and subject order.
    /// Latest is a separate projection. The caller must have the same marks and host
    /// and an unfiltered grid. The menu and search keep the presenter's own ordering.
    package func refreshingActivity(_ tasks: [TaskRecord], lookup: SessionMarks.Lookup,
                                    groupsBySubject: Bool, showingArchive: Bool) -> SessionGridLayout? {
        guard !tasks.isEmpty, tasks.count <= PoolState.maxTrackedTasks,
              var positions = sessionPositions(tasks) else { return nil }
        func refreshed(_ rows: [TaskRecord], recent: Bool = false) -> [TaskRecord]? {
            var result: [TaskRecord] = []
            result.reserveCapacity(rows.count)
            for row in rows {
                guard let index = positions.removeValue(forKey: row.hostIdentity) else { return nil }
                let next = tasks[index]
                guard row.canRefreshSubject(with: next, groupsBySubject: groupsBySubject),
                      next.state == row.state || (row.state.isActive && next.state.isActive),
                      !recent || next.updatedAtSecs == row.updatedAtSecs else { return nil }
                result.append(next)
            }
            return result
        }
        if showingArchive {
            // Archive order comes from the marks and host identities. An
            // older marked session can return to the tracked list at any time.
            guard let archived = refreshed(archived),
                  positions.values.allSatisfy({ !lookup.isArchived(tasks[$0]) }) else { return nil }
            return SessionGridLayout(archived: archived)
        }
        guard let pinned = refreshed(pinned), let sessions = refreshed(sessions),
              let recent = refreshed(recent, recent: true),
              positions.values.allSatisfy({ lookup.isArchived(tasks[$0]) }) else { return nil }
        return SessionGridLayout(pinned: pinned, sessions: sessions, recent: recent, pinnedEnded: pinnedEnded)
    }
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
        guard var originals = sessionPositions(tasks) else { return nil }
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

extension TaskRecord {
    /// A row and its extensions consume the original spelling of identifiers,
    /// paths, prompts, and facet values. Swift treats some distinct UTF-8 sequences as equal.
    package func sameSurfaceRecord(as other: TaskRecord) -> Bool {
        self == other && hasSameArchiveBinding(as: other)
            && SessionIdentity.same(accountId, other.accountId)
            && SessionIdentity.same(prompt, other.prompt)
            && SessionIdentity.same(title, other.title)
            && SessionIdentity.same(project, other.project)
            && SessionIdentity.same(cwd, other.cwd)
            && SessionIdentity.same(headline, other.headline)
            && SessionIdentity.same(model, other.model)
            && SessionIdentity.same(provider.rawValue, other.provider.rawValue)
            && SessionIdentity.same(state.rawValue, other.state.rawValue)
            && SessionIdentity.same(origin?.rawValue, other.origin?.rawValue)
            && SessionIdentity.same(tier?.rawValue, other.tier?.rawValue)
            && SessionIdentity.same(attention?.message, other.attention?.message)
            && SessionIdentity.same(attention?.kind.rawValue, other.attention?.kind.rawValue)
            && (facets.isEmpty || Self.sameFacet(.object(facets), .object(other.facets)))
    }

    private static func sameFacet(_ a: JSONValue, _ b: JSONValue) -> Bool {
        switch (a, b) {
        case let (.object(lhs), .object(rhs)):
            return lhs.count == rhs.count && lhs.allSatisfy { key, value in
                guard let index = rhs.index(forKey: key) else { return false }
                return SessionIdentity.same(key, rhs[index].key) && sameFacet(value, rhs[index].value)
            }
        case let (.array(lhs), .array(rhs)):
            return lhs.elementsEqual(rhs, by: sameFacet)
        case let (.string(lhs), .string(rhs)):
            return SessionIdentity.same(lhs, rhs)
        case let (.double(lhs), .double(rhs)):
            return lhs.bitPattern == rhs.bitPattern
        default:
            return a == b
        }
    }
}
