// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// One reader shared by the grid, the menu, and the selected session. Only the
/// currently visible rows are eligible. No summaries or original turns are saved.
@MainActor @Observable
final class SessionSummaryCache {
    typealias Read = (SessionSummaryRequest) async throws -> Data
    typealias Wait = (Duration) async throws -> Void

    private struct Plan: Equatable {
        let requests: [SessionSummaryRequest]
        let revisions: [String: Revision]

        struct Revision: Equatable {
            let state: TaskState
            let updated: UInt64
        }
    }

    @ObservationIgnored private var surfaces: [UUID: Set<String>] = [:]
    @ObservationIgnored private var plan: Plan?
    @ObservationIgnored private(set) var refresh: Task<Void, Never>?
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let wait: Wait
    private var rows: [String: SessionSummary] = [:]

    init(read: @escaping Read = SessionSummaryCache.readBatch, wait: @escaping Wait = { try await Task.sleep(for: $0) }) {
        self.read = read
        self.wait = wait
    }

    private static func readBatch(_ request: SessionSummaryRequest) async throws -> Data {
        try await CloudHostLinker.runInstalledCLI(arguments: ["history", "session-summaries", "--query-stdin"],
            input: try JSONEncoder().encode(request), endpoint: .defaultLocal, timeout: .seconds(45))
    }

    func summary(_ task: TaskRecord) -> SessionSummary? {
        guard let row = rows[task.id], row.matches(task) else { return nil }
        return row
    }

    func setVisible(_ ids: Set<String>, in surface: UUID) {
        surfaces[surface] = ids.isEmpty ? nil : ids
    }

    func update(store: PoolStore, force: Bool = false) {
        guard !surfaces.isEmpty || plan != nil else { return }
        update(local: store.canReadLocalChapters, features: store.daemonFeatures,
               tasks: store.state.filteredTasks, force: force)
    }

    /// Recheck on connection, visibility, or session changes. Ordinary clock and
    /// usage updates do not schedule work. Retry only an authorized live preview.
    func update(local: Bool, features: DaemonFeatures?, tasks: [TaskRecord], force: Bool = false) {
        let visible = Set(surfaces.values.joined())
        let next: Plan? = {
            guard local, !visible.isEmpty, let features, let host = features.host else { return nil }
            let selected = tasks.filter {
                visible.contains($0.hostIdentity) && SessionSummaryRequest.Selection($0, host: host) != nil
            }
            guard !selected.isEmpty, Set(selected.map(\.id)).count == selected.count else { return nil }
            let limit = SessionSummaryRequest.limit
            var requests: [SessionSummaryRequest] = []
            for index in stride(from: 0, to: selected.count, by: limit) {
                let batch = Array(selected[index...].prefix(limit))
                guard let request = SessionSummaryRequest(tasks: batch, features: features, local: local) else { return nil }
                requests.append(request)
            }
            // A working session can report many public activity changes per turn.
            // Coalesce its timestamps while reflecting state transitions immediately.
            let revisions = selected.map { task in
                let time = task.state == .working ? task.updatedAtSecs / 20 : task.updatedAtSecs
                return (task.id, Plan.Revision(state: task.state, updated: time))
            }
            return Plan(requests: requests, revisions: Dictionary(uniqueKeysWithValues: revisions))
        }()
        guard force || next != plan else { return }
        refresh?.cancel()
        refresh = nil
        plan = next
        guard let next else { rows = [:]; return }

        // A new native conversation under the same wrapper also loses the old
        // text immediately. The cancelled task stays cancelled across A -> B -> A.
        let retained = rows.filter { _, row in
            next.requests.contains { request in
                request.hostID == row.hostID && request.tasks.contains(row.selection)
            }
        }
        if retained != rows { rows = retained }
        refresh = Task { [weak self, read, wait] in
            var batch = next.requests
            for delay in [Duration.milliseconds(140), .seconds(2), .seconds(3), .seconds(5), .seconds(8), .seconds(12)] {
                do { try await wait(delay) } catch { return }
                var pending: [SessionSummaryRequest] = []
                for request in batch {
                    guard !Task.isCancelled, self?.plan == next else { return }
                    let loaded: [SessionSummary]
                    do {
                        loaded = try request.read(await read(request))
                    } catch {
                        // Failed refreshes cannot leave a previously permitted excerpt visible.
                        loaded = []
                    }
                    guard let self, !Task.isCancelled, self.plan == next else { return }
                    var updated = self.rows
                    for selection in request.tasks { updated[selection.taskID] = nil }
                    for row in loaded { updated[row.taskID] = row }
                    if updated != self.rows { self.rows = updated }
                    if loaded.contains(where: { $0.pendingTurn != nil }) { pending.append(request) }
                }
                if pending.isEmpty { return }
                batch = pending
            }
            // A preview is permission to display original text during a read,
            // never to cache the original indefinitely if the helper stalls.
            guard let self, !Task.isCancelled, self.plan == next else { return }
            self.rows = self.rows.filter { $0.value.pendingTurn == nil }
        }
    }

    func installFixture(_ values: [SessionSummary], store: PoolStore) {
        guard !store.allowConnections else { return }
        rows = Dictionary(uniqueKeysWithValues: values.map { ($0.taskID, $0) })
    }
}

extension PoolStore {
    var canReadLocalChapters: Bool {
        allowConnections && usesManagedHostEndpoint && sessionsCurrent && !state.subscriptionRequired
            && (isMainWindowOpen || isPopoverOpen)
            && (state.selectedHostId == nil || state.selectedHostId == daemonFeatures?.host)
    }

    func display(_ task: TaskRecord) -> SessionDisplay {
        let local = !allowConnections || canReadLocalChapters
        return SessionDisplay(task, summary: local ? summaries.summary(task) : nil)
    }
}
