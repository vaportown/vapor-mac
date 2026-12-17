// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreTransferable
import Foundation
import UniformTypeIdentifiers
import Observation
import VaporMacCore

struct MissionGridKey: Hashable {
    let host: String
    let id: String
    let subject: String

    // Released placements use the readable form. Keep ASCII subjects unchanged
    // and separate hosts Swift would otherwise treat as one dictionary key.
    static func placement(_ raw: String) -> String {
        raw.utf8.allSatisfy { $0 < 128 } ? raw : "mission-utf8/" + Data(raw.utf8).base64EncodedString()
    }

    init(_ mission: VaporMission) {
        host = mission.host
        id = mission.id
        subject = Self.placement("mission/" + mission.id + "@" + mission.host)
    }
}

struct MissionGridDrag: Codable, Transferable {
    let window: UUID
    let subject: String

    // Only this process reads the payload. Derive its type without registering a file type on the Mac.
    static let contentType = UTType(tag: "application/vnd.vapor.mission-grid-placement", tagClass: .mimeType, conformingTo: .data)!

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType).visibility(.ownProcess)
    }
}

extension VaporMission {
    var gridKey: MissionGridKey { MissionGridKey(self) }
}

extension PoolStore {
    var workspaceInterrupted: Bool {
        if case .reconnecting = state.connection { return true }
        return wakeHosts != nil
    }

    var canReadMissions: Bool {
        guard gridPresentation.hasCurrentHosts else { return false }
        if connectionMode.isCloudRelay { return true }
        guard gridPresentation.hosts.count == 1, let host = gridPresentation.uniqueHost(gridPresentation.hosts[0].hostId), host.online else { return false }
        return gridPresentation.selectedHostId == nil || SessionIdentity.same(gridPresentation.selectedHostId, host.hostId)
    }

    /// The first list binds the waiting editor. A replacement Mac ends the visit.
    func bindsFirstMissionHost(after previous: ForumConnection) -> Bool {
        !connectionMode.isCloudRelay && missionVisit.hostId != nil
            && previous == ForumConnection(mode: connectionMode, hostId: nil, visit: workspaceGeneration)
    }

    var missionVisit: ForumConnection {
        let mode = connectionMode
        let local = !mode.isCloudRelay && missionHosts.count == 1 ? missionHosts[0].hostId : nil
        return ForumConnection(mode: mode, hostId: gridPresentation.selectedHostId ?? local,
                               online: !gridPresentation.subscriptionRequired, visit: workspaceGeneration)
    }

    /// Keep the interrupted editor's Mac until the next list confirms or withdraws it.
    var missionHosts: [HostSummary] {
        guard !gridPresentation.subscriptionRequired else { return [] }
        if let wakeHosts, !gridPresentation.hasCurrentHosts { return wakeHosts }
        return connectionMode.isCloudRelay && gridPresentation.hasCurrentHosts ? gridPresentation.currentMacChoices : gridPresentation.hosts
    }
}

/// One account, endpoint and set of reachable hosts. Host activity timestamps do
/// not change the scope or make a new request.
struct MissionGridScope: Hashable {
    let mode: RelayConnectionMode
    let targets: [String?]
    private enum Interruption { case connection, sleepingMac }
    private let interrupted: [Data: Interruption]

