// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// Identifies one version of a session list without retaining any session data.
/// Copies share it until a mutation, including a write to a nested field.
public final class SessionListRevision: Sendable, Equatable {
    public static func == (lhs: SessionListRevision, rhs: SessionListRevision) -> Bool { lhs === rhs }
}

struct SessionProjectionSource: Equatable, Sendable {
    var rows: [TaskRecord] {
        didSet {
            revision = SessionListRevision()
            replacement = nil
            ordered = false
        }
    }
    private(set) var revision = SessionListRevision()
    private(set) var replacement: (base: SessionListRevision, offset: Int)?

    // Only the tracked list and the event reducer establish order. Direct
    // writes to the public list, including nested edits, invalidate it.
    private var ordered = false

    init(tracking tasks: [TaskRecord]) {
        rows = PoolReducer.trackedTasks(tasks)
        ordered = true
    }

    // A refresh gets a new revision. Never carry a replay's last edit across
    // the boundary between the temporary list and the displayed one.
    mutating func replace(with source: Self) {
        rows = source.rows
        ordered = source.ordered
    }

    mutating func remove(at index: Int) {
        let wasOrdered = ordered
        rows.remove(at: index)
        ordered = wasOrdered
    }

    mutating func update(_ task: TaskRecord, replacing index: Int?) {
        let wasOrdered = ordered
        let before = revision
        let sameRow = wasOrdered && index.map {
            SessionIdentity.same(rows[$0].id, task.id) && SessionIdentity.same(rows[$0].hostId, task.hostId)
        } == true
        // spec[impl session.grid.scale]
        // Replaying an identical event preserves the ordered list. A direct
        // write invalidates order, so even a matching row then needs a sort.
        if sameRow, let index, rows[index].sameSurfaceRecord(as: task) { return }
        let destination = Self.update(&rows, replacing: index, with: task, ordered: wasOrdered)
        ordered = true
        if sameRow, let destination { replacement = (before, destination) }
    }

    private static func update(_ rows: inout [TaskRecord], replacing index: Int?, with task: TaskRecord, ordered: Bool) -> Int? {
        let limit = PoolState.maxTrackedTasks
        guard ordered else {
            if let index { rows[index] = task } else { rows.append(task) }
            rows.sort(by: PoolReducer.precedes)
            if rows.count > limit { rows.removeLast(rows.count - limit) }
            return nil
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
            return low
        }
        if let index {
            rows.remove(at: index)
        } else if rows.count == limit {
            if low == limit { return nil }
            rows.removeLast()
        }
        rows.insert(task, at: low)
        return low
    }

