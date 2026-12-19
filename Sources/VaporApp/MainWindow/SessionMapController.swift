// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import VaporMacCore
import VaporML

/// The saved grid stays independent of how this window is being browsed.
@MainActor @Observable
final class SessionMapController {
    enum Basis: Equatable { case local, loading, busy, unavailable, learned, latest }
    enum Choice { case projects, topics, latest }
    var choice: Choice = .projects
    var order: SessionMap.Order { choice == .latest ? .latest : .map }
    private(set) var foreground = false
    private var retry = 0

    struct Access: Equatable {
        let generation: UInt64
        let revision: UInt64
        let selected: Data?
        let host: Data
        let features: [String]

        @MainActor init?(_ store: PoolStore, replay: Bool = false) {
            guard store.connectionMode.isLocalLoopback,
                  let meta = store.daemonFeatures, let name = meta.host, !name.isEmpty else { return nil }
            let local = store.isMainWindowOpen && store.canReadLocalChapters
            #if DEBUG
            let offline = !store.allowConnections && store.usesManagedHostEndpoint && store.sessionsLoaded
                && store.summaries.accessScope.allows(name)
            guard replay ? offline : local else { return nil }
            #else
            guard local else { return nil }
            #endif
            generation = store.connectionGeneration
            revision = store.summaries.mapAccessRevision
            selected = store.summaries.accessScope.selected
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
        let retry: Int

        @MainActor init?(_ store: PoolStore, sessions: [TaskRecord], rows: MainWindowModel.GridArrangement,
                         replay: Bool = false, retry: Int = 0) {
            guard (3...SessionMap.embeddingLimit).contains(rows.movableCount(in: sessions)),
                  let access = Access(store, replay: replay), let host = store.daemonFeatures?.host else { return nil }
            _ = rows.bindingRevision
            self.access = access
            self.retry = retry
            unplaced = rows.unplaced
            digests = store.summaries.digestRevision
            var members: [String: Member] = [:]
            for row in sessions where rows.unplaced.contains(row.hostIdentity) {
                members[row.hostIdentity] = Member(row, host: host)
            }
            guard members.count > 2 else { return nil }
            self.members = members
            rows.hasMapRequest = true
        }
    }

    private var result: (request: Request, map: SessionMap)?
    private var progress: (request: Request, basis: Basis)?
    private(set) var spotlight: Spotlight?
    @ObservationIgnored private var pointedSession: String?
    private(set) var pointedTopic: Int?
    @ObservationIgnored private var provider: SessionMapEmbeddings?
    @ObservationIgnored private var watch: SessionSummaryCache.MapWatch?
    @ObservationIgnored private var visit: Access?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var recheck = false

    #if DEBUG
    /// Only an offline store can supply a synthetic reader. The controller
    /// builds and publishes its own projection in both paths.
    struct Replay {
        let store: ObjectIdentifier
        let lowPower: Bool
        let wait: @MainActor (Duration) async throws -> Void
        let makeProvider: @MainActor (@escaping SessionMapEmbeddings.Observe) -> SessionMapEmbeddings
        var measure: (@MainActor ([String: [Float]]) -> Void)?
        var visible = false
    }
    @ObservationIgnored var replay: Replay?
    #endif

    private func isReplay(_ store: PoolStore) -> Bool {
        #if DEBUG
        return !store.allowConnections && replay?.store == ObjectIdentifier(store)
        #else
        return false
        #endif
    }

    func accessToken(store: PoolStore) -> Access? {
        Access(store, replay: isReplay(store))
    }

    @discardableResult
    func invalidateAccess(store: PoolStore) -> Bool {
        guard let visit, visit != accessToken(store: store) else { return false }
        clear()
        return true
    }

    func visibilityChanged(_ visible: Bool, store: PoolStore) {
        #if DEBUG
        if isReplay(store), replay?.visible == true {
            setForeground(true)
            return
        }
        #endif
        setForeground(visible)
    }

    func setForeground(_ visible: Bool) {
        guard foreground != visible else { return }
        if visible { foreground = true } else { suspend() }
    }

    /// Stop in-flight work immediately. Keep the published order and its
    /// change watch together while access and every binding remain valid.
    func suspend() {
        guard foreground else { return }
        foreground = false
        revision &+= 1
        progress = nil
        spotlight = nil
        clearPointer()
        recheck = result != nil
    }

    func request(store: PoolStore, sessions: [TaskRecord], rows: MainWindowModel.GridArrangement,
                 model: MainWindowModel) -> Request? {
        guard foreground, choice == .topics, !model.showsArchive,
              model.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Request(store, sessions: sessions, rows: rows, replay: isReplay(store), retry: retry)
    }

    /// A person can retry a failed read or a new installation without
    /// switching views. A missing model never starts a polling loop.
    func retryIfUnavailable() {
        guard foreground, progress?.basis == .unavailable || progress?.basis == .busy else { return }
        retry &+= 1
    }