    init(mode: RelayConnectionMode, host: String?, hosts: [HostSummary], online: Bool) {
        self.mode = mode
        let choices = PoolState.uniqueMacChoices(hosts)
        var paused: [Data: Interruption] = [:]
        for row in choices where (!online || !row.online) && (host == nil || SessionIdentity.same(host, row.hostId)) {
            paused[Data(row.hostId.utf8)] = row.online ? .connection : .sleepingMac
        }
        interrupted = paused
        guard online else { targets = []; return }
        if mode.isCloudRelay {
            let live = choices.filter(\.online).map(\.hostId)
            targets = host.map { id in live.contains { SessionIdentity.same($0, id) } ? [id] : [] }
                ?? live.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map(Optional.some)
        } else {
            targets = [host]
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.mode == rhs.mode && lhs.interrupted == rhs.interrupted
            && lhs.targets.elementsEqual(rhs.targets, by: SessionIdentity.same)
    }

    func includes(_ host: String) -> Bool {
        targets.contains { SessionIdentity.same($0, host) } || (!mode.isCloudRelay && targets.contains(nil))
    }

    /// A reconnect keeps the panel. A sleeping Mac keeps only unsaved edits.
    /// Neither lets the grid read from a suspended host.
    func keepsVisit(_ host: String, hasEdits: Bool = false) -> Bool {
        if includes(host) { return true }
        switch interrupted[Data(host.utf8)] {
        case .connection: return true
        case .sleepingMac: return hasEdits
        case nil: return false
        }
    }

    @MainActor init(_ store: PoolStore) {
        self.init(mode: store.connectionMode, host: store.missionVisit.hostId,
                  hosts: store.missionHosts,
                  online: store.canReadMissions)
    }
}

struct MissionGridRead: Equatable {
    let scope: MissionGridScope
    let refresh: UInt
    let workspaceOpen: Bool
}

/// Order, filtering, and session ownership depend on the placement.
/// Reading the fuel or result belongs to the card alone.
@MainActor @Observable
final class MissionGridItem {
    let gridKey: MissionGridKey
    let status: MissionStatus
    let activeRunId: String?
    @ObservationIgnored private var value: VaporMission

    init(_ mission: VaporMission) {
        gridKey = mission.gridKey
        status = mission.status
        activeRunId = mission.activeRunId
        value = mission
    }

    var mission: VaporMission {
        access(keyPath: \.mission)
        return value
    }

    // A filter needs the current spelling, but never reads fuel or results.
    private var searchText: (title: String, project: String) {
        access(keyPath: \.searchText)
        return (value.brief.title, value.brief.project)
    }

    fileprivate func contains(_ query: String) -> Bool {
        let text = searchText
        return text.title.localizedCaseInsensitiveContains(query) || text.project.localizedCaseInsensitiveContains(query)
    }

    fileprivate func update(_ next: VaporMission) {
        // A filter can match a combining mark even when Swift compares the
        // two spellings as equal. Notify both readers from one stored record.
        let renamed = !SessionIdentity.same(value.brief.title, next.brief.title)
            || !SessionIdentity.same(value.brief.project, next.brief.project)
        guard renamed || value != next else { return }
        withMutation(keyPath: \.mission) {
            if renamed {
                withMutation(keyPath: \.searchText) { value = next }
            } else {
                value = next
            }
        }
    }

    fileprivate func matches(_ next: VaporMission) -> Bool {
        gridKey == next.gridKey && status == next.status && SessionIdentity.same(activeRunId, next.activeRunId)
    }
}

/// Keep the session arrangement intact so activity can update one row.
/// Only sessions reachable through a visible Mission leave their own section.
struct MissionGridSections {
    let missions: [MissionGridItem]
    let showsMissions: Bool
    var layout: SessionGridLayout
    var sessionMap: SessionMap?
    var managers: [MissionGridKey: TaskRecord] = [:]

    var orderedManagers: [TaskRecord] { missions.compactMap { managers[$0.gridKey] } }

    func owner(of task: TaskRecord) -> MissionGridKey? {
        managers.first { $0.value.hasSameArchiveBinding(as: task) }?.key
    }

    @MainActor
    func manager(for key: MissionGridKey, rows: MainWindowModel.GridArrangement) -> TaskRecord? {
        guard let manager = managers[key] else { return nil }
        // A Mission can match the filter even when its session does not.
        return rows[manager.hostIdentity] ?? manager
    }
}

@MainActor @Observable
final class MissionGrid {
    typealias Read = @Sendable (String?, String?) async throws -> MissionPage
    private(set) var scope: MissionGridScope?
    private var items: [MissionGridItem] = []
    private(set) var rows: [VaporMission] {
        get { items.map(\.mission) }
        set {
            guard items.elementsEqual(newValue, by: { $0.matches($1) }) else {
                items = newValue.map(MissionGridItem.init)
                return
            }
            for (item, mission) in zip(items, newValue) { item.update(mission) }
        }
    }
    private(set) var more: [Data: String] = [:]
    private var failedHosts = Set<Data?>()
    var failed: Bool { !failedHosts.isEmpty }
    private(set) var busy = false
    private var request = UUID()
    private var marks = MissionGridMarks()
    private var pageDepth: [Data: Int] = [:]
    private var firstPages: Set<Data> = []
    private var observed: [MissionGridKey: Int] = [:]
    private let marksDirectory: URL?
    private var marksFile: URL?
    private(set) var placementError: String?
    private(set) var dragScope = UUID()

