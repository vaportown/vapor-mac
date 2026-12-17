// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// The grid is capped. Notifications must still see older rows outside it.
package struct PreparedSessionList: Sendable {
    package let tracked: [TaskRecord]
    package let notifications: NeedsYouNotificationSnapshot

    init(_ tasks: [TaskRecord], collectingPermissionWaits: Bool) {
        tracked = PoolReducer.trackedTasks(tasks)
        notifications = NeedsYouNotificationSnapshot(tasks, collectingPermissionWaits: collectingPermissionWaits)
    }
}

extension VaporClient {
    #if compiler(>=6.2)
    @concurrent
    #endif
    package func fetchSessionList() async throws -> PreparedSessionList {
        let tasks = try await fetchTasks()
        try Task.checkCancellation()
        return PreparedSessionList(tasks, collectingPermissionWaits: false)
    }
}

/// Typed deltas from the shared network session. Decode the resource body in place so
/// 64-bit record clocks and IDs never pass through an untyped floating-point layer.
public struct SurfaceFrame: Decodable, Sendable {
    public enum Change: Sendable {
        case connecting, connected, reconnecting(Int, Double), stopped
        case syncDelta(UInt64)
        case event(PoolEvent, host: String?)
        case snapshot(PoolSnapshot), tasks([TaskRecord]), projects([ProjectInfo]), hosts([HostSummary]), health(HealthResponse)
        case rejected(VaporClientError), ignored
    }
    public let sequence: UInt64
    public let startedSequence: UInt64
    public let refreshGeneration: UInt64
    public let change: Change
    fileprivate var wireBytes: Int = 0

    // A full history can be much larger than the visible grid. Prepare its
    // two projections while decoding, before returning to either app's UI.
    // Only the feed can decide whether to accept them and replay newer events.
    fileprivate var preparedTasks: PreparedSessionList?

    private enum Keys: String, CodingKey {
        case kind, sequence, body, status, resource, attempt
        case started = "started_sequence", generation = "refresh_generation", delay = "delay_ms"
    }

    public init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Keys.self)
        sequence = try box.decode(UInt64.self, forKey: .sequence)
        startedSequence = try box.decodeIfPresent(UInt64.self, forKey: .started) ?? 0
        refreshGeneration = try box.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
        switch try box.decode(String.self, forKey: .kind) {
        case "connecting": change = .connecting
        case "connected": change = .connected
        case "stopped": change = .stopped
        case "reconnecting":
            change = .reconnecting(try box.decode(Int.self, forKey: .attempt), Double(try box.decode(UInt64.self, forKey: .delay)) / 1000)
        case "event":
            enum EventKey: String, CodingKey { case type, serverSeq }
            let header = try box.nestedContainer(keyedBy: EventKey.self, forKey: .body)
            if try header.decode(String.self, forKey: .type) == "sync_delta" {
                change = (try? header.decode(UInt64.self, forKey: .serverSeq)).map(Change.syncDelta) ?? .ignored
                return
            }
            change = .event(try box.decode(PoolEvent.self, forKey: .body), host: try box.decode(PoolEventOrigin.self, forKey: .body).hostId)
        case "http":
            let status = try box.decode(Int.self, forKey: .status)
            guard (200..<300).contains(status) else {
                let errorBody = try box.decodeIfPresent(JSONValue.self, forKey: .body)
                change = status == 0 ? .ignored : .rejected(VaporClient.classifyHTTPError(statusCode: status, data: try JSONEncoder().encode(errorBody)))
                return
            }
            switch try box.decode(String.self, forKey: .resource) {
            case "snapshot": change = .snapshot(try box.decode(PoolSnapshot.self, forKey: .body))
            case "tasks":
                let tasks = try box.decode([TaskRecord].self, forKey: .body)
                change = .tasks(tasks)
                if tasks.count > PoolState.maxTrackedTasks {
                    preparedTasks = PreparedSessionList(tasks, collectingPermissionWaits: true)
                }
            case "projects": change = .projects(try box.decode([ProjectInfo].self, forKey: .body))
            case "hosts": change = .hosts(try box.decode([HostSummary].self, forKey: .body))
            case "health": change = .health(try box.decode(HealthResponse.self, forKey: .body))
            default: change = .ignored
            }
        default: change = .ignored
        }
    }
}

