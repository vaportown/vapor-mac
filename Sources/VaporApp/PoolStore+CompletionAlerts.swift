// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

@MainActor
final class CompletionMonitor {
    struct Signal: Equatable {
        let state: TaskState
        let updated: UInt64
    }
    struct Active {
        let epoch: UUID
        let boundary: UInt64
        var signal: Signal
    }
    struct Pending {
        let generation: UUID
        let epoch: UUID
        let attempt: Int
        let due: ContinuousClock.Instant
    }
    var unmutedAt: UInt64 = 0
    var active: [CompletionScope: Active] = [:]
    var queue: [CompletionScope: Pending] = [:]
    var drain: Task<Void, Never>?
    var fallback: Task<Void, Never>?
    var wake: Task<Void, Never>?
    var wakeAt: ContinuousClock.Instant?

    var now: () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    var readOverride: ((CompletionScope) async throws -> CompletionSnapshot?)?

    func read(_ scope: CompletionScope, allowConnections: Bool) async throws -> CompletionSnapshot? {
        if let readOverride { return try await readOverride(scope) }
        guard allowConnections else { return nil }
        let data = try await CloudHostLinker.runInstalledCLI(arguments: ["history", "chapters", "--query-stdin"],
            input: try scope.request(), endpoint: .defaultLocal, timeout: .seconds(20))
        return try scope.receipt(from: data)
    }
}

extension PoolStore {
    private var completionHost: String? {
        guard allowConnections || completionMonitor.readOverride != nil,
              sessionsCurrent, !state.subscriptionRequired, connectionMode == .local(.defaultLocal),
              let features = daemonFeatures, features.features.contains("history-turn-completion-v1"),
              let host = features.host, CompletionScope.identifier(host) else { return nil }
        return host
    }

    func completionScope(for task: TaskRecord) -> CompletionScope? {
        guard let host = completionHost, task.hostId == nil || task.hostId == host,
              let wrapper = task.sessionId, CompletionScope.identifier(task.id), CompletionScope.identifier(wrapper),
              state.tasks.contains(where: { $0.id == task.id && $0.sessionId == wrapper && ($0.hostId == nil || $0.hostId == host) }) else { return nil }
        return CompletionScope(host: host, task: task.id, wrapper: wrapper)
    }

    func toggleCompletion(_ scope: CompletionScope) async {
        if completionAlerts.enabled(scope) || completionAlerts.arming[scope] != nil {
            completionAlerts.disable(scope)
            reconcileCompletionAlerts()
            return
        }
        guard taskForCompletion(scope) != nil else { return }
        let token = completionAlerts.start(scope)
        let result = try? await completionMonitor.read(scope, allowConnections: allowConnections)
        guard taskForCompletion(scope) != nil else { completionAlerts.cancel(scope); return }
        completionAlerts.arm(scope, token: token, baseline: result, now: completionMonitor.now())
        reconcileCompletionAlerts()
    }

    private func taskForCompletion(_ scope: CompletionScope) -> TaskRecord? {
        guard completionHost == scope.host else { return nil }
        return state.tasks.first { $0.id == scope.task && $0.sessionId == scope.wrapper && ($0.hostId == nil || $0.hostId == scope.host) }
    }

