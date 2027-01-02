// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation

/// A phone only reads Missions on Macs in its current relay list. Losing the
/// list withdraws the rows immediately, even across a disconnect and reconnect
/// too fast for SwiftUI to draw the intervening state.
// spec[impl mission.grid.section]
@MainActor @Observable
public final class CompanionMissionGrid {
    public struct Key: Hashable, Sendable {
        public let host: String
        public let mission: String
        private let identity: String
        private let grant: UUID

        fileprivate init(_ row: VaporMission, grant: UUID) {
            host = row.host
            mission = row.id
            identity = SessionIdentity.key(host: host, id: mission)
            self.grant = grant
        }
    }

    public enum Cursor: Hashable, Sendable {
        case mission(Key)
        case session(String)
    }

    public struct Row: Identifiable {
        public let id: Key
        public let mission: VaporMission
        public let manager: TaskRecord?
    }

    public struct Projection {
        public let rows: [Row]
        public let sessions: [TaskRecord]

        /// The group title and its running session each have an independent
        /// action. Paused Missions don't need a live session to be selectable.
        public var cursors: [Cursor] {
            rows.flatMap { row in
                var result = [Cursor.mission(row.id)]
                if let task = row.manager { result.append(.session(task.hostIdentity)) }
                return result
            }
        }

        /// Narrow the mission rows without detaching a running session
        /// from its owner. The ranked session groups are filtered separately.
        public func withManagers(_ include: (TaskRecord) -> Bool) -> Projection {
            Projection(rows: rows.filter { $0.manager.map(include) == true }, sessions: sessions)
        }

        /// Managers are displayed in their own rows above the paged list.
        /// Include both groups before choosing names for the list and VoiceOver.
        public func rowContexts(visibleSessions: [TaskRecord]) -> [String: String] {
            SessionBrowser.rowContexts(rows.compactMap(\.manager) + visibleSessions)
        }

        public func owner(of task: TaskRecord) -> Key? {
            rows.first { $0.manager?.hasSameArchiveBinding(as: task) == true }?.id
        }

        /// Only the selected row owns a shortcut. A Mission and the session
        /// listed under it can both take Return, but only the session can open in Rex.
        // spec[impl ui.focus.navigation]
        public func keyboardSelection(_ cursor: Cursor?, in visible: [TaskRecord])
            -> (session: TaskRecord?, mission: Key?, context: MainWindowKeys.Context) {
            let session = visible.first { .session($0.hostIdentity) == cursor }
            let mission = rows.first { .mission($0.id) == cursor }?.id
            return (session, mission, .init(pane: .sessions, hasSelection: session != nil,
                                            hasMissionSelection: mission != nil))
        }
    }

    /// Session actions can outlive their row while a sheet is open. Keep
    /// both the original session binding and its visible Mission owner.
    public struct SessionTarget: Identifiable, Equatable, Sendable {
        public let session: SessionRowMenuTarget
        private let owner: Key?
        public var id: String { session.id }

        public init(_ task: TaskRecord, mode: RelayConnectionMode, owner: Key? = nil) {
            session = SessionRowMenuTarget(task, mode: mode)
            self.owner = owner
        }

        public func record(in tasks: [TaskRecord], mode: RelayConnectionMode, list: Projection) -> TaskRecord? {
            guard let current = session.record(in: tasks, mode: mode), list.owner(of: current) == owner else { return nil }
            return current
        }
    }

    private struct Pages {
        var grant = UUID()
        var missions: [VaporMission] = []
        var cursor: String?
        var depth = 0
    }

    private var selected: String?
    private var visit: UUID?
    private var targets: [String] = []
    private var pages: [String: Pages] = [:]
    private var failures = Set<String>()
    private var nextPage = false
    private var loading: UUID?
    public private(set) var request: UUID?
    public var busy: Bool { loading != nil }
    public var hasMore: Bool { pages.values.contains { $0.cursor != nil } }
    public var failed: Bool { !failures.isEmpty }

    public init() {}