public struct SurfaceUpdate: Sendable {
    public var intents: [NotificationIntent] = []
    public var confirmedTasks = false
    /// A whole session list was applied, not one session's change.
    public var loadedSessionList = false
    /// The full list and any later socket changes, including sessions outside the display cap.
    public var listedNeedsYou: NeedsYouNotificationSnapshot?
    public var confirmedCatalog = false
    /// This frame replaced the host list, even if the pool snapshot is pending.
    public var confirmedHosts = false
    public var daemonVersion: String?
    public var accessError: VaporClientError?
    public var needsBaseline = false
}

/// One cursor per live connection. A completed older HTTP read cannot undo a socket
/// update or a just-confirmed local command. Replacing the connection resets its clocks.
public struct SurfaceFeed: Sendable {
    private struct EventLog: Sendable {
        struct Entry: Sendable {
            let sequence: UInt64, now: UInt64
            let event: PoolEvent, host: String?, bytes: Int
        }
        var entries: [Entry] = []
        var bytes = 0
        var lostThrough: UInt64 = 0
        mutating func append(_ entry: Entry) {
            entries.append(entry)
            bytes += entry.bytes
            while entries.count > 128 || bytes > 1024 * 1024 {
                let oldest = entries.removeFirst()
                bytes -= oldest.bytes
                lostThrough = oldest.sequence
            }
        }
        mutating func replay(after sequence: UInt64, onto state: inout PoolState) -> Bool {
            guard sequence >= lostThrough else { return false }
            while let first = entries.first, first.sequence <= sequence {
                bytes -= first.bytes
                entries.removeFirst()
            }
            for entry in entries {
                _ = PoolReducer.reduce(state: &state, event: entry.event, nowSecs: entry.now, hostId: entry.host)
            }
            return true
        }
    }
    private var taskEvents = EventLog()
    private var poolEvents = EventLog()
    private var minimumTaskRefresh: UInt64 = 0
    private var minimumResourceSequence: UInt64 = 0
    public init() {}

    // A socket update can trigger a notification before the first list.
    private mutating func track(_ entry: EventLog.Entry, taskID: String, state: inout PoolState) {
        taskEvents.append(entry)
        guard state.activity.hasPendingApprovals, case .connected = state.connection else { return }
        let previous = state.tasks.filter { SessionIdentity.same($0.id, taskID) }
        var listed = NeedsYouNotificationSnapshot(previous, collectingPermissionWaits: true)
        listed.apply(entry.event, host: entry.host)
        listed.retireReplacedPermissions(in: &state.activity, removedFrom: previous)
    }

    public mutating func requireTaskRefresh(_ generation: UInt64) {
        minimumTaskRefresh = max(minimumTaskRefresh, generation)
    }
    /// Taking an inout reference to the observed pool invalidates its views even
    /// when the frame changes no rows. Let both stores handle metadata first.
    // spec[impl session.grid.activity]
    public func metadata(_ frame: SurfaceFrame, state: PoolState) -> SurfaceUpdate? {
        var update = SurfaceUpdate()
        switch frame.change {
        case .ignored, .syncDelta: break
        case .rejected(let error): update.accessError = error
        case .health(let health):
            if frame.startedSequence >= minimumResourceSequence && !state.subscriptionRequired {
                update.daemonVersion = health.version
            }
        default: return nil
        }
        return update
    }