    /// Session activity wakes a read. An idle state, disconnected pane, or missing
    /// task never constitutes a completion. Delayed native writes get two retries.
    func reconcileCompletionAlerts() {
        let monitor = completionMonitor
        guard completionAlerts.tracking || !monitor.active.isEmpty else { return }
        for scope in completionAlerts.arming.keys where taskForCompletion(scope) == nil { completionAlerts.cancel(scope) }
        let scopes = completionAlerts.scopes
        for scope in monitor.active.keys where !scopes.contains(scope) || taskForCompletion(scope) == nil {
            monitor.active.removeValue(forKey: scope)
            monitor.queue.removeValue(forKey: scope)
        }
        for scope in scopes {
            guard let task = taskForCompletion(scope), let generation = completionAlerts.generation(scope) else { continue }
            let signal = CompletionMonitor.Signal(state: task.state, updated: task.updatedAtSecs)
            if monitor.active[scope]?.signal == signal { continue }
            if var prior = monitor.active[scope] { prior.signal = signal; monitor.active[scope] = prior }
            else { monitor.active[scope] = .init(epoch: UUID(), boundary: monitor.now(), signal: signal) }
            if let active = monitor.active[scope] {
                monitor.queue[scope] = .init(generation: generation, epoch: active.epoch, attempt: 0, due: .now)
            }
        }
        let needsQuietChecks = monitor.active.keys.contains { taskForCompletion($0)?.state.isActive == true }
        if !needsQuietChecks {
            monitor.fallback?.cancel()
            monitor.fallback = nil
        } else if monitor.fallback == nil {
            // Wrappers can miss a brief activity change. While an opted-in session
            // is connected, occasionally read its actual receipt even without a hint.
            monitor.fallback = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(120))
                    guard !Task.isCancelled, let self else { return }
                    self.checkQuietCompletions()
                }
            }
        }
        drainIfNeeded()
    }

    func checkQuietCompletions() {
        for (scope, active) in completionMonitor.active {
            guard let generation = completionAlerts.generation(scope), taskForCompletion(scope)?.state.isActive == true,
                  completionMonitor.queue[scope] == nil else { continue }
            completionMonitor.queue[scope] = .init(generation: generation, epoch: active.epoch, attempt: 2, due: .now)
        }
        drainIfNeeded()
    }

    private func drainIfNeeded() {
        let monitor = completionMonitor
        guard monitor.drain == nil else { return }
        guard let due = monitor.queue.values.map(\.due).min() else {
            monitor.wake?.cancel(); monitor.wake = nil; monitor.wakeAt = nil
            return
        }
        if due > .now {
            if monitor.wakeAt == due { return }
            monitor.wake?.cancel()
            monitor.wakeAt = due
            monitor.wake = Task { [weak self] in
                try? await Task.sleep(until: due, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.completionMonitor.wakeAt = nil
                self.completionMonitor.wake = nil
                self.drainIfNeeded()
            }
            return
        }
        monitor.wake?.cancel(); monitor.wake = nil; monitor.wakeAt = nil
        monitor.drain = Task { [weak self] in await self?.drainCompletionReads() }
    }

    /// Serialize the protected source replays for enabled sessions. The watcher
    /// stops when the final scoped session disconnects or the person turns it off.
    private func drainCompletionReads() async {
        let monitor = completionMonitor
        defer { monitor.drain = nil; drainIfNeeded() }
        while !Task.isCancelled, let (scope, item) = monitor.queue.min(by: { $0.value.due < $1.value.due }), item.due <= .now {
            monitor.queue.removeValue(forKey: scope)
            guard let active = monitor.active[scope], active.epoch == item.epoch, taskForCompletion(scope) != nil,
                  completionAlerts.generation(scope) == item.generation else { continue }
            let result = try? await monitor.read(scope, allowConnections: allowConnections)
            guard monitor.active[scope]?.epoch == item.epoch, taskForCompletion(scope) != nil,
                  completionAlerts.generation(scope) == item.generation else { continue }
            if let intent = completionAlerts.observe(result, for: scope, generation: item.generation, now: monitor.now(),
                                                    after: max(active.boundary, monitor.unmutedAt), muted: !notificationsEnabled) {
                postCompletion(intent)
            }
            if !completionAlerts.enabled(scope) {
                reconcileCompletionAlerts()
                continue
            }
            if item.attempt < 2, monitor.queue[scope] == nil {
                monitor.queue[scope] = .init(generation: item.generation, epoch: item.epoch, attempt: item.attempt + 1,
                                             due: .now.advanced(by: .seconds(item.attempt == 0 ? 3 : 12)))
            }
        }
    }
}