    init(marksDirectory: URL? = nil) { self.marksDirectory = marksDirectory }

    static func manager(_ id: String?, on host: String, in tasks: [TaskRecord], local: Bool) -> TaskRecord? {
        guard let id, !id.isEmpty, !host.isEmpty else { return nil }
        var found: Int?
        for i in tasks.indices where tasks[i].id == id {
            guard tasks[i].id.utf8.elementsEqual(id.utf8),
                  SessionIdentity.same(tasks[i].hostId, host) || (local && tasks[i].hostId == nil) else { continue }
            guard found == nil else { return nil }
            found = i
        }
        return found.map { tasks[$0] }
    }

    // spec[impl mission.grid.section]
    func sections(_ store: PoolStore, layout: SessionGridLayout, archived: Bool, filter: String) -> MissionGridSections {
        guard let scope, !scope.targets.isEmpty, scope == MissionGridScope(store) else {
            return MissionGridSections(missions: [], showsMissions: false, layout: layout)
        }
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let inScope = items.filter { ($0.status == .ended) == archived && scope.includes($0.gridKey.host) }
        let visible = query.isEmpty ? inScope : inScope.filter { $0.contains(query) }
        var result = MissionGridSections(missions: visible, showsMissions: !visible.isEmpty || failed || !more.isEmpty, layout: layout)
        guard !archived, !visible.isEmpty else { return result }

        // Check the full list. Filtering, pinning, and archiving can hide
        // another session with the same ID. A direct host may omit its ID.
        let runs = Set(visible.compactMap(\.activeRunId))
        guard !runs.isEmpty else { return result }
        let candidates = store.gridPresentation.tasks.lazy.filter { runs.contains($0.id) }
        let tasks = Dictionary(grouping: candidates, by: \.id)
        // A hidden Mission is still a competing claim to a visible run.
        let visibleKeys = Set(visible.map(\.gridKey))
        var linked: [String: MissionGridKey] = [:]
        for mission in inScope {
            guard let id = mission.activeRunId, let candidates = tasks[id],
                  let manager = Self.manager(id, on: mission.gridKey.host, in: candidates, local: !scope.mode.isCloudRelay),
                  manager.state.isActive, !manager.isTerminalSession, !store.marks.isArchived(manager),
                  !store.pendingDispatches.hides(manager) else { continue }
            if let binding = manager.facets["vapor.mission"] {
                guard SessionIdentity.same(binding["mission_id"]?.stringValue, mission.gridKey.id),
                      SessionIdentity.same(binding["run_id"]?.stringValue, manager.id) else { continue }
            }
            // Conflicting Mission claims leave the session in its own row.
            if let previous = linked.updateValue(mission.gridKey, forKey: manager.hostIdentity) {
                result.managers[previous] = nil
                continue
            }
            if visibleKeys.contains(mission.gridKey) { result.managers[mission.gridKey] = manager }
        }
        if !result.managers.isEmpty {
            let grouped = Set(result.managers.values.map(\.hostIdentity))
            result.layout.pinned.removeAll { grouped.contains($0.hostIdentity) }
            result.layout.sessions.removeAll { grouped.contains($0.hostIdentity) }
        }
        return result
    }

    func isPinned(_ key: MissionGridKey) -> Bool { marks.pinned(key.subject) }

    func togglePin(_ key: MissionGridKey, scope: UUID) {
        guard scope == dragScope else { return }
        _ = move(key.subject, onto: nil)
    }

    func drop(_ dragged: MissionGridDrag, on target: MissionGridKey) -> Bool {
        guard dragged.window == dragScope else { return false }
        return move(dragged.subject, onto: target.subject)
    }

    func group(for key: MissionGridKey) -> [MissionGridKey] {
        guard let mission = rows.first(where: { $0.gridKey == key }) else { return [] }
        let archived = mission.status == .ended
        let pin = isPinned(key)
        return rows.filter { ($0.status == .ended) == archived && isPinned($0.gridKey) == pin }.map(\.gridKey)
    }