    // spec[impl session.grid.private]
    private func matches(_ request: Request, store: PoolStore, rows: MainWindowModel.GridArrangement) -> Bool {
        guard request.retry == retry, request.access == accessToken(store: store), request.digests == store.summaries.digestRevision,
              let host = store.daemonFeatures?.host, rows.unplaced == request.unplaced else { return false }
        _ = rows.bindingRevision
        // A hidden wrapper can be rebound during search. Its old subject
        // must not continue to influence the order of the remaining matches.
        let sessions = rows.inputs.query.isEmpty ? rows.layout.sessions : store.gridPresentation.filteredTasks
        var found = 0
        for row in sessions {
            guard let expected = request.members[row.hostIdentity] else { continue }
            guard row.state.isActive, Member(row, host: host) == expected else { return false }
            found += 1
        }
        return found == request.members.count
    }

    /// The renderer, keyboard, menus and drag targets use the same permutation.
    /// Never persist a similarity score or let a filtered subset move a pin.
    func projection(store: PoolStore, rows: MainWindowModel.GridArrangement) -> SessionMap? {
        guard rows.unplaced.count > 1 else { return nil }
        if order == .latest { return rows.latestOrder }
        guard choice == .topics, let result, matches(result.request, store: store, rows: rows) else { return nil }
        return result.map
    }

    struct Key: Equatable {
        struct Entry: Equatable, Identifiable {
            let topic: SessionMap.Topic
            let first: String
            var count: Int
            var id: Int { topic.id }
        }

        fileprivate let request: Request
        let entries: [Entry]
    }

    struct Spotlight: Equatable {
        let id = UUID()
        let first: String
        let topic: Int
    }

    // spec[impl session.grid.topics] spec[impl session.grid.private]
    // Follow the displayed order, including mission membership and search.
    // Do not give a hidden, manually placed or unembedded row a topic.
    func key(store: PoolStore, model: MainWindowModel) -> Key? {
        guard choice == .topics, let result, !model.showsArchive else { return nil }
        let sections = model.gridSections(store, rows: model.gridDocument(store))
        guard let map = sections.sessionMap else { return nil }
        var entries: [Key.Entry] = []
        for task in sections.layout.sessions {
            guard let topic = map.subject(for: task.hostIdentity), !store.pendingDispatches.hides(task) else { continue }
            if let index = entries.firstIndex(where: { $0.id == topic.id }) {
                entries[index].count += 1
            } else {
                entries.append(.init(topic: topic, first: task.hostIdentity, count: 1))
            }
        }
        return entries.isEmpty ? nil : Key(request: result.request, entries: entries)
    }

    func show(_ entry: Key.Entry, in displayed: Key, store: PoolStore, model: MainWindowModel) {
        guard let current = key(store: store, model: model), current == displayed, current.entries.contains(entry) else { return }
        spotlight = Spotlight(first: entry.first, topic: entry.id)
    }

    func endSpotlight(_ expected: Spotlight) {
        if spotlight == expected { spotlight = nil }
    }

    // Only the key follows the pointer. Recycled cells can receive an exit
    // after a new cell has already reported its entry.
    func point(at id: String, topic: Int) {
        guard choice == .topics, result?.map.topic(for: id) == topic else { return }
        pointedSession = id
        if pointedTopic != topic { pointedTopic = topic }
    }

    func clearPointer(leaving id: String? = nil) {
        guard let pointedSession, id == nil || id == pointedSession else { return }
        self.pointedSession = nil
        pointedTopic = nil
    }

    /// A reader or hover card can outlive the cell that opened it. Match
    /// its session binding and the current grid before reusing a colour.
    func topic(for task: TaskRecord, store: PoolStore, model: MainWindowModel) -> Int? {
        subject(for: task, store: store, model: model)?.id
    }

    func subject(for task: TaskRecord, store: PoolStore, model: MainWindowModel) -> SessionMap.Topic? {
        guard choice == .topics, !model.showsArchive, let result,
              let topic = result.map.subject(for: task.hostIdentity),
              let host = store.daemonFeatures?.host, let member = Member(task, host: host),
              member == result.request.members[task.hostIdentity],
              matches(result.request, store: store, rows: model.gridDocument(store)) else { return nil }
        return topic
    }

    // spec[impl session.grid.basis]
    func basis(store: PoolStore, rows: MainWindowModel.GridArrangement) -> Basis {
        if order == .latest { return .latest }
        if projection(store: store, rows: rows) != nil { return .learned }
        guard choice == .topics, foreground, let progress, matches(progress.request, store: store, rows: rows) else { return .local }
        return progress.basis
    }

    func clear() {
        revision &+= 1
        spotlight = nil
        clearPointer()
        if result != nil { result = nil }
        if progress != nil { progress = nil }
        provider = nil
        watch = nil
        visit = nil
        recheck = false
    }

    private func engine(_ store: PoolStore) -> SessionMapEmbeddings {
        if let provider { return provider }
        let observe: SessionMapEmbeddings.Observe = { [weak cache = store.summaries] batch, rows in
            cache?.observeMapRead(batch, rows)
        }
        #if DEBUG
        if isReplay(store), let replay {
            let engine = replay.makeProvider(observe)
            provider = engine
            return engine
        }
        #endif
        let engine = SessionMapEmbeddings(lowPower: { ProcessInfo.processInfo.isLowPowerModeEnabled }, observe: observe)
        provider = engine
        return engine
    }

