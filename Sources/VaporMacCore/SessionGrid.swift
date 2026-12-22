// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// The session grid in the main window: where each cell sits, how a drag or a key moves it,
// and which colour each project's chip takes. Everything here is pure, so the rules run in
// the Linux tests; the app holds the marks in `SessionMarksFile` and draws the cells.

// MARK: - Fractional keys

/// Order keys that sort as plain byte strings and always leave room between two of them,
/// so a move writes only the moved session (fractional indexing). Digits are base 62 in
/// ASCII order, and a key never ends in `0`, which is what keeps a gap below every key.
public enum FractionalKey {
    static let digits: [UInt8] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let zero = digits[0]
    private static let index: [UInt8: Int] = Dictionary(uniqueKeysWithValues: digits.enumerated().map { ($1, $0) })

    /// True for a key this type could have made.
    public static func isValid(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard let last = bytes.last, last != zero, bytes.count <= 256 else { return false }
        return bytes.allSatisfy { index[$0] != nil }
    }

    /// Byte order, the order every device sorts keys in.
    public static func precedes(_ a: String, _ b: String) -> Bool {
        a.utf8.lexicographicallyPrecedes(b.utf8)
    }

    /// A key after `a` and before `b`. `nil` is an open end. When `b` does not sort after
    /// `a` (two devices wrote the same key), `b` is ignored and the key goes after `a`.
    public static func between(_ a: String?, _ b: String?) -> String {
        let lower = a.map { Array($0.utf8) } ?? []
        var upper = b.map { Array($0.utf8) }
        if let u = upper, !lower.lexicographicallyPrecedes(u) { upper = nil }
        return String(decoding: midpoint(lower, upper), as: UTF8.self)
    }

    /// `count` keys in ascending order between `a` and `b`, kept short by bisecting.
    public static func spread(_ count: Int, after a: String?, before b: String?) -> [String] {
        guard count > 0 else { return [] }
        let mid = between(a, b)
        let left = (count - 1) / 2
        return spread(left, after: a, before: mid) + [mid] + spread(count - 1 - left, after: mid, before: b)
    }

    private static func midpoint(_ a: [UInt8], _ b: [UInt8]?) -> [UInt8] {
        if let b {
            var n = 0
            while n < b.count, (n < a.count ? a[n] : zero) == b[n] { n += 1 }
            if n > 0 {
                return Array(b[..<n]) + midpoint(Array(a.dropFirst(n)), Array(b.dropFirst(n)))
            }
        }
        let digitA = a.first.flatMap { index[$0] } ?? 0
        let digitB = b.flatMap { $0.first.flatMap { index[$0] } } ?? digits.count
        if digitB - digitA > 1 {
            return [digits[(digitA + digitB + 1) / 2]]
        }
        if let b, b.count > 1 {
            return [b[0]]
        }
        return [digits[digitA]] + midpoint(Array(a.dropFirst()), nil)
    }
}

// MARK: - Marks

/// Keep older marks readable and round-trip the saved name without displaying it.
private struct LegacyTitle: Codable, Equatable, Sendable {
    let text: String
    let setAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case text
        case setAtMs = "set_at_ms"
    }
}

/// A cell's pin, position, and archive state, keyed by session identity.
public struct SessionMark: Codable, Equatable, Sendable {
    public var taskId: String
    public var hostId: String?
    public var sessionId: String?
    public var pinned: Bool
    public var gridKey: String?
    /// Fractional indexing sometimes gives an untouched neighbor a key.
    /// Only that exact key is automatic. Older keys and subsequent edits by
    /// another client are positions the person chose.
    private var automaticKey: String?
    public var hasManualPosition: Bool { gridKey != nil && gridKey != automaticKey }

    package mutating func place(at key: String?, automatic: Bool) {
        gridKey = key
        automaticKey = automatic ? key : nil
    }

    public var archivedAtMs: Int64?
    private let legacyTitle: LegacyTitle?
    public var updatedAtMs: Int64

    public init(taskId: String, hostId: String? = nil, sessionId: String? = nil, pinned: Bool = false,
                gridKey: String? = nil, archivedAtMs: Int64? = nil, updatedAtMs: Int64 = 0) {
        self.taskId = taskId
        self.hostId = hostId
        self.sessionId = sessionId
        self.pinned = pinned
        self.gridKey = gridKey
        self.archivedAtMs = archivedAtMs
        self.legacyTitle = nil
        self.updatedAtMs = updatedAtMs
    }