    public mutating func apply(_ frame: SurfaceFrame, state: inout PoolState, now: UInt64) -> SurfaceUpdate {
        if let update = metadata(frame, state: state) { return update }
        var update = SurfaceUpdate()
        // The shared client schedules a fresh read of every resource on connection.
        // An older reply can arrive first. It must not clear a pending approval,
        // confirm a cached host, or supply the new daemon version. Keep access errors.
        switch frame.change {
        case .connected, .stopped:
            minimumResourceSequence = frame.sequence
            state.awaitingHosts = true
        case .connecting, .reconnecting:
            // The first HTTP batch starts before the first socket attempt.
            // An attempt alone schedules no replacement for this fallback.
            if case .connected = state.connection { minimumResourceSequence = frame.sequence }
            state.awaitingHosts = true
        case .hosts, .snapshot, .tasks, .projects:
            guard frame.startedSequence >= minimumResourceSequence else { return update }
        default: break
        }
        switch frame.change {
        case .connecting: PoolReducer.markConnecting(state: &state)
        case .connected:
            state.activity.rememberOpenApprovals(state.tasks)
            PoolReducer.markConnected(state: &state)
        case .reconnecting(let attempt, let delay): state.connection = .reconnecting(attempt: attempt, nextRetrySecs: delay)
        case .stopped: PoolReducer.markDisconnected(state: &state)
        default:
            guard !state.subscriptionRequired else { return update }
            switch frame.change {
            case .event(let event, let host):
                let entry = EventLog.Entry(sequence: frame.sequence, now: now, event: event, host: host, bytes: frame.wireBytes)
                switch event {
                case .taskUpdated(let task): track(entry, taskID: task.id, state: &state)
                case .taskRemoved(let id): track(entry, taskID: id, state: &state)
                case .snapshot, .leaseAcquired, .leaseReleased, .accountUpdated, .usageObserved, .limitHit: poolEvents.append(entry)
                default: break
                }
                update.intents = PoolReducer.reduce(state: &state, event: event, nowSecs: now, hostId: host)
                switch event {
                case .taskUpdated, .taskRemoved: update.confirmedTasks = true
                default: break
                }
            case .snapshot(let snapshot):
                var merged = PoolState()
                _ = PoolReducer.reduce(state: &merged, event: .snapshot(snapshot), nowSecs: now)
                if poolEvents.replay(after: frame.startedSequence, onto: &merged) {
                    state.accounts = merged.accounts
                    state.leases = merged.leases
                    state.metadata = merged.metadata
                    state.lastSnapshotAtSecs = merged.lastSnapshotAtSecs
                    if case .connected = state.connection { state.connection = .connected(hasInitialSnapshot: true) }
                } else { update.needsBaseline = true }
            case .tasks(let tasks) where frame.refreshGeneration >= minimumTaskRefresh:
                var merged = PoolState()
                let list = frame.preparedTasks ?? PreparedSessionList(tasks, collectingPermissionWaits: true)
                merged.tasks = list.tracked
                if taskEvents.replay(after: frame.startedSequence, onto: &merged) {
                    update.confirmedTasks = true
                    update.loadedSessionList = true
                    // The grid can omit an older session that is waiting for approval.
                    // Use the complete list and the same event replay as notifications.
                    let connected: Bool
                    if case .connected = state.connection { connected = true }
                    else {
                        connected = false
                        state.activity.rememberOpenApprovals(state.tasks)
                    }
                    let reconcile = state.activity.hasPendingApprovals
                    var listed = list.notifications
                    if !reconcile { listed.discardPermissionWaits() }
                    for entry in taskEvents.entries { listed.apply(entry.event, host: entry.host) }
                    if reconcile {
                        listed.retireReplacedPermissions(in: &state.activity)
                        let waits = listed.takePermissionWaits()
                        if connected { state.activity.confirmOpenApprovals(keeping: waits) }
                    }
                    state.tasks = merged.tasks
                    update.listedNeedsYou = listed
                } else { update.needsBaseline = true }
            case .projects(let rows): PoolReducer.setProjects(state: &state, projects: rows); update.confirmedCatalog = true
            case .hosts(let rows):
                PoolReducer.setHosts(state: &state, hosts: rows)
                update.confirmedCatalog = true
                update.confirmedHosts = true
            default: break
            }
        }
        return update
    }
}

#if canImport(VaporCoreBindings)
public final class SurfaceConnection: Sendable {
    let session: SurfaceSession
    public let mode: RelayConnectionMode
    public init(mode: RelayConnectionMode) throws {
        self.mode = mode
        session = try SurfaceSession.open(endpoint: mode.surfaceEndpoint(), relay: mode.isCloudRelay, bearer: mode.bearerToken)
    }
    #if compiler(>=6.2)
    @concurrent
    #endif
    public func next() async throws -> SurfaceFrame? {
        guard let raw = await session.nextMessage() else { return nil }
        var frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8))
        frame.wireBytes = raw.utf8.count
        return frame
    }
    @discardableResult public func refresh() -> UInt64 { session.refresh() }
    public func stop() { session.stop() }
}

extension RelayConnectionMode {
    func surfaceEndpoint() throws -> String {
        if case .local(let endpoint) = self, endpoint.unixSocketPath != nil { return endpoint.rawString }
        guard let url = httpBaseURL else { throw VaporClientError.invalidURL }
        return url.absoluteString
    }
}
#endif