    func neighbor(of key: MissionGridKey, by delta: Int) -> MissionGridKey? {
        let group = group(for: key)
        guard let index = group.firstIndex(of: key), group.indices.contains(index + delta) else { return nil }
        return group[index + delta]
    }

    func step(_ key: MissionGridKey, by delta: Int, scope: UUID) {
        guard scope == dragScope, let target = neighbor(of: key, by: delta) else { return }
        _ = move(key.subject, onto: target.subject)
    }

    private func move(_ subject: String, onto target: String?) -> Bool {
        guard let mission = rows.first(where: { $0.gridKey.subject == subject }) else { return false }
        let archived = mission.status == .ended
        let visible = rows.filter { ($0.status == .ended) == archived }
        var moved = false
        do {
            if let marksFile {
                marks = try MissionGridMarks.update(marksFile) { current in
                    moved = current.move(subject, onto: target, rows: visible)
                    return moved
                }
            } else { moved = marks.move(subject, onto: target, rows: visible) }
            placementError = nil
            rows = marks.arrange(rows)
            return moved
        } catch {
            placementError = "Mission order could not be saved on this Mac. Try again."
            return false
        }
    }

    /// Refresh only the currently mounted list. A user read owns its request.
    func refresh(_ source: MissionGridScope, read: @escaping Read) async {
        guard !busy, scope == source, !Task.isCancelled else { return }
        await load(source, operation: .refresh, read: read)
    }

    /// Retry and Back can supersede a cancelled read. Revalidate the loaded
    /// pages only when the account, endpoint and reachable Macs still match.
    func reload(_ source: MissionGridScope, read: @escaping Read) async {
        await load(source, operation: scope == source ? .refresh : .initial, read: read)
    }

    // spec[impl mission.grid.section]
    private enum HostRead: Sendable {
        case complete([MissionPage])
        case failed(Data?, retryable: Bool)
        case cancelled
    }

    /// Revoke access immediately. A slow peer may keep the batch open or be
    /// cancelled before it can publish any of the new pages.
    private func withdraw(_ host: Data?) {
        failedHosts.insert(host)
        if let host {
            items.removeAll { Data($0.gridKey.host.utf8) == host }
            pageDepth[host] = nil
            more[host] = nil
        } else {
            // A direct request may be rejected before the Mac names itself.
            items = []
            pageDepth = [:]
            more = [:]
        }
    }

    /// Start at the first page on each refresh. Its cursor may have changed
    /// after an insertion or removal. Each Mac has its own page depth.
    private func readPages(_ id: UUID, scope source: MissionGridScope, host: String?, cursor: String?,
                           depth: [Data: Int], read: Read) async -> HostRead {
        var pages: [MissionPage] = []
        var owner = host
        var after = cursor
        do {
            while !Task.isCancelled, id == request {
                let page = try await read(owner, after)
                guard owner == nil || SessionIdentity.same(owner, page.host) else { throw VaporClientError.invalidResponse }
                // A local first request may omit the Mac. Bind every continuation to its reply.
                owner = page.host
                pages.append(page)
                guard cursor == nil, pages.count < depth[Data(page.host.utf8), default: 1],
                      let next = page.nextCursor else { break }
                after = next
            }
            guard !Task.isCancelled, id == request else { return .cancelled }
            return .complete(pages)
        } catch {
            guard !Task.isCancelled, id == request, scope == source,
                  !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return .cancelled }
            let key = owner.map { Data($0.utf8) }
            let retryable = VaporClientError.canRetryRead(error)
            if !retryable { withdraw(key) }
            return .failed(key, retryable: retryable)
        }
    }

    func load(_ source: MissionGridScope, nextPage: Bool = false, read: @escaping Read) async {
        await load(source, operation: nextPage ? .more : .initial, read: read)
    }

    private enum Operation { case initial, refresh, more }