    enum CodingKeys: String, CodingKey {
        case taskId = "task_id"
        case hostId = "host_id"
        case sessionId = "session_id"
        case pinned
        case gridKey = "grid_key"
        case automaticKey = "automatic_grid_key"
        case archivedAtMs = "archived_at_ms"
        case legacyTitle = "title"
        case updatedAtMs = "updated_at_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try c.decode(String.self, forKey: .taskId)
        hostId = try c.decodeIfPresent(String.self, forKey: .hostId)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        // A key this app could not have written is dropped rather than trusted to sort.
        gridKey = try c.decodeIfPresent(String.self, forKey: .gridKey).flatMap { FractionalKey.isValid($0) ? $0 : nil }
        if let key = try? c.decode(String.self, forKey: .automaticKey), gridKey == key { automaticKey = key }
        archivedAtMs = try c.decodeIfPresent(Int64.self, forKey: .archivedAtMs)
        legacyTitle = try c.decodeIfPresent(LegacyTitle.self, forKey: .legacyTitle)
            .flatMap { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
    }

    public var isEmpty: Bool {
        !pinned && gridKey == nil && archivedAtMs == nil && legacyTitle == nil
    }
}

/// A project's chip colour: one of the palette's slots, kept once assigned.
public struct ProjectColour: Codable, Equatable, Sendable {
    public enum ChosenBy: String, Codable, Sendable { case auto, person }

    public var slot: Int
    public var chosenBy: ChosenBy
    public var firstSeenAtMs: Int64
    /// When a session of this project last changed, to the day. Device-local: it decides
    /// which slots are free.
    public var lastActiveAtMs: Int64

    public init(slot: Int, chosenBy: ChosenBy = .auto, firstSeenAtMs: Int64, lastActiveAtMs: Int64) {
        self.slot = slot
        self.chosenBy = chosenBy
        self.firstSeenAtMs = firstSeenAtMs
        self.lastActiveAtMs = lastActiveAtMs
    }

    enum CodingKeys: String, CodingKey {
        case slot
        case chosenBy = "chosen_by"
        case firstSeenAtMs = "first_seen_at_ms"
        case lastActiveAtMs = "last_active_at_ms"
    }
}

/// Everything the grid keeps on this Mac, as one versioned document.
public struct SessionMarks: Codable, Equatable, Sendable {
    /// Raise this with any new field: decoding drops fields it does not know, so an app
    /// that reads version 1 would lose a newer field on its next save. A file with another
    /// version is set aside, never rewritten.
    public static let currentVersion = 1

    public var version: Int
    /// Keyed by the session's host-qualified id (`TaskRecord.hostIdentity`).
    public var sessions: [String: SessionMark]
    /// Keyed by project name.
    public var projectColours: [String: ProjectColour]

    /// This Mac's host id when known. Not stored: the app sets it from the local daemon,
    /// and every lookup and new mark uses it (see `storedKey`).
    public var localHostId: String?

    public init(sessions: [String: SessionMark] = [:], projectColours: [String: ProjectColour] = [:], localHostId: String? = nil) {
        self.localHostId = localHostId
        self.version = Self.currentVersion
        self.sessions = sessions
        self.projectColours = projectColours
    }

    enum CodingKeys: String, CodingKey {
        case version
        case sessions
        case projectColours = "project_colours"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        let stored = try c.decodeIfPresent([String: SessionMark].self, forKey: .sessions) ?? [:]
        sessions = [:]
        // Older keys cannot be split unambiguously. Rebuild from the stored
        // fields, keeping local marks bare even if they record this Mac.
        for (key, mark) in stored {
            let current: String
            if SessionIdentity.same(key, mark.taskId) {
                current = SessionIdentity.component(mark.taskId)
            } else if let host = mark.hostId, SessionIdentity.same(key, "\(host):\(mark.taskId)") {
                current = SessionIdentity.key(host: host, id: mark.taskId)
            } else {
                current = key
            }
            guard sessions.updateValue(mark, forKey: current) == nil else { throw CocoaError(.fileReadCorruptFile) }
        }
        let colours = try c.decodeIfPresent([String: ProjectColour].self, forKey: .projectColours) ?? [:]
        projectColours = colours.filter { ProjectPalette.slots.contains($0.value.slot) }
    }

    public func mark(_ subject: String) -> SessionMark? { sessions[subject] }

    /// Where `task`'s mark is stored. The same session can arrive as `host:id` over a relay
    /// and as a bare `id` from the local daemon; a mark written under one still applies
    /// under the other. Session ids are unique only on one Mac, so a mark never crosses to
    /// another Mac's session: `localHostId` is this Mac's host, which a bare id belongs to.
    public func storedKey(for task: TaskRecord) -> String? {
        let direct = task.hostIdentity
        if let mark = sessions[direct], Self.sameSession(mark, task, localHostId: localHostId) { return direct }
        var best: String?
        for (key, mark) in sessions where Self.sameSession(mark, task, localHostId: localHostId) {
            if best.map({ key < $0 }) ?? true { best = key }
        }
        return best
    }

