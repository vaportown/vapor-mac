// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// One reader shared by the grid, the menu, and the selected session. Only the
/// visible rows can hold a chapter body. A grid search can also use the titles
/// of up to one batch of previously visible rows until the filter closes.
@MainActor @Observable
final class SessionSummaryCache {
    typealias Read = (SessionSummaryRequest) async throws -> Data
    typealias Wait = (Duration) async throws -> Void
    typealias Instant = ContinuousClock.Instant
    private static let lifetime: Duration = .seconds(4)
    private static let interval: Duration = .seconds(20)
    private static let maxReads = 16

    struct Grid: Equatable {
        let archived: Bool
        let filtering: Bool
    }

    private struct Surface {
        let visible: Set<String>
        let grid: Grid?
        let candidates: Set<String>
    }

    private struct Title: Equatable {
        let host: String
        let selection: SessionSummaryRequest.Selection
        let text: String?

        init(_ row: SessionSummary) {
            host = row.hostID
            selection = row.selection
            text = row.chapter.title
        }

        func matches(_ task: TaskRecord) -> Bool {
            SessionSummaryRequest.Selection(task, host: host) == selection
        }
    }

    // Retain only identifiers between reads, including after preview expiry.
    // The enclosing plan binds each task to its host, wrapper, and native session.
    private struct Publication: Equatable {
        let turn: Int
        let digest: Bool
        let latest: Int
        let exchange: Data

        init?(_ row: SessionSummary) {
            guard let pending = row.pendingFrom else { return nil }
            turn = pending
            digest = row.hasDigest
            latest = row.latest.turn
            exchange = Data(row.latest.exchangeID.utf8)
        }
    }

    private struct Plan: Equatable {
        let requests: [SessionSummaryRequest]
        let visible: Set<String>
        let filtering: Bool
        let revisions: [String: Revision]

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.visible == rhs.visible, lhs.filtering == rhs.filtering, lhs.revisions == rhs.revisions else { return false }
            if lhs.requests == rhs.requests { return true }
            // One host, one selection per task. A live headline can reorder the
            // menu across batch boundaries without changing any reader binding.
            guard lhs.requests.first?.hostID == rhs.requests.first?.hostID,
                  Set(lhs.requests.flatMap(\.replyIDs)) == Set(rhs.requests.flatMap(\.replyIDs)) else { return false }
            let bindings = Dictionary(uniqueKeysWithValues: lhs.requests.flatMap(\.tasks).map { ($0.taskID, $0) })
            return rhs.requests.allSatisfy { $0.tasks.allSatisfy { bindings[$0.taskID] == $0 } }
        }

