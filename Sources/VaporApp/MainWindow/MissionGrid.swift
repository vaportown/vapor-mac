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

@MainActor @Observable
final class MissionGrid {
    typealias Read = @Sendable (String?, String?) async throws -> MissionPage
    private(set) var scope: MissionGridScope?
    private(set) var rows: [VaporMission] = []
    private(set) var more: [Data: String] = [:]
    private(set) var failed = false
    private(set) var busy = false
    private var request = UUID()
    private var marks = MissionGridMarks()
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

    func isPinned(_ key: MissionGridKey) -> Bool { marks.pinned(key.subject) }

    func togglePin(_ key: MissionGridKey, scope: UUID) {
        guard scope == dragScope else { return }
        _ = move(key.subject, onto: nil)
    }

    func drop(_ dragged: MissionGridDrag, on target: MissionGridKey) -> Bool {
        guard dragged.window == dragScope else { return false }
        return move(dragged.subject, onto: target.subject)
    }

    func step(_ key: MissionGridKey, by delta: Int, scope: UUID) {
        guard scope == dragScope else { return }
        let group = rows.map(\.gridKey).filter { isPinned($0) == isPinned(key) }
        guard let index = group.firstIndex(of: key), group.indices.contains(index + delta) else { return }
        _ = move(key.subject, onto: group[index + delta].subject)
    }

    private func move(_ subject: String, onto target: String?) -> Bool {
        let visible = rows
        var moved = false
        do {
            if let marksFile {
                marks = try MissionGridMarks.update(marksFile) { current in
                    moved = current.move(subject, onto: target, rows: visible)
                    return moved
                }
            } else { moved = marks.move(subject, onto: target, rows: visible) }
            placementError = nil
            rows = marks.arrange(visible)
            return moved
        } catch {
            placementError = "Mission order could not be saved on this Mac. Try again."
            return false
        }
    }

    func load(_ source: MissionGridScope, nextPage: Bool = false, read: @escaping Read) async {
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
        }
        scope = source
        let queries: [(String?, String?)] = nextPage
            ? more.keys.sorted { $0.lexicographicallyPrecedes($1) }.map { (String(decoding: $0, as: UTF8.self), more[$0]) }
            : source.targets.map { ($0, nil) }
        if !nextPage { more = [:] }
        var hadFailure = nextPage && failed
        failed = false
        busy = true
        defer { if request == id { busy = false } }
        var combined = nextPage ? rows : []
        var readHosts = Set<Data>()
        var pending = nextPage ? more : [:]
        // Each host owns its cursor. A failed host leaves its peers' results usable.
        for start in stride(from: 0, to: queries.count, by: 4) {
            let batch = queries[start..<min(start + 4, queries.count)]
            let pages = await withTaskGroup(of: MissionPage?.self, returning: [MissionPage?].self) { group in
                for (host, cursor) in batch { group.addTask { try? await read(host, cursor) } }
                var pages: [MissionPage?] = []
                for await page in group { pages.append(page) }
                return pages
            }
            guard !Task.isCancelled, request == id else { return }
            for page in pages {
                guard let page else { hadFailure = true; continue }
                let host = Data(page.host.utf8)
                readHosts.insert(host)
                combined += page.missions
                pending[host] = page.nextCursor
            }
        }
        guard !Task.isCancelled, request == id else { return }
        // v1 pages sort by id. A refreshed first page can introduce a new Mission.
        // Rows first seen during pagination or on a newly reachable host form the baseline.
        let unseen = combined.map(\.gridKey).filter { observed[$0] == nil }.sorted { left, right in
            if SessionIdentity.same(left.host, right.host) { return left.id < right.id }
            return left.host.utf8.lexicographicallyPrecedes(right.host.utf8)
        }
        let newest = unseen.filter { !nextPage && firstPages.contains(Data($0.host.utf8)) }
        let later = unseen.filter { nextPage || !firstPages.contains(Data($0.host.utf8)) }
        let front = (observed.values.min() ?? 0) - newest.count
        let back = (observed.values.max() ?? -1) + 1
        for (index, key) in newest.enumerated() { observed[key] = front + index }
        for (index, key) in later.enumerated() { observed[key] = back + index }
        if !nextPage { firstPages.formUnion(readHosts) }
        rows = marks.arrange(combined.sorted { observed[$0.gridKey, default: 0] < observed[$1.gridKey, default: 0] })
        more = pending
        failed = hadFailure
    }
}