    static func sameSession(_ mark: SessionMark, _ task: TaskRecord, localHostId: String?) -> Bool {
        guard SessionIdentity.same(mark.taskId, task.id) else { return false }
        switch (mark.hostId, task.hostId) {
        case (nil, nil): return true
        // A mark written before this Mac's host was known belongs to this Mac.
        case (nil, let host?): return SessionIdentity.same(host, localHostId)
        // A bare id from the local daemon is this Mac's session; when this Mac's host is
        // not known yet, the relay's mark is taken as this Mac's.
        case (let host?, nil): return localHostId == nil || SessionIdentity.same(localHostId, host)
        case let (a?, b?): return SessionIdentity.same(a, b)
        }
    }

    public func mark(for task: TaskRecord) -> SessionMark? {
        storedKey(for: task).flatMap { sessions[$0] }
    }


    public func isArchived(_ task: TaskRecord) -> Bool { mark(for: task)?.archivedAtMs != nil }

    public func isPinned(_ task: TaskRecord) -> Bool { mark(for: task)?.pinned == true }

    /// Changes one session's mark, creating it on first use and dropping it when nothing
    /// is left in it. A mark found under the session's other id stays where it is. A new
    /// mark for a bare id records `localHostId`, so it cannot later match another Mac's
    /// session with the same id.
    public mutating func update(_ task: TaskRecord, nowMs: Int64, _ change: (inout SessionMark) -> Void) {
        let key: String
        if let stored = storedKey(for: task) {
            key = stored
        } else if task.hostId == nil, let localHostId, sessions[task.hostIdentity] != nil {
            // The bare key belongs to a previous local daemon. Keep its mark intact.
            key = SessionIdentity.key(host: localHostId, id: task.id)
        } else {
            key = task.hostIdentity
        }
        var mark = sessions[key]
            ?? SessionMark(taskId: task.id, hostId: task.hostId ?? localHostId, sessionId: task.sessionId)
        change(&mark)
        mark.updatedAtMs = nowMs
        if mark.sessionId == nil { mark.sessionId = task.sessionId }
        if mark.hostId == nil { mark.hostId = task.hostId ?? localHostId }
        sessions[key] = mark.isEmpty ? nil : mark
    }

    /// Every lookup for a grid at once: one index by session id, built when the marks
    /// change, so a cell's reads never scan the stored marks.
    public struct Lookup: Sendable {
        // Copies share one set of marks and one exact local host.
        package let revision = UUID()
        private let marks: SessionMarks
        private let localHostId: String?
        // The indices always address this immutable snapshot, even after
        // a later edit changes the caller's copy of the marks.
        private typealias MarkIndex = Dictionary<String, SessionMark>.Index
        private let byTaskId: [String: [MarkIndex]]

        public init(_ marks: SessionMarks) {
            self.marks = marks
            self.localHostId = marks.localHostId
            byTaskId = Dictionary(grouping: marks.sessions.indices, by: { marks.sessions[$0].value.taskId })
                .mapValues { group in
                    guard group.count > 1 else { return group }
                    return group.sorted { marks.sessions[$0].key < marks.sessions[$1].key }
                }
        }

        public func mark(for task: TaskRecord) -> SessionMark? {
            guard let indices = byTaskId[task.id] else { return nil }
            // Only a choice between marks needs the exact storage key.
            // A lone candidate still has to match the task and its Mac.
            if indices.count > 1, let direct = marks.sessions[task.hostIdentity],
               SessionMarks.sameSession(direct, task, localHostId: localHostId) { return direct }
            for index in indices {
                let mark = marks.sessions[index].value
                if SessionMarks.sameSession(mark, task, localHostId: localHostId) { return mark }
            }
            return nil
        }

        public func isArchived(_ task: TaskRecord) -> Bool { mark(for: task)?.archivedAtMs != nil }
        public func isPinned(_ task: TaskRecord) -> Bool { mark(for: task)?.pinned == true }
    }
}

// MARK: - Layout

/// A section of the grid. Missions arrive in a later change.
public enum GridSection: String, CaseIterable, Sendable {
    case pinned
    case sessions
    case recent
    case archived

    public var title: String {
        switch self {
        case .pinned: return "Pinned"
        case .sessions: return "Sessions"
        case .recent: return "Recent"
        case .archived: return "Archived"
        }
    }

    /// Where a person may drag cells to set their order.
    public var isOrderedByPerson: Bool { self == .pinned || self == .sessions }
}

/// How finished sessions are grouped under Recent.
public enum RecentDay: String, Sendable {
    case today
    case yesterday
    case earlier

    public var title: String {
        switch self {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .earlier: return "Earlier"
        }
    }

    public static func of(_ secs: UInt64, startOfTodaySecs: UInt64) -> RecentDay {
        if secs >= startOfTodaySecs { return .today }
        if secs + 86_400 >= startOfTodaySecs { return .yesterday }
        return .earlier
    }
}

public struct SessionGridLayout: Equatable, Sendable {
    public var pinned: [TaskRecord] = []
    public var sessions: [TaskRecord] = []
    public var recent: [TaskRecord] = []
    public var archived: [TaskRecord] = []
    /// Pinned cells whose native session ended: Unpin returns them to Recent.
    public var pinnedEnded: Set<String> = []