    private func wait(_ delay: Duration, store: PoolStore) async throws {
        #if DEBUG
        if isReplay(store), let replay { return try await replay.wait(delay) }
        #endif
        try await Task.sleep(for: delay)
    }

    private func lowPower(_ store: PoolStore) -> Bool {
        #if DEBUG
        if isReplay(store), let replay { return replay.lowPower }
        #endif
        return ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// spec[impl session.grid.fallback] spec[impl session.grid.foreground]
    /// The model, reader and their caches belong to one local access scope.
    /// The user can always browse the synchronous project and title groups.
    func resolve(_ request: Request?, store: PoolStore, model: MainWindowModel) async {
        guard !Task.isCancelled else { return }
        guard let request else {
            if choice == .projects || accessToken(store: store) != visit || model.showsArchive ||
                (foreground && choice == .topics && model.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                clear()
            } else {
                revision &+= 1
                progress = nil
            }
            return
        }
        guard request.access == accessToken(store: store), foreground, choice == .topics else { return }
        if request.access != visit { clear() }
        visit = request.access
        let reuse = result?.request == request
        if reuse && !recheck { return }
        revision &+= 1
        let started = revision
        let current: @MainActor @Sendable () -> Bool = {
            guard started == self.revision, !Task.isCancelled, self.foreground, self.choice == .topics,
                  self.isReplay(store) || NSApp?.isActive == true, !model.showsArchive,
                  model.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            return self.matches(request, store: store, rows: model.gridDocument(store))
        }
        guard current() else { return }
        if !reuse {
            // Replacing the watch retires its result even if the old set
            // returns while a different read is in flight.
            result = nil
            let watcher = SessionSummaryCache.MapWatch(host: request.access.host,
                selections: Set(request.members.values.map(\.selection)))
            watcher.accessChanged = { [weak self] store in self?.invalidateAccess(store: store) ?? false }
            watch = watcher
            store.summaries.mapWatch = watcher
        }
        progress = (request, .loading)
        let energySaving = lowPower(store)
        do {
            try await wait(energySaving ? .milliseconds(1_200) : .milliseconds(480), store: store)
            guard current() else { return }
            let live = store.gridPresentation.filteredTasks.filter { request.members[$0.hostIdentity] != nil }
                .sorted { $0.createdAtSecs > $1.createdAtSecs || ($0.createdAtSecs == $1.createdAtSecs && $0.hostIdentity < $1.hostIdentity) }
            guard live.count == request.members.count else { return }
            let engine = engine(store)
            // A reserved foreground slot wins every time. The final check
            // reaches beyond the native model's 150-second idle eviction.
            var delays = [1, 4, 15, 45, 95].makeIterator()
            var retriedTimeout = false
            while current() {
                do {
                    let snapshot = try await engine.snapshot(for: live, features: store.daemonFeatures, isCurrent: current)
                    guard current() else { return }
                    let map = try await Self.project(live.map(\.hostIdentity), snapshot: snapshot)
                    guard current() else { return }
                    // spec[impl session.grid.embeddings] spec[impl session.grid.avatar]
                    // Freeze fallback slots before filtering, retaining the same
                    // topic for each mapped identity at every window size.
                    let fallback = model.gridDocument(store).layout.sessions.filter { request.members[$0.hostIdentity] != nil }
                    let projected = map.map { $0.projected(onto: fallback) }
                    // Recheck access, bindings and chapters on every return. An
                    // unchanged result needn't move the cards a second time.
                    if !reuse || result?.map != projected {
                        result = projected.map { (request, $0) }
                    }
                    recheck = false
                    if let map {
                        progress = nil
                        if !reuse, model.selection != nil { model.revealsSelection = true }
                        #if DEBUG
                        if isReplay(store) { replay?.measure?(snapshot.vectors) }
                        #endif
                        if store.allowConnections && !reuse {
                            let counts = "embedded=\(map.embeddingCount) topics=\(map.topicCount)"
                            store.recorder.record(event: "session_map", detail: "\(counts) low_power=\(energySaving)")
                        }
                    } else {
                        progress = (request, .unavailable)
                    }
                    return
                } catch let error as URLError where error.code == .timedOut && !retriedTimeout {
                    guard current() else { return }
                    retriedTimeout = true
                    progress = (request, .loading)
                    try await wait(.seconds(2), store: store)
                } catch LocalLLMRouter.BackgroundEmbeddingError.busy {
                    guard current() else { return }
                    progress = (request, .busy)
                    guard let delay = delays.next() else { return }
                    try await wait(.seconds(delay), store: store)
                }
            }
        } catch {
            guard current() else { return }
            result = nil
            provider = nil
            progress = (request, .unavailable)
        }
    }

    @concurrent private static func project(_ ids: [String], snapshot: SessionMapEmbeddings.Snapshot) async throws -> SessionMap? {
        try SessionMap.semanticOrder(ids, vectors: snapshot.vectors)?.named(with: snapshot.documents)
    }
}
