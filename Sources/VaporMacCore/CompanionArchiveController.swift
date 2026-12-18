// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import Foundation
import Observation

@MainActor
public protocol CompanionArchiveSurface: AnyObject {
    var client: VaporClient { get }
    var state: PoolState { get }
    var inspectedTaskIdentity: String? { get set }
    var canReadArchive: Bool { get }
    var canControlArchive: Bool { get }
    func refreshAll()
}

@MainActor
@Observable
public final class CompanionArchiveController {
    public struct StopOffer: Identifiable {
        public let task: TaskRecord
        public let mode: RelayConnectionMode
        public var id: String { task.hostIdentity }
    }

    private var marks: [String: CompanionArchivedSession] = [:]
    public private(set) var busy = false
    public var stop: StopOffer?
    public var message: String?
    private var origin: RelayConnectionMode?
    private var revision = UUID()
    private let storage: CompanionSessionArchive

    public init(storage: CompanionSessionArchive = .shared) { self.storage = storage }

    public func entries(in store: any CompanionArchiveSurface) -> [String: CompanionArchivedSession] {
        origin == store.client.mode && store.canReadArchive ? marks : [:]
    }

    public func load(_ store: any CompanionArchiveSurface) async {
        let mode = store.client.mode
        let generation = UUID()
        revision = generation
        origin = mode
        marks = [:]
        stop = nil
        message = nil
        busy = false
        guard store.canReadArchive else { return }
        do {
            let loaded = try await storage.entries(mode)
            if revision == generation, store.client.mode == mode, !Task.isCancelled { marks = loaded }
        } catch {
            if revision == generation, store.client.mode == mode { message = "The archive on this device could not be opened." }
        }
    }

    public func stopOffer(in store: any CompanionArchiveSurface) -> StopOffer? {
        guard let stop, current(stop.task, in: store, mode: stop.mode) != nil else { return nil }
        return stop
    }

    /// A new live turn restores the original row. A cached snapshot cannot undo an archive.
    public func reconcile(in store: any CompanionArchiveSurface) async {
        let mode = store.client.mode
        guard !busy, origin == mode, store.canReadArchive, store.state.hasInitialSnapshot else { return }
        let resumed = store.state.tasks.compactMap { task -> CompanionArchivedSession? in
            guard let entry = marks[task.hostIdentity], entry.hasResumed(task) else { return nil }
            return entry
        }
        guard !resumed.isEmpty else { return }
        let generation = UUID()
        revision = generation
        busy = true
        defer { if revision == generation { busy = false } }
        do {
            let updated = try await storage.removeResumed(resumed, mode: mode)
            if origin == mode, store.client.mode == mode, revision == generation { marks = updated }
        } catch {
            if origin == mode, store.client.mode == mode, revision == generation { message = error.localizedDescription }
        }
    }

    private func current(_ task: TaskRecord, in store: any CompanionArchiveSurface, mode: RelayConnectionMode) -> TaskRecord? {
        guard origin == mode, store.client.mode == mode, !store.state.subscriptionRequired,
              store.state.hasInitialSnapshot, store.canControlArchive,
              store.inspectedTaskIdentity == task.hostIdentity,
              let host = task.hostId, !host.isEmpty, store.state.hosts.contains(where: { SessionIdentity.same($0.hostId, host) && $0.online }),
              let now = store.state.filteredTasks.first(where: {
                  $0.hasSameArchiveBinding(as: task) && $0.updatedAtSecs == task.updatedAtSecs && $0.state == task.state
              }) else { return nil }
        return now
    }

    // spec[impl session.archive.stop-before-close] spec[impl session.archive.close-owned-pane]
    public func perform(_ task: TaskRecord, action: SessionArchiveAction, in store: any CompanionArchiveSurface, mode: RelayConnectionMode) async {
        guard !busy else { return }
        guard let now = current(task, in: store, mode: mode), let host = now.hostId else {
            if action == .archive, origin == mode, store.client.mode == mode {
                message = "Reconnect to the computer running this session, then select it again."
            }
            return
        }
        if action == .archive, now.state == .working || now.state == .launching {
            stop = StopOffer(task: now, mode: mode)
            return
        }
        let generation = UUID()
        revision = generation
        busy = true
        defer { if revision == generation { busy = false } }
        let client = store.client
        do {
            // An unreadable archive must not start closing panes.
            if action == .archive { _ = try await storage.entries(mode) }
            guard revision == generation, current(now, in: store, mode: mode) != nil, !Task.isCancelled else { return }
            let features = try await client.fetchFeatures(hostId: host)
            guard revision == generation, current(now, in: store, mode: mode) != nil, !Task.isCancelled else { return }
            guard SessionIdentity.same(features?.host, host), features?.features.contains("confirmed-session-archive") == true else {
                message = "Update Vapor on this computer so it can confirm the archive."
                return
            }
            let selected = task
            let outcome = try await client.archiveSession(selected, action: action, confirmedHost: host)
            guard origin == mode, store.client.mode == mode, revision == generation, !Task.isCancelled else { return }
            switch (action, outcome) {
            case (.archive, .working):
                if current(selected, in: store, mode: mode) != nil { stop = StopOffer(task: selected, mode: mode) }
            case (.stop, .stopRequested):
                if current(selected, in: store, mode: mode) != nil { message = "Stop requested. Archive the session after it stops." }
                store.refreshAll()
            case (.archive, .closed):
                // A confirmed close can remove the row from the live feed before the reply arrives.
                if let latest = store.state.tasks.first(where: { $0.hostIdentity == selected.hostIdentity }),
                   !latest.hasSameArchiveBinding(as: selected) || latest.state == .working || latest.state == .launching || latest.attention != nil { return }
                guard let entry = CompanionArchivedSession(task: selected) else { return }
                let updated: [String: CompanionArchivedSession]
                do { updated = try await storage.update(entry, archived: true, mode: mode) }
                catch {
                    if origin == mode, store.client.mode == mode {
                        message = "The computer closed the session. This device could not save the archive entry."
                    }
                    return
                }
                guard origin == mode, store.client.mode == mode, revision == generation else { return }
                marks = updated
                let displayed = store.state.tasks.first { $0.hostIdentity == selected.hostIdentity }
                if store.inspectedTaskIdentity == selected.hostIdentity, displayed.map(entry.matches) ?? true {
                    store.inspectedTaskIdentity = nil
                }
                store.refreshAll()
            default: message = "The host did not confirm this action. Check the session before trying again."
            }
        } catch {
            if origin == mode, store.client.mode == mode, revision == generation, !Task.isCancelled { message = error.localizedDescription }
        }
    }

    public func restore(_ entry: CompanionArchivedSession, in store: any CompanionArchiveSurface) async {
        let mode = store.client.mode
        guard store.canReadArchive, origin == mode, !busy, marks[entry.id] == entry else { return }
        let generation = UUID()
        revision = generation
        busy = true
        defer { if revision == generation { busy = false } }
        do {
            let updated = try await storage.update(entry, archived: false, mode: mode)
            if origin == mode, store.client.mode == mode, revision == generation { marks = updated }
        } catch {
            if origin == mode, store.client.mode == mode, revision == generation { message = error.localizedDescription }
        }
    }
}
#endif