    public init(pinned: [TaskRecord] = [], sessions: [TaskRecord] = [], recent: [TaskRecord] = [], archived: [TaskRecord] = [],
                pinnedEnded: Set<String> = []) {
        self.pinned = pinned
        self.sessions = sessions
        self.recent = recent
        self.archived = archived
        self.pinnedEnded = pinnedEnded
    }

    public func tasks(in section: GridSection) -> [TaskRecord] {
        switch section {
        case .pinned: return pinned
        case .sessions: return sessions
        case .recent: return recent
        case .archived: return archived
        }
    }

    public func section(of subject: String) -> GridSection? {
        GridSection.allCases.first { tasks(in: $0).contains { $0.hostIdentity == subject } }
    }

    public var isEmpty: Bool { pinned.isEmpty && sessions.isEmpty && recent.isEmpty && archived.isEmpty }
}

/// A change to the grid's order: the keys to write, and whether the moved cell's pin or
/// key changes. The marks store applies it; a later import sends the same thing to the
/// daemon's marks commands.
public struct GridChange: Equatable, Sendable {
    public var subject: String
    /// New order keys by subject.
    public var keys: [String: String]
    /// The subject's key is removed, so it sorts with the cells never moved.
    public var clearsKey: Bool
    /// The subject's new pin, when it changes.
    public var pinned: Bool?

    public init(subject: String, keys: [String: String], clearsKey: Bool = false, pinned: Bool? = nil) {
        self.subject = subject
        self.keys = keys
        self.clearsKey = clearsKey
        self.pinned = pinned
    }
}

public enum SessionGrid {
    /// Finished sessions shown before "Show more", and how many each press adds.
    public static let recentPage = 24

    /// Keys can move ahead of the scroll view's next layout. Reveal whole
    /// pages through the destination without shrinking an already open list.
    public static func pageLimit(for id: String, in rows: [TaskRecord], shown: Int) -> Int {
        guard shown < rows.count,
              let index = rows.dropFirst(shown).firstIndex(where: { $0.hostIdentity == id }) else { return shown }
        return (index / recentPage + 1) * recentPage
    }

    /// spec[impl session.grid.pin] spec[impl session.archive.list]
    /// Places every session. `open` are sessions whose native session is open (needs
    /// you, working, ready, launching) and `ended` those that ended, as the session list
    /// groups them. A change of state never moves a cell within its section; a session
    /// moves from Sessions to Recent once, when it ends.
    public static func arrange(open: [TaskRecord], ended: [TaskRecord], marks: SessionMarks, archived: Bool) -> SessionGridLayout {
        arrange(open: open, ended: ended, lookup: SessionMarks.Lookup(marks), archived: archived)
    }

    /// The same, reading an index the caller already holds (the app keeps one per change of marks).
    public static func arrange(open: [TaskRecord], ended: [TaskRecord], lookup: SessionMarks.Lookup, archived: Bool) -> SessionGridLayout {
        if archived {
            // Resolve each mark once. Sort small keys instead of looking up
            // both tasks and moving full records on every comparison.
            let tasks = open + ended
            var rows: [(index: Int, time: Int64, id: String)] = []
            for i in tasks.indices {
                guard let time = lookup.mark(for: tasks[i])?.archivedAtMs else { continue }
                rows.append((i, time, tasks[i].hostIdentity))
            }
            rows.sort { a, b in
                a.time != b.time ? a.time > b.time : a.id < b.id
            }
            return SessionGridLayout(archived: rows.map { tasks[$0.index] })
        }
        // Each cell's mark is read once.
        var pinned: [TaskRecord] = [], sessions: [TaskRecord] = [], recent: [TaskRecord] = []
        var pinnedEnded = Set<String>()
        for (tasks, isOpen) in [(open, true), (ended, false)] {
            for task in tasks {
                let mark = lookup.mark(for: task)
                guard mark?.archivedAtMs == nil else { continue }
                if mark?.pinned == true {
                    pinned.append(task)
                    if !isOpen { pinnedEnded.insert(task.hostIdentity) }
                } else if isOpen {
                    sessions.append(task)
                } else {
                    recent.append(task)
                }
            }
        }
        recent.sort {
            $0.updatedAtSecs != $1.updatedAtSecs ? $0.updatedAtSecs > $1.updatedAtSecs : $0.hostIdentity < $1.hostIdentity
        }
        return SessionGridLayout(pinned: personOrder(pinned, lookup: lookup), sessions: personOrder(sessions, lookup: lookup),
                                 recent: recent, pinnedEnded: pinnedEnded)
    }

    /// spec[impl session.grid.stable-order]
    /// Cells the person has not moved come first, newest started first, so a new session
    /// enters at the start. Moved cells follow by key; equal keys from two devices fall
    /// back to the id, so every device draws the same order.
    public static func personOrder(_ tasks: [TaskRecord], marks: SessionMarks) -> [TaskRecord] {
        personOrder(tasks, lookup: SessionMarks.Lookup(marks))
    }