    public func observe(_ state: PoolState, visit: UUID, allowed: Bool) {
        let choices = CompanionMacChoices(state)
        let live = allowed && choices.permitsMissions ? choices.hosts.filter {
            $0.online && (state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, $0.hostId))
        }.map(\.hostId).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) } : []
        guard self.visit != visit || !SessionIdentity.same(selected, state.selectedHostId)
            || !targets.elementsEqual(live, by: SessionIdentity.same) else { return }
        self.visit = visit
        targets = live
        selected = state.selectedHostId
        pages = [:]
        failures = []
        nextPage = false
        loading = nil
        request = live.isEmpty ? nil : UUID()
    }

    public func refresh(more: Bool = false) {
        guard !targets.isEmpty, !more || (!busy && hasMore) else { return }
        nextPage = more
        request = UUID()
    }

    /// The caller owns cancellation. Refreshes replay the pages already read
    /// from the beginning so insertions cannot splice two sets of cursors.
    public typealias Read = @MainActor @Sendable (String, String?) async throws -> MissionPage

    public func load(_ ticket: UUID, read: @escaping Read) async {
        guard request == ticket, !Task.isCancelled else { return }
        let run = UUID()
        loading = run
        defer { if loading == run { loading = nil } }
        let more = nextPage
        nextPage = false
        for start in stride(from: 0, to: targets.count, by: 4) {
            guard loading == run, !Task.isCancelled else { return }
            let batch = targets[start..<min(start + 4, targets.count)]
            await withTaskGroup(of: Void.self) { group in
                for host in batch {
                    group.addTask {
                        await self.fetch(host, more: more, ticket: ticket, run: run, read: read)
                    }
                }
            }
        }
    }

    private func fetch(_ host: String, more: Bool, ticket: UUID, run: UUID, read: Read) async {
        func current() -> Bool { request == ticket && loading == run && !Task.isCancelled }
        guard current() else { return }
        let key = SessionIdentity.component(host)
        let previous = pages[key] ?? Pages()
        if more && previous.cursor == nil { return }
        var result = more ? previous : Pages(grant: previous.grant)
        do {
            repeat {
                let page = try await read(host, result.cursor)
                guard current() else { return }
                try MissionWire.validate(page, host: host, after: result.cursor)
                guard page.nextCursor == nil || page.nextCursor == page.missions.last?.id else {
                    throw VaporClientError.invalidResponse
                }
                result.missions += page.missions
                result.depth += 1
                result.cursor = page.nextCursor
            } while !more && result.depth < previous.depth && result.cursor != nil
            failures.remove(key)
            pages[key] = result
        } catch {
            // A refusal from one Mac cannot leave any of its previous pages
            // accessible, or withdraw a different Mac's matching Mission ID.
            guard current() else { return }
            pages[key] = nil
            failures.insert(key)
        }
    }

    public func contains(_ key: Key) -> Bool {
        guard let page = pages[SessionIdentity.component(key.host)] else { return false }
        return page.missions.contains { $0.status != .ended && Key($0, grant: page.grant) == key }
    }

    public func list(tasks: [TaskRecord], allTasks: [TaskRecord], query: String) -> Projection {
        let records = targets.flatMap { pages[SessionIdentity.component($0)]?.missions ?? [] }
            .filter { $0.status != .ended }
        guard !records.isEmpty else { return Projection(rows: [], sessions: tasks) }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let runs = records.compactMap { mission -> String? in
            guard let id = mission.activeRunId, !id.isEmpty else { return nil }
            return SessionIdentity.key(host: mission.host, id: id)
        }
        // Include filtered Missions and archived sessions in the ambiguity
        // check. An incomplete host can have another claimant on the next page.
        let claims = Dictionary(grouping: runs, by: { $0 })
        let candidates = Dictionary(grouping: allTasks.lazy.filter { claims[$0.hostIdentity] != nil }, by: \.hostIdentity)
        let visible = Set(tasks.map(\.hostIdentity))
        var grouped = Set<String>()
        func manager(_ mission: VaporMission) -> TaskRecord? {
            guard let id = mission.activeRunId, !id.isEmpty, pages[SessionIdentity.component(mission.host)]?.cursor == nil else { return nil }
            let key = SessionIdentity.key(host: mission.host, id: id)
            guard claims[key]?.count == 1, visible.contains(key), let found = candidates[key], found.count == 1,
                  let task = found.first, task.state.isActive, !task.isTerminalSession else { return nil }
            if let facet = task.facets["vapor.mission"] {
                guard SessionIdentity.same(facet["mission_id"]?.stringValue, mission.id),
                      SessionIdentity.same(facet["run_id"]?.stringValue, id) else { return nil }
            }
            grouped.insert(key)
            return task
        }
        let rows = records.compactMap { mission -> Row? in
            guard let page = pages[SessionIdentity.component(mission.host)],
                text.isEmpty || mission.brief.title.localizedCaseInsensitiveContains(text)
                || mission.brief.project.localizedCaseInsensitiveContains(text) else { return nil }
            return Row(id: Key(mission, grant: page.grant), mission: mission, manager: manager(mission))
        }
        return Projection(rows: rows, sessions: grouped.isEmpty ? tasks : tasks.filter { !grouped.contains($0.hostIdentity) })
    }
}