    // spec[impl session.grid.scale]
    // Badge and reminder updates need requests across all hosts, without
    // project labels or the other sections. Leave unknown states and tied
    // timestamps to the presenter. An empty list also clears its caches.
    var unambiguousRequests: [TaskRecord]? {
        guard !rows.isEmpty else { return nil }
        var waiting: [TaskRecord] = []
        for row in rows where row.attention != nil {
            if case .unknown = row.state { return nil }
            if row.needsYou { waiting.append(row) }
        }
        guard waiting.count > 1 else { return waiting }
        waiting.sort(by: TaskPresentation.waitedLonger)
        for i in waiting.indices.dropFirst() where waiting[i - 1].attention?.sinceSecs == waiting[i].attention?.sinceSecs {
            return nil
        }
        return waiting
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
    /// The tracked list and a second set of manager cards can share a document.
    /// This bounds retained layout work independently of the host event limit.
    package static let retainedRowLimit = 2 * PoolState.maxTrackedTasks

    /// spec[impl session.grid.stable-order]
    /// The base grid combines all three open buckets before applying marks and subject order.
    /// Latest is a separate projection. The caller must have the same marks and host
    /// and an unfiltered grid. The menu and search keep the presenter's own ordering.
    package func refreshingActivity(_ tasks: [TaskRecord], lookup: SessionMarks.Lookup,
                                    groupsBySubject: Bool, showingArchive: Bool) -> SessionGridLayout? {
        guard !tasks.isEmpty, tasks.count <= Self.retainedRowLimit,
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
    #if canImport(VaporCoreBindings)
    private struct Live {
        let base: UInt64
        let rows: [TaskRecord]
        let indices: [String: Int]
        let hosts: Set<Data?>
    }
    private var live: Live?

    func contains(_ id: String) -> Bool { live?.indices[id] != nil }

    enum Request {
        case update(base: UInt64?, rows: [SurfaceSessionInput])
        case filter(base: UInt64)

        func project(_ core: SurfaceCore, query: String, width: Float) throws -> SurfaceSessionList {
            switch self {
            case .update(let base, let rows):
                return try core.projectSessions(baseRevision: base, rows: rows, query: query, width: width)
            case .filter(let base):
                return try core.filterSessions(baseRevision: base, query: query, width: width)
            }
        }
    }

    // spec[impl ui.app.shared-contracts]
    // Use the reducer's final membership, including eviction at the tracking
    // limit. Events that the reducer refused never reach the Rust presenter.
    mutating func compactGroups(
        _ tasks: [TaskRecord], query: String, width: Float, revision: SessionListRevision?,
        project: (Request) throws -> SurfaceSessionList
    ) -> TaskGroups? {
        guard tasks.count <= PoolState.maxTrackedTasks, query.utf8.count <= 4096 else { return nil }
        let slot = Slot(viewport: .resolve(widthPoints: Double(width)), filtered: !query.isEmpty)
        let retained = revision != nil && revision == self.revision ? live : nil
        if retained != nil, let hit = entries[slot],
           hit.width == width, hit.query.utf8.elementsEqual(query.utf8) {
            return TaskPresentation.rehomeLanding(hit.order.groups(tasks))
        }
        guard let indices = retained?.indices ?? sessionPositions(tasks) else { return nil }
        let hosts = retained?.hosts ?? Set(tasks.map { $0.hostId.map { Data($0.utf8) } })
        let prior = live?.hosts == hosts ? live : nil
        let encoder = JSONEncoder()
        func inputs(_ previous: Live?) throws -> [SurfaceSessionInput] {
            try tasks.map { row in
                let key = SurfaceSessionKey(hostId: row.hostId, id: row.id)
                if let previous, let i = previous.indices[row.hostIdentity],
                   row.sameSurfaceRecord(as: previous.rows[i]) {
                    return SurfaceSessionInput(key: key, recordJson: nil)
                }
                let data = try encoder.encode(row)
                return SurfaceSessionInput(key: key, recordJson: String(decoding: data, as: UTF8.self))
            }
        }

        let request: Request
        if let retained {
            request = .filter(base: retained.base)
        } else {
            guard let rows = try? inputs(prior) else { return nil }
            if let prior, prior.indices == indices, !rows.contains(where: { $0.recordJson != nil }) {
                if let hit = entries[slot], hit.width == width, hit.query.utf8.elementsEqual(query.utf8) {
                    self.revision = revision
                    return TaskPresentation.rehomeLanding(hit.order.groups(tasks))
                }
                request = .filter(base: prior.base)
            } else {
                request = .update(base: prior?.base, rows: rows)
            }
        }
        let view: SurfaceSessionList
        do {
            view = try project(request)
        } catch {
            // Another SDK write or an interrupted refresh can invalidate the
            // base. Retry once from the full list accepted by the reducer.
            guard prior != nil, let reset = try? project(.update(base: nil, rows: inputs(nil))) else { return nil }
            view = reset
        }
        var seen = Array(repeating: false, count: tasks.count)
        var order = SessionProjection.Order()
        for row in view.rows {
            let id = SessionIdentity.key(host: row.key.hostId, id: row.key.id)
            guard let i = indices[id], !seen[i] else { return nil }
            seen[i] = true
            switch row.bucket {
            case .needsYou: order.needsYou.append(i)
            case .working: order.working.append(i)
            case .ready: order.ready.append(i)
            case .recent: order.done.append(i)
            }
            let name = tasks[i].project
            if !name.isEmpty, !row.projectLabel.isEmpty { order.projectLabels[name] = row.projectLabel }
        }
        guard !query.isEmpty || view.rows.count == tasks.count else { return nil }
        if case .update = request { entries.removeAll(keepingCapacity: true) }
        // A full-list fallback may have retained prompts from a different list.
        input = nil
        self.revision = revision
        live = Live(base: view.revision, rows: tasks, indices: indices, hosts: hosts)
        entries[slot] = Entry(width: width, query: query, order: order)
        return TaskPresentation.rehomeLanding(order.groups(tasks))
    }
    #endif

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