    static func personOrder(_ tasks: [TaskRecord], lookup: SessionMarks.Lookup) -> [TaskRecord] {
        // Sorts small rows, read once per cell, rather than the records themselves.
        let rows = tasks.indices.map { i in
            (index: i, key: lookup.mark(for: tasks[i])?.gridKey, created: tasks[i].createdAtSecs, id: tasks[i].hostIdentity)
        }
        return rows.sorted { a, b in
            switch (a.key, b.key) {
            case (nil, nil): return a.created != b.created ? a.created > b.created : a.id < b.id
            case (nil, _): return true
            case (_, nil): return false
            case let (ka?, kb?): return ka != kb ? FractionalKey.precedes(ka, kb) : a.id < b.id
            }
        }.map { tasks[$0.index] }
    }

    /// The order keyboard selection walks: every cell drawn, section by section. Recent,
    /// and the archive, draw `recentShown` cells (pages of `recentPage`).
    public static func drawnOrder(_ layout: SessionGridLayout, archived: Bool, recentShown: Int) -> [TaskRecord] {
        archived ? Array(layout.archived.prefix(recentShown)) : layout.pinned + layout.sessions + Array(layout.recent.prefix(recentShown))
    }

    /// The same order by row key, as the grid draws it: queued and failed prompts
    /// (`pending`, row ids) lead the Sessions section, and a session drawn as its failed
    /// prompt (`hidden`, `hostIdentity`) has no cell of its own. Arrow keys walk this, so
    /// a move lands on the cell the eye expects.
    public static func walkOrder(_ layout: SessionGridLayout, archived: Bool, recentShown: Int,
                                 pending: [String], hidden: Set<String>) -> [String] {
        func cells(_ tasks: [TaskRecord]) -> [String] {
            tasks.map(\.hostIdentity).filter { !hidden.contains($0) }
        }
        if archived { return cells(Array(layout.archived.prefix(recentShown))) }
        return cells(layout.pinned) + pending + cells(layout.sessions) + cells(Array(layout.recent.prefix(recentShown)))
    }

    /// The keys to write so that `subject` sits at `index` of `order` (the section's
    /// cells in drawn order, the moved one included or arriving from another section).
    /// Only the moved cell gets a new key, except that cells never moved before receive
    /// keys once, in the order they are drawn, so the new place has neighbours to sit
    /// between. Returns the changed keys by subject.
    public static func keysForMove(subject: String, to index: Int, order: [String], keys: [String: String]) -> [String: String] {
        let rest = order.filter { $0 != subject }
        let target = min(max(index, 0), rest.count)
        var changed: [String: String] = [:]
        var current = keys
        // Cells never moved are drawn first; they receive keys below the first moved one.
        let unkeyedCount = rest.prefix { current[$0] == nil }.count
        let tail = rest.dropFirst(unkeyedCount).map { current[$0] }
        let tailKeys = tail.compactMap { $0 }
        if tailKeys.count == tail.count, strictlyAscending(tailKeys) {
            let fresh = FractionalKey.spread(unkeyedCount, after: nil, before: tailKeys.first)
            for (s, k) in zip(rest.prefix(unkeyedCount), fresh) { current[s] = k; changed[s] = k }
        } else {
            // Equal or out-of-order keys (two devices moved at once): key the section
            // again in the order it is drawn.
            let fresh = FractionalKey.spread(rest.count, after: nil, before: nil)
            for (s, k) in zip(rest, fresh) where current[s] != k { current[s] = k; changed[s] = k }
        }
        let before = target > 0 ? current[rest[target - 1]] : nil
        let after = target < rest.count ? current[rest[target]] : nil
        changed[subject] = FractionalKey.between(before, after)
        return changed
    }

    // MARK: Arranging

