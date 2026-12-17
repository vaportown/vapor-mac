// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import VaporMacCore

/// The saved grid stays independent of how this window is being browsed.
@MainActor @Observable
final class SessionMapController {
    var order: SessionMap.Order = .map
    var foreground = false

    struct Access: Equatable {
        let generation: UInt64
        let host: Data
        let features: [String]

        @MainActor init?(_ store: PoolStore) {
            guard store.isMainWindowOpen, store.canReadLocalChapters, store.connectionMode.isLocalLoopback,
                  let meta = store.daemonFeatures, let name = meta.host, !name.isEmpty else { return nil }
            generation = store.connectionGeneration
            host = Data(name.utf8)
            features = meta.features
        }
    }

    /// A generated title may replace an initial placeholder on the same
    /// conversation. Keep a process-local change token for the bounded label.
    /// Only the exact selection is used to authorize a chapter read.
    struct Member: Equatable {
        let selection: SessionSummaryRequest.Selection
        private let label: Int

        init?(_ task: TaskRecord, host: String) {
            guard let selection = SessionSummaryRequest.Selection(task, host: host) else { return nil }
            self.selection = selection
            label = task.title.prefix(160).hashValue
        }
    }

    struct Request: Equatable {
        let access: Access
        let unplaced: Set<String>
        let members: [String: Member]
        let digests: UUID

        @MainActor init?(_ store: PoolStore, sessions: [TaskRecord], rows: MainWindowModel.GridArrangement) {
            guard (3...SessionMap.embeddingLimit).contains(rows.unplaced.count),
                  let access = Access(store), let host = store.daemonFeatures?.host else { return nil }
            _ = rows.bindingRevision
            self.access = access
            unplaced = rows.unplaced
            digests = store.summaries.digestRevision
            var members: [String: Member] = [:]
            for row in sessions where rows.unplaced.contains(row.hostIdentity) {
                members[row.hostIdentity] = Member(row, host: host)
            }
            guard members.count > 2 else { return nil }
            self.members = members
        }
    }

    private var result: (request: Request, map: SessionMap)?
    @ObservationIgnored private var provider: SessionMapEmbeddings?
    @ObservationIgnored private var watch: SessionSummaryCache.MapWatch?
    @ObservationIgnored private var visit: Access?
    @ObservationIgnored private var revision = 0

    /// The renderer, keyboard, menus and drag targets use the same permutation.
    /// Never persist a similarity score or let a filtered subset move a pin.
    func projection(store: PoolStore, rows: MainWindowModel.GridArrangement) -> SessionMap? {
        guard rows.unplaced.count > 1 else { return nil }
        if order == .latest {
            return rows.latestOrder
        }
        guard let result, result.request.access == Access(store),
              result.request.digests == store.summaries.digestRevision, let host = store.daemonFeatures?.host,
              rows.unplaced == result.request.unplaced else { return nil }
        _ = rows.bindingRevision
        for row in rows.layout.sessions {
            if let expected = result.request.members[row.hostIdentity],
               Member(row, host: host) != expected {
                return nil
            }
        }
        return result.map
    }

    func clear() {
        revision &+= 1
        if result != nil { result = nil }
        provider = nil
        watch = nil
        visit = nil
    }

    /// spec[impl session.grid.fallback]
    /// A missing model, an occupied GPU, and an unavailable reader leave
    /// the immediately usable project and title groups in place.
    func resolve(_ request: Request?, store: PoolStore, model: MainWindowModel) async {
        guard !Task.isCancelled else { return }
        guard let request else {
            if !foreground || Access(store) != visit || model.showsArchive || (order == .map && model.filter.isEmpty) { clear() }
            return
        }
        if request.access != visit { clear() }
        visit = request.access
        if result?.request == request { return }
        revision &+= 1
        let started = revision
        do {
            try await Task.sleep(for: .milliseconds(480))
            guard started == revision, request.access == Access(store), foreground, order == .map,
                  !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
            let live = store.gridPresentation.filteredTasks.filter { request.members[$0.hostIdentity] != nil }
                .sorted { $0.createdAtSecs > $1.createdAtSecs || ($0.createdAtSecs == $1.createdAtSecs && $0.hostIdentity < $1.hostIdentity) }
            let current: @MainActor @Sendable () -> Bool = {
                guard started == self.revision, !Task.isCancelled, request.access == Access(store),
                      self.foreground, self.order == .map, NSApp?.isActive == true,
                      !ProcessInfo.processInfo.isLowPowerModeEnabled,
                      request.digests == store.summaries.digestRevision, !model.showsArchive,
                      model.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let host = store.daemonFeatures?.host else { return false }
                let active = store.gridPresentation.filteredTasks.filter { request.members[$0.hostIdentity] != nil }
                return active.count == request.members.count && active.allSatisfy {
                    $0.state.isActive && !store.marks.isArchived($0) && !store.marks.isPinned($0)
                        && store.marks.lookup.mark(for: $0)?.hasManualPosition != true
                        && request.members[$0.hostIdentity] == Member($0, host: host)
                }
            }
            guard current() else { return }
            let watcher = SessionSummaryCache.MapWatch(host: request.access.host,
                selections: Set(request.members.values.map(\.selection)))
            // Replacing the watch also retires its result. If this read is
            // cancelled and the former set returns, rebuild it with a full
            // set of observations before accepting its order again.
            if result != nil { result = nil }
            watch = watcher
            store.summaries.mapWatch = watcher
            let engine = provider ?? SessionMapEmbeddings(observe: { [weak cache = store.summaries] batch, rows in
                cache?.observeMapRead(batch, rows)
            })
            provider = engine
            let vectors = try await engine.vectors(for: live, features: store.daemonFeatures, isCurrent: current)
            guard current() else { return }
            let map = try await Self.project(live.map(\.hostIdentity), vectors: vectors)
            guard current() else { return }
            // Fix unmapped sessions to their fallback slots before a query
            // removes anything. Every search then returns a subsequence.
            let fallback = model.gridDocument(store).layout.sessions.filter { request.members[$0.hostIdentity] != nil }
            result = map.map { (request, SessionMap(order: $0.applying(to: fallback).map(\.hostIdentity))) }
            if map == nil { watch = nil }
            if order == .map && model.selection != nil { model.revealsSelection = true }
        } catch {
            if started == revision && !Task.isCancelled { clear() }
        }
    }

    @concurrent private static func project(_ ids: [String], vectors: [String: [Float]]) async throws -> SessionMap? {
        try SessionMap.semanticOrder(ids, vectors: vectors)
    }
}