        struct Revision: Equatable {
            let state: TaskState
            let updated: UInt64
        }
    }

    // A lease or usage update can publish the same session list many times.
    // Keep only the revision and access inputs, never a second copy of the rows.
    private struct Inputs: Equatable {
        let sessions: SessionListRevision
        let selected: Data?
        let host: Data?
        let features: [String]?
    }

    @ObservationIgnored private var surfaces: [UUID: Surface] = [:]
    @ObservationIgnored private var planned: Inputs?
    @ObservationIgnored private var plan: Plan?
    @ObservationIgnored private var recheck: (at: Instant, early: Bool)?
    @ObservationIgnored private var readerCheckAt: Instant?
    private var readerRevision: UInt64 = 0
    @ObservationIgnored private(set) var refresh: Task<Void, Never>?
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let wait: Wait
    @ObservationIgnored private let now: () -> Instant
    @ObservationIgnored private let sleepUntil: (Instant) async throws -> Void
    @ObservationIgnored private var deadlines: [String: Instant] = [:]
    @ObservationIgnored private(set) var expiry: Task<Void, Never>?
    // Each row observes its own slot, including an empty one. A publication,
    // withdrawal, or preview expiry elsewhere must leave this row alone.
    @ObservationIgnored private var values: [String: SessionSummary] = [:]
    private subscript(row id: String) -> SessionSummary? {
        access(keyPath: \.[row: id])
        return values[id]
    }

    private var rows: [String: SessionSummary] {
        get { values }
        set {
            for id in Set(values.keys).union(newValue.keys) where values[id] != newValue[id] {
                withMutation(keyPath: \.[row: id]) { values[id] = newValue[id] }
            }
        }
    }
    private(set) var titleRevision = UUID()
    // A scroll may drop every visible row. Compare later reads (including
    // misses) with the bounded set the map actually read. The map owns the
    // watch, which holds only change tokens, never offscreen summary text.
    @MainActor final class MapWatch {
        let host: Data
        let selections: Set<SessionSummaryRequest.Selection>
        var tokens: [SessionSummaryRequest.Selection: Int] = [:]
        var accessChanged: ((PoolStore) -> Bool)?

        init(host: Data, selections: Set<SessionSummaryRequest.Selection>) {
            self.host = host
            self.selections = selections
        }
    }
    @ObservationIgnored weak var mapWatch: MapWatch?
    private(set) var digestRevision = UUID()
    private(set) var mapAccessRevision: UInt64 = 0

    func observeMapRead(_ request: SessionSummaryRequest, _ loaded: [SessionSummary]) {
        guard let watch = mapWatch, watch.host == Data(request.hostID.utf8) else { return }
        var changed = false
        for selection in request.tasks where watch.selections.contains(selection) {
            let row = loaded.first { $0.selection == selection }
            let token = (row.map(SessionMapEmbeddings.generatedInputs) ?? []).hashValue
            if let prior = watch.tokens.updateValue(token, forKey: selection), prior != token { changed = true }
        }
        if changed { digestRevision = UUID() }
    }
    private var titles: [String: Title] = [:] {
        didSet { if oldValue != titles { titleRevision = UUID() } }
    }

    init(read: @escaping Read = SessionSummaryCache.readBatch,
         wait: @escaping Wait = { try await Task.sleep(for: $0) },
         now: @escaping () -> Instant = { .now },
         sleepUntil: @escaping (Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) }) {
        self.read = read
        self.wait = wait
        self.now = now
        self.sleepUntil = sleepUntil
    }

    // The CLI can finish after a scroll has cancelled its request.
    @concurrent static func decode(_ data: Data, for request: SessionSummaryRequest) async throws -> [SessionSummary] {
        try Task.checkCancellation()
        return try request.read(data)
    }

    // Keep the per-conversation hashes off the main actor in both directions.
    @concurrent static func readBatch(_ request: SessionSummaryRequest) async throws -> Data {
        try Task.checkCancellation()
        let input = try JSONEncoder().encode(request)
        try Task.checkCancellation()
        return try await CloudHostLinker.runInstalledCLI(arguments: ["history", "session-summaries", "--query-stdin"],
            input: input, endpoint: .defaultLocal, timeout: .seconds(45))
    }

    func summary(_ task: TaskRecord) -> SessionSummary? {
        guard let row = self[row: task.id], row.matches(task) else { return nil }
        // The main actor may have been busy when the expiry timer fired.
        if let deadline = deadlines[task.id], now() >= deadline { return row.withoutPreview() }
        return row
    }

    /// Expiration must not wait for the next helper reply. One timer covers
    /// every visible batch. It captures neither the original nor the response.
    private func scheduleExpiry() {
        expiry?.cancel()
        expiry = nil
        guard let next = deadlines.values.min() else { return }
        expiry = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(next) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.expire(through: self.now())
            self.scheduleExpiry()
        }
    }

    private func expire(through cutoff: Instant? = nil) {
        guard !deadlines.isEmpty else { return }
        var updated = rows
        for (id, deadline) in deadlines where cutoff.map({ deadline <= $0 }) ?? true {
            deadlines[id] = nil
            updated[id] = updated[id]?.withoutPreview()
        }
        if updated != rows { rows = updated }
    }

    func chapterTitle(_ task: TaskRecord) -> String? {
        guard let title = titles[task.id], title.matches(task) else { return nil }
        return title.text
    }

    func setVisible(_ ids: Set<String>, in surface: UUID, grid: Grid? = nil) {
        planned = nil
        var candidates: Set<String> = []
        if let grid, grid.filtering, let previous = surfaces[surface], previous.grid?.archived == grid.archived {
            candidates = previous.candidates
            let room = SessionSummaryRequest.limit - candidates.count
            if room > 0 {
                candidates.formUnion(previous.visible.subtracting(candidates).sorted().prefix(room))
            }
        }
        surfaces[surface] = ids.isEmpty && candidates.isEmpty ? nil : Surface(visible: ids, grid: grid, candidates: candidates)
    }

    /// Cells need to notice changes to chapter access without observing
    /// every task, lease, and meter refresh on this Mac.
    struct AccessScope: Equatable {
        let available: Bool
        let selected: Data?

        func allows(_ host: String?) -> Bool {
            available && (selected == nil || selected == host.map { Data($0.utf8) })
        }
    }

    private(set) var accessScope = AccessScope(available: false, selected: nil)

    func update(store: PoolStore, force: Bool = false) {
        let current = AccessScope(available: store.isConnected && !store.state.subscriptionRequired,
                                  selected: store.state.selectedHostId.map { Data($0.utf8) })
        if accessScope != current { accessScope = current }
        // spec[impl session.grid.private]
        // A reader can lose and regain the same host between two frames, or
        // while the grid is hidden. Retire the visit before the next draw.
        if mapWatch?.accessChanged?(store) == true {
            mapWatch = nil
            mapAccessRevision &+= 1
        }
        guard !surfaces.isEmpty || plan != nil || readerCheckAt != nil else { return }
        update(local: store.canReadLocalChapters, features: store.daemonFeatures, state: store.state, force: force)
    }

    /// Returns true when we reconsidered the requests, even if the same read can continue.
    @discardableResult
    func update(local: Bool, features: DaemonFeatures?, state: PoolState, force: Bool = false) -> Bool {
        let inputs = Inputs(sessions: state.sessionListRevision, selected: state.selectedHostId.map { Data($0.utf8) },
                            host: features?.host.map { Data($0.utf8) }, features: features?.features)
        guard force || !local || inputs != planned else { return false }
        update(local: local, features: features, tasks: local ? state.filteredTasks : [], force: force)
        // A search can admit a new candidate when a chapter title arrives.
        if local, plan?.filtering != true { planned = inputs }
        return true
    }

    /// An open reader can recover after a timeout even when its compact
    /// summary stays the same. Hidden sessions do not launch history reads.
    struct ReaderCheck {
        let revision: UInt64
        let eligible: Bool
    }

    func readerCheck(for id: String, active: Bool) -> ReaderCheck {
        ReaderCheck(revision: readerRevision, eligible: active && readerCheckAt != nil &&
            surfaces.values.contains { $0.visible.contains(id) })
    }

    // spec[impl session.grid.activity] spec[impl session.summary.generated+2]
    /// A host can publish or withdraw a chapter without changing its session.
    /// Reuse the foreground clock and visible batches, including prior misses.
    func recheckIfDue(while active: @escaping () -> Bool) {
        if let readerCheckAt, now() >= readerCheckAt, active() {
            self.readerCheckAt = now().advanced(by: Self.interval)
            readerRevision &+= 1
        }
        guard let recheck, now() >= recheck.at, let plan, !plan.visible.isEmpty, active() else { return }
        load(plan, allowEarlyCheck: !recheck.early, while: active)
    }

    /// Recheck on connection, visibility, or session changes.
    func update(local: Bool, features: DaemonFeatures?, tasks: [TaskRecord], force: Bool = false) {
        planned = nil
        let visible = Set(surfaces.values.flatMap(\.visible))
        let candidates = Set(surfaces.values.flatMap(\.candidates))
        if local, !visible.isEmpty, let features, features.features.contains("history-chapters-v1") {
            if readerCheckAt == nil { readerCheckAt = now().advanced(by: Self.interval) }
        } else {
            readerCheckAt = nil
        }
        let next: Plan? = {
            guard local, let features, let host = features.host else { return nil }
            var selected: [SessionSummaryRequest.Row] = []
            var revisions: [String: Plan.Revision] = [:]
            var onScreen: Set<String> = []
            for task in tasks {
                let identity = task.hostIdentity
                let shown = visible.contains(identity)
                let required: SessionSummaryRequest.Selection?
                if shown {
                    required = nil
                } else {
                    // A search can start before the first title arrives. Skip
                    // unconfirmed candidates before building their bindings.
                    guard candidates.contains(identity), let title = titles[task.id], title.host == host,
                          title.text != nil, title.selection.canReadBatch(on: features) else { continue }
                    required = title.selection
                }
                guard let row = SessionSummaryRequest.Row(task, host: host, visible: shown),
                      row.selection.canReadBatch(on: features) else { continue }
                // A reference cannot grant access to a new host, wrapper, or conversation.
                if let required, required != row.selection { continue }
                if shown { onScreen.insert(task.id) }
                guard revisions[task.id] == nil else { return nil }
                // Coalesce public activity while reflecting state transitions immediately.
                let time = task.state == .working ? task.updatedAtSecs / 20 : task.updatedAtSecs
                revisions[task.id] = Plan.Revision(state: task.state, updated: time)
                selected.append(row)
            }
            guard !selected.isEmpty else { return nil }
            let limit = SessionSummaryRequest.limit
            var requests: [SessionSummaryRequest] = []
            for index in stride(from: 0, to: selected.count, by: limit) {
                let batch = selected[index...].prefix(limit)
                guard let request = SessionSummaryRequest(rows: batch, features: features, local: local) else { return nil }
                requests.append(request)
            }
            return Plan(requests: requests, visible: onScreen, filtering: !candidates.isEmpty, revisions: revisions)
        }()
        guard force || next != plan else { return }
        refresh?.cancel()
        refresh = nil
        recheck = nil
        expiry?.cancel()
        expiry = nil
        expire()
        let previous = plan
        plan = next
        guard let next else {
            if !rows.isEmpty { rows = [:] }
            if !titles.isEmpty { titles = [:] }
            return
        }

        // A new native conversation under the same wrapper also loses the old
        // text immediately. The cancelled task stays cancelled across A -> B -> A.
        let retained = titles.filter { _, title in
            next.requests.contains { request in
                request.hostID == title.host && request.tasks.contains(title.selection)
            }
        }
        if retained != titles { titles = retained }
        let replies = Set(next.requests.flatMap(\.replyIDs))
        let shown = rows.filter { id, row in
            next.visible.contains(id) && retained[id] != nil && (row.replyExcerpt == nil || replies.contains(id))
        }
        if shown != rows { rows = shown }
        // The wrapper can report an empty prompt before Trail sees the final
        // reply. Give that transition one early foreground check on the shared
        // clock. A burst of activity while working needs no extra reader.
        let completed = replies.filter { id in
            previous?.revisions[id]?.state == .working && next.revisions[id]?.state == .idle
        }
        load(next, completed: completed)
    }

    private func load(_ next: Plan, completed: Set<String> = [], allowEarlyCheck: Bool = true,
                      while allowed: @escaping () -> Bool = { true }) {
        recheck = nil
        refresh = Task { [weak self, read, wait, now] in
            // Match the terminal's interval after all batches and preview reads
            // settle. A cancelled read must never arm a replacement visit.
            var early = false
            defer {
                if !Task.isCancelled {
                    self?.recheck = (now().advanced(by: early ? .seconds(2) : Self.interval), early)
                }
            }
            typealias Batch = (request: SessionSummaryRequest, witnessed: [String: Publication], publicationOnly: Bool)
            var batch = next.requests.map { Batch($0, [:], false) }
            for attempt in 0..<Self.maxReads {
                do { try await wait(attempt == 0 ? .milliseconds(140) : .seconds(2)) } catch { return }
                var pending: [Batch] = []
                for (request, witnessed, publicationOnly) in batch {
                    guard !Task.isCancelled, self?.plan == next, allowed() else { return }
                    // Start the clock at issue time. A slow response cannot
                    // renew permission for a preview the host has withdrawn.
                    let deadline = now().advanced(by: Self.lifetime)
                    let loaded: [SessionSummary]
                    do {
                        let data = try await read(request)
                        loaded = try await Self.decode(data, for: request)
                        if allowEarlyCheck, !early,
                           loaded.count < request.tasks.count || (attempt == 0 && !completed.isEmpty),
                           request.tasks.contains(where: { selection in
                            let id = selection.taskID
                            guard next.visible.contains(id) else { return false }
                            let finished = attempt == 0 && completed.contains(id)
                            let shown = self?.rows[id]
                            guard finished || shown?.hasDigest == true else { return false }
                            // A verified row can disappear during publication.
                            // Clear it now and check once on the foreground clock.
                            guard let received = loaded.first(where: { $0.taskID == id }) else { return true }
                            // A read of the previous turn can also beat indexing.
                            guard finished, let shown else { return false }
                            return received.showsSameTurn(as: shown)
                        }) {
                            early = true
                        }
                    } catch {
                        // Failed refreshes cannot leave a previously permitted excerpt visible.
                        loaded = []
                    }
                    guard let self, !Task.isCancelled, self.plan == next else { return }
                    var updated = self.rows
                    var admitted = self.titles
                    for selection in request.tasks {
                        updated[selection.taskID] = nil
                        admitted[selection.taskID] = nil
                        self.deadlines[selection.taskID] = nil
                    }
                    let timely = !publicationOnly && now() < deadline
                    var active: [String: Publication] = [:]
                    var awaitPublication = false
                    for row in loaded {
                        admitted[row.taskID] = Title(row)
                        guard next.visible.contains(row.taskID) else { continue }
                        updated[row.taskID] = timely ? row : row.withoutPreview()
                        guard !publicationOnly, let receipt = Publication(row) else { continue }
                        if row.pendingTurn != nil {
                            // A late reply may signal work in progress. Keep
                            // following it without displaying an expired original.
                            active[row.taskID] = receipt
                            if timely { self.deadlines[row.taskID] = deadline }
                        } else if witnessed[row.taskID] == receipt {
                            // Inference ends before accounting and publication.
                            // Allow one more batch without renewing the original.
                            awaitPublication = true
                        }
                    }
                    self.observeMapRead(request, loaded)
                    if admitted != self.titles { self.titles = admitted }
                    if updated != self.rows { self.rows = updated }
                    self.scheduleExpiry()
                    if !active.isEmpty || awaitPublication {
                        pending.append((request, active, active.isEmpty))
                    }
                }
                if pending.isEmpty { return }
                batch = pending
            }
            // A preview is permission to display original text during a read,
            // never to cache the original indefinitely if the helper stalls.
            guard let self, !Task.isCancelled, self.plan == next else { return }
            self.expire()
            self.scheduleExpiry()
        }
    }

    func installFixture(_ values: [SessionSummary], store: PoolStore) {
        guard !store.allowConnections else { return }
        rows = Dictionary(uniqueKeysWithValues: values.map { ($0.taskID, $0) })
        titles = rows.mapValues(Title.init)
    }
}

extension PoolStore {
    var canReadLocalChapters: Bool {
        allowConnections && usesManagedHostEndpoint && sessionsLoaded
            && summaries.accessScope.allows(daemonFeatures?.host) && (isMainWindowOpen || isPopoverOpen)
    }

    func display(_ task: TaskRecord) -> SessionDisplay {
        let local = !allowConnections || canReadLocalChapters
        return SessionDisplay(task, summary: local ? summaries.summary(task) : nil,
                              current: !allowConnections || (sessionsLoaded && summaries.accessScope.available))
    }
}