    /// Also match all the query words against the current local chapter title.
    public static func filter(
        _ tasks: [TaskRecord], query: String, matched: Set<String>, chapterTitle: (TaskRecord) -> String?
    ) -> [TaskRecord] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return tasks }
        return tasks.filter { task in
            if matched.contains(task.hostIdentity) { return true }
            guard let title = chapterTitle(task)?.lowercased() else { return false }
            return words.allSatisfy { title.contains($0) }
        }
    }

    /// Moves `subject` to `index` of `section`. Only Pinned and Sessions take a person's
    /// order; a cell enters Pinned from any live section (which pins it) and otherwise
    /// moves only within its own section. Returns nil for a move the grid refuses.
    public static func move(_ subject: String, to section: GridSection, index: Int,
                            layout: SessionGridLayout, marks: SessionMarks) -> GridChange? {
        guard section.isOrderedByPerson, let from = layout.section(of: subject), from != .archived,
              from == section || section == .pinned else { return nil }
        let lookup = SessionMarks.Lookup(marks)
        let cells = layout.tasks(in: section)
        var keys: [String: String] = [:]
        for task in cells + layout.tasks(in: from).filter({ $0.hostIdentity == subject }) {
            if let key = lookup.mark(for: task)?.gridKey { keys[task.hostIdentity] = key }
        }
        // spec[impl session.marks.order-converges+2]
        // Keep the chosen slots, including the dragged cell's starting slot.
        // Fill the others in deterministic key/start order so neither chapter
        // similarity nor the latest activity is written to the marks file.
        var order = cells.map(\.hostIdentity)
        if section == .sessions {
            let free = cells.indices.filter {
                order[$0] != subject && lookup.mark(for: cells[$0])?.hasManualPosition != true
            }
            let stable = personOrder(free.map { cells[$0] }, lookup: lookup)
            for (index, row) in zip(free, stable) { order[index] = row.hostIdentity }
        }
        let changed = keysForMove(subject: subject, to: index, order: order, keys: keys)
        return GridChange(subject: subject, keys: changed, pinned: from != .pinned && section == .pinned ? true : nil)
    }

    /// spec[impl session.grid.reorder-keyboard]
    /// Moves `subject` `delta` places within its section; a row is `columns` places.
    public static func step(_ subject: String, by delta: Int, layout: SessionGridLayout, marks: SessionMarks) -> GridChange? {
        guard let section = layout.section(of: subject), section.isOrderedByPerson else { return nil }
        let cells = layout.tasks(in: section)
        guard let index = cells.firstIndex(where: { $0.hostIdentity == subject }) else { return nil }
        let target = min(max(index + delta, 0), cells.count - 1)
        guard target != index else { return nil }
        return move(subject, to: section, index: target, layout: layout, marks: marks)
    }

    public static func canStep(_ subject: String, by delta: Int, layout: SessionGridLayout) -> Bool {
        guard let section = layout.section(of: subject), section.isOrderedByPerson,
              let index = layout.tasks(in: section).firstIndex(where: { $0.hostIdentity == subject }) else { return false }
        return delta < 0 ? index > 0 : index < layout.tasks(in: section).count - 1
    }

    /// spec[impl session.grid.reorder]
    /// A cell dropped on `target` takes its place: it lands before the target, or after
    /// it when the cell came from earlier in the same section.
    public static func drop(_ subject: String, on target: String, layout: SessionGridLayout, marks: SessionMarks) -> GridChange? {
        guard subject != target, let section = layout.section(of: target) else { return nil }
        let cells = layout.tasks(in: section).map(\.hostIdentity)
        let rest = cells.filter { $0 != subject }
        guard let at = rest.firstIndex(of: target) else { return nil }
        let after = cells.firstIndex(of: subject).map { $0 <= at } ?? false
        return move(subject, to: section, index: after ? at + 1 : at, layout: layout, marks: marks)
    }

    /// Pin puts the cell at the end of Pinned.
    public static func pin(_ subject: String, layout: SessionGridLayout, marks: SessionMarks) -> GridChange? {
        guard layout.section(of: subject) != .pinned else { return nil }
        return move(subject, to: .pinned, index: layout.pinned.count, layout: layout, marks: marks)
    }

    /// Unpin returns an open session to the end of Sessions, and a finished one to its
    /// day in Recent (which orders by time, so its key is dropped).
    public static func unpin(_ subject: String, layout: SessionGridLayout, marks: SessionMarks) -> GridChange? {
        guard layout.section(of: subject) == .pinned else { return nil }
        if layout.pinnedEnded.contains(subject) {
            return GridChange(subject: subject, keys: [:], clearsKey: true, pinned: false)
        }
        let lookup = SessionMarks.Lookup(marks)
        // The unplaced prefix always sorts ahead of any key. Returning one pin to
        // the end must not save an inferred position for every other session.
        let last = layout.sessions.reversed().lazy.compactMap { lookup.mark(for: $0)?.gridKey }.first
        return GridChange(subject: subject, keys: [subject: FractionalKey.between(last, nil)], pinned: false)
    }

    private static func strictlyAscending(_ keys: [String]) -> Bool {
        zip(keys, keys.dropFirst()).allSatisfy { FractionalKey.precedes($0, $1) }
    }
}

// MARK: - Project colours

/// spec[impl ui.chip.project-colour] spec[impl ui.chip.first-seen-order]
/// Eight chip colours, most distinct first. Slots are 1 to 8; the app maps them to its
/// dark and light steps.
public enum ProjectPalette {
    public static let slots = 1...8
    /// A slot whose project changed within this window is held.
    public static let activeWindowMs: Int64 = 30 * 86_400_000
    /// Last-active stamps are stored to the day, so routine updates do not rewrite the file.
    public static let activityStepMs: Int64 = 86_400_000

    /// One project as the app sees it now.
    public struct Sighting: Equatable, Sendable {
        public let project: String
        public let firstSeenAtMs: Int64
        public let lastActiveAtMs: Int64