    private func load(_ source: MissionGridScope, operation: Operation, read: @escaping Read) async {
        let nextPage = operation == .more
        if nextPage && (busy || source != scope || more.isEmpty) { return }
        let id = UUID()
        request = id
        if source.mode != scope?.mode {
            firstPages = []
            observed = [:]
            dragScope = UUID()
            marksFile = marksDirectory.map { MissionGridMarks.file(in: $0, mode: source.mode) }
            do {
                marks = try marksFile.map(MissionGridMarks.load) ?? MissionGridMarks()
                placementError = nil
            } catch {
                marks = MissionGridMarks()
                placementError = "Mission order could not be read on this Mac."
            }
        }
        if source != scope {
            rows = []
            more = [:]
            pageDepth = [:]
            failedHosts = []
        }
        scope = source
        let queries: [(String?, String?)] = nextPage
            ? more.keys.sorted { $0.lexicographicallyPrecedes($1) }.map { (String(decoding: $0, as: UTF8.self), more[$0]) }
            : source.targets.map { ($0, nil) }
        let depth = pageDepth
        var loaded = nextPage ? depth : [:]
        var firstKeys = Set<MissionGridKey>()
        var failures = nextPage ? failedHosts : []
        busy = true
        defer { if request == id { busy = false } }
        var combined = nextPage ? rows : []
        var readHosts = Set<Data>()
        var pending = nextPage ? more : [:]
        // Each host owns its cursor. A failed host leaves its peers' results usable.
        for start in stride(from: 0, to: queries.count, by: 4) {
            let batch = queries[start..<min(start + 4, queries.count)]
            let results = await withTaskGroup(of: HostRead.self, returning: [HostRead].self) { group in
                for (host, cursor) in batch {
                    group.addTask { await self.readPages(id, scope: source, host: host, cursor: cursor, depth: depth, read: read) }
                }
                var results: [HostRead] = []
                for await result in group { results.append(result) }
                return results
            }
            guard !Task.isCancelled, request == id else { return }
            for result in results {
                switch result {
                case .cancelled: return
                case .failed(var host, let retryable):
                    // A direct refresh can time out before the first reply names
                    // its Mac. Only the same scope's sole prior owner can retry.
                    if host == nil, retryable, operation == .refresh,
                       !source.mode.isCloudRelay, source.targets == [nil], depth.count == 1 {
                        host = depth.keys.first
                    }
                    failures.insert(host)
                    guard let host else { continue }
                    if retryable, operation == .refresh {
                        // Keep one complete sequence. A partial refresh can have different cursors.
                        combined += rows.filter { Data($0.host.utf8) == host }
                        loaded[host] = depth[host]
                        pending[host] = more[host]
                    } else if !retryable, nextPage {
                        // The batch started with a copy from before the withdrawal.
                        combined.removeAll { Data($0.host.utf8) == host }
                        loaded[host] = nil
                        pending[host] = nil
                    }
                case .complete(let pages):
                    guard let first = pages.first else { continue }
                    let host = Data(first.host.utf8)
                    failures.remove(host)
                    if !nextPage {
                        readHosts.insert(host)
                        firstKeys.formUnion(first.missions.map(\.gridKey))
                    }
                    loaded[host, default: 0] += pages.count
                    for page in pages { combined += page.missions }
                    pending[host] = pages.last?.nextCursor
                }
            }
        }
        guard !Task.isCancelled, request == id else { return }
        // v1 pages sort by id. A refreshed first page can introduce a new Mission.
        // Rows first seen during pagination or on a newly reachable host form the baseline.
        let unseen = combined.map(\.gridKey).filter { observed[$0] == nil }.sorted { left, right in
            if SessionIdentity.same(left.host, right.host) { return left.id < right.id }
            return left.host.utf8.lexicographicallyPrecedes(right.host.utf8)
        }
        let newest = unseen.filter { firstKeys.contains($0) && firstPages.contains(Data($0.host.utf8)) }
        let later = unseen.filter { !firstKeys.contains($0) || !firstPages.contains(Data($0.host.utf8)) }
        let front = (observed.values.min() ?? 0) - newest.count
        let back = (observed.values.max() ?? -1) + 1
        for (index, key) in newest.enumerated() { observed[key] = front + index }
        for (index, key) in later.enumerated() { observed[key] = back + index }
        if !nextPage { firstPages.formUnion(readHosts) }
        let arranged = marks.arrange(combined.sorted { observed[$0.gridKey, default: 0] < observed[$1.gridKey, default: 0] })
        rows = arranged
        pageDepth = loaded
        more = pending
        failedHosts = failures
    }
}