        public init(project: String, firstSeenAtMs: Int64, lastActiveAtMs: Int64) {
            self.project = project
            self.firstSeenAtMs = firstSeenAtMs
            self.lastActiveAtMs = lastActiveAtMs
        }
    }

    /// What the app knows about each project from its sessions: the earliest start and
    /// the latest change.
    public static func sightings(_ tasks: [TaskRecord]) -> [Sighting] {
        var seen: [String: (Int64, Int64)] = [:]
        let maxSeconds = UInt64(Int64.max / 1000)
        for task in tasks where !task.project.isEmpty {
            let first = Int64(min(task.createdAtSecs, maxSeconds)) * 1000
            let last = Int64(min(max(task.updatedAtSecs, task.createdAtSecs), maxSeconds)) * 1000
            if let (f, l) = seen[task.project] {
                seen[task.project] = (min(f, first), max(l, last))
            } else {
                seen[task.project] = (first, last)
            }
        }
        return seen.map { Sighting(project: $0.key, firstSeenAtMs: $0.value.0, lastActiveAtMs: $0.value.1) }
    }

    /// The slot a newly seen project takes: the lowest not held by a project active in
    /// the last 30 days; when all are held, the one whose holders were least recently
    /// active, then the one with fewer holders, then the lowest.
    public static func freeSlot(_ rows: [String: ProjectColour], nowMs: Int64, excluding: String? = nil) -> Int {
        var newest: [Int: Int64] = [:]
        var holders: [Int: Int] = [:]
        for (project, row) in rows where project != excluding {
            newest[row.slot] = max(newest[row.slot] ?? .min, row.lastActiveAtMs)
            holders[row.slot, default: 0] += 1
        }
        if let free = slots.first(where: { (newest[$0] ?? .min) < nowMs - activeWindowMs }) {
            return free
        }
        // Equally recent slots: the one shared by fewer projects, so a batch of new
        // projects spreads over the palette instead of piling onto one colour.
        return slots.min {
            (newest[$0] ?? .min, holders[$0] ?? 0, $0) < (newest[$1] ?? .min, holders[$1] ?? 0, $1)
        } ?? slots.lowerBound
    }

    /// Gives every project without a colour one, in order of first sighting (then name),
    /// and moves last-active stamps forward a day at a time. Returns true when `rows`
    /// changed. A slot once given never changes here.
    @discardableResult
    public static func assign(_ rows: inout [String: ProjectColour], sightings: [Sighting], nowMs: Int64) -> Bool {
        var changed = false
        for s in sightings {
            guard var row = rows[s.project] else { continue }
            let stamped = s.lastActiveAtMs - s.lastActiveAtMs % activityStepMs
            if stamped > row.lastActiveAtMs {
                row.lastActiveAtMs = stamped
                rows[s.project] = row
                changed = true
            }
        }
        let fresh = sightings.filter { rows[$0.project] == nil }.sorted {
            $0.firstSeenAtMs != $1.firstSeenAtMs ? $0.firstSeenAtMs < $1.firstSeenAtMs : $0.project < $1.project
        }
        for s in fresh {
            // A project seen now counts as active, so the next one takes another slot.
            let active = max(s.lastActiveAtMs - s.lastActiveAtMs % activityStepMs, nowMs - nowMs % activityStepMs)
            rows[s.project] = ProjectColour(slot: freeSlot(rows, nowMs: nowMs), firstSeenAtMs: s.firstSeenAtMs,
                                            lastActiveAtMs: active)
            changed = true
        }
        return changed
    }

    /// After rows from two devices meet: when two automatic rows hold one slot and both
    /// projects were active in the last 30 days, the later-seen one (then the greater
    /// name) moves to a free slot. Every device computes the same result from the same rows.
    @discardableResult
    public static func repair(_ rows: inout [String: ProjectColour], nowMs: Int64) -> [String] {
        var moved: [String] = []
        let recent = { (row: ProjectColour) in row.lastActiveAtMs >= nowMs - activeWindowMs }
        while true {
            let clash = Dictionary(grouping: rows.filter { $0.value.chosenBy == .auto && recent($0.value) }, by: { $0.value.slot })
                .filter { $0.value.count > 1 }
                .sorted { $0.key < $1.key }
                .first
            guard let (_, holders) = clash else { return moved }
            let loser = holders.max {
                ($0.value.firstSeenAtMs, $0.key) < ($1.value.firstSeenAtMs, $1.key)
            }!
            var row = loser.value
            let slot = freeSlot(rows, nowMs: nowMs, excluding: loser.key)
            // With every slot held there is nowhere better: the names tell them apart.
            if slot == row.slot { return moved }
            row.slot = slot
            rows[loser.key] = row
            moved.append(loser.key)
            if moved.count > rows.count { return moved }
        }
    }
}

// MARK: - Densities

/// Cell sizes. Every cell in a density has the same size, so the grid lays out from the
/// count alone and no cell measures its text.
public enum GridDensity: String, CaseIterable, Sendable {
    case list
    case overview
    case tile
    case compact
    case standard
    case large

    public static let gap: Double = 8
    /// Below this width the grid is one column of list rows.
    public static let listBelowWidth: Double = 280
    public var isTile: Bool { self == .tile || self == .overview }

    /// `width` is nil for list rows, which take the column's width.
    public var cellWidth: Double? {
        switch self {
        case .list: return nil
        case .overview: return 84
        case .tile: return 104
        case .compact: return 220
        case .standard: return 280
        case .large: return 360
        }
    }

    public var cellHeight: Double {
        switch self {
        case .list: return 52
        case .overview: return 59
        case .tile: return 82
        case .compact: return 72
        case .standard: return 120
        case .large: return 176
        }
    }

    /// The density drawn in a column of `width` points.
    public func effective(width: Double) -> GridDensity {
        guard let cell = cellWidth, width >= Self.listBelowWidth, width >= cell else { return .list }
        return self
    }

    /// The split pane can be narrower than a large card while the app
    /// window is still wide. Resize the card before falling back to a list.
    package static func largestCard(width: Double) -> GridDensity {
        if large.effective(width: width) == .large { return .large }
        return standard.effective(width: width)
    }

    public func columns(width: Double) -> Int {
        guard let cell = effective(width: width).cellWidth else { return 1 }
        return max(1, Int((width + Self.gap) / (cell + Self.gap)))
    }

    /// spec[impl session.grid.semantic]
    /// Keep a readable report in a small set. One more row is cheaper than
    /// shrinking a handful of cards when a person opens the reader beside them.
    public static func fitting(count: Int, width: Double, height: Double) -> GridDensity {
        guard width >= listBelowWidth else { return .list }
        let height = min(900, max(300, height - 44))
        func fits(_ size: Self) -> Bool {
            let rows = Int((height + gap) / (size.cellHeight + gap))
            return size.effective(width: width) == size && count <= max(1, rows) * size.columns(width: width)
        }
        if count > 0 && count <= 3 && fits(.large) { return .large }
        if count <= 4 || fits(.standard) { return .standard }
        if count <= 12 || fits(.compact) { return .compact }
        return fits(.tile) ? .tile : .overview
    }

    /// Fill the available height before shortening a title. The width limit
    /// keeps small sets from stretching into a row of mostly empty tiles.
    public func fittedColumns(count: Int, width: Double, height: Double) -> Int {
        let limit = columns(width: width)
        guard isTile else { return limit }
        let rows = max(1, Int((max(0, height - 46) + Self.gap) / (cellHeight + Self.gap)))
        let wanted = max(1, (max(0, count) + rows - 1) / rows)
        let maximumWidth: Double = self == .overview ? 120 : 172
        return min(limit, max(wanted, Int((width / maximumWidth).rounded(.up))))
    }

    /// spec[impl session.grid.zoom]
    /// A list is an alternative layout. Zooming out at the smallest tile
    /// must never turn a whole map into a single column.
    public func stepped(_ delta: Int, narrow: Bool = false, archived: Bool = false) -> GridDensity {
        guard delta != 0 else { return self }
        if narrow && archived { return .list }
        let steps: [Self] = narrow ? [.overview, .tile, .list] :
            archived ? [.list, .compact, .standard, .large] : [.overview, .tile, .compact, .standard, .large]
        let index = steps.firstIndex(of: self) ?? (narrow ? 2 : archived ? 1 : 2)
        return steps[min(max(index + delta.signum(), 0), steps.count - 1)]
    }
}


/// A deliberate trailing swipe reveals actions. Leave the leading edge and
/// primarily vertical drags to platform Back and list scrolling.
public enum SessionRowGesture {
    public static func opensActions(startX: Double, horizontal: Double, vertical: Double) -> Bool {
        startX >= 24 && horizontal <= -48 && -horizontal > abs(vertical) * 1.5
    }
}

/// The sheet holds a row identity and resolves its current contents when an action is chosen.
public struct SessionRowMenuTarget: Equatable, Identifiable, Sendable {
    public let id: String
    private let created: UInt64
    private let wrapper: String?
    private let mode: RelayConnectionMode

    public init(_ task: TaskRecord, mode: RelayConnectionMode) {
        id = task.hostIdentity
        created = task.createdAtSecs
        wrapper = task.sessionId.map(SessionIdentity.component)
        self.mode = mode
    }

    public func record(in tasks: [TaskRecord], mode: RelayConnectionMode) -> TaskRecord? {
        guard self.mode == mode else { return nil }
        var match: TaskRecord?
        for task in tasks where task.hostIdentity == id {
            guard match == nil, task.createdAtSecs == created, task.sessionId.map(SessionIdentity.component) == wrapper else { return nil }
            match = task
        }
        return match
    }
}
