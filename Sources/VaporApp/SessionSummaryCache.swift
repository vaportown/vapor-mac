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
    private static let gridDelay: Duration = .milliseconds(140)

    struct Grid: Equatable {
        let archived: Bool
        let filtering: Bool
    }

    private struct Surface {
        let visible: Set<String>
        let reading: Bool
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

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.selection == rhs.selection && SessionIdentity.same(lhs.host, rhs.host)
                && SessionIdentity.same(lhs.text, rhs.text)
        }
    }

    // Retain only identifiers between reads, including after preview expiry.
    // The enclosing plan binds each task to its host, wrapper, and native session.
    private struct Publication: Equatable {
        let turn: Int
        let digest: Bool
        let latest: Int
        let exchange: Data
        let aligned: Bool

        init?(_ row: SessionSummary) {
            if let pending = row.pendingFrom {
                turn = pending
            } else if !row.hasDigest, let reply = row.replyTurn, reply.turn == 1 {
                // Inference can end before the first digest is published.
                // Its indexed reply has no pending_from. Only a matching
                // preview witnessed in this read can trigger one final check.
                turn = reply.turn
            } else {
                return nil
            }
            digest = row.hasDigest
            latest = row.latest.turn
            exchange = Data(row.latest.exchangeID.utf8)
            aligned = row.pendingTurn?.turn != row.latest.turn ||
                SessionIdentity.same(row.pendingTurn?.exchangeID, row.latest.exchangeID)
        }
    }

    private struct Plan: Equatable {
        let requests: [SessionSummaryRequest]
        let reader: String?
        let visible: Set<String>
        let requiresFullList: Bool
        let revisions: [String: Revision]

        func sameReader(as other: Plan?) -> Bool {
            guard let reader, reader == other?.reader else { return false }
            return revisions[reader] == other?.revisions[reader] && requests.first == other?.requests.first
        }

        private var bindings: [String: SessionSummaryRequest.Selection] {
            Dictionary(uniqueKeysWithValues: requests.flatMap(\.tasks).map { ($0.taskID, $0) })
        }

        // Visibility changes can replace a plan before its first batch starts.
        // Keep an unread binding eligible across that replacement. A regular
        // refresh or a reordered grid gives no extra retry to an existing row.
        func firstReplies(_ ids: Set<String>, since previous: Plan?, unread: Set<String>) -> Set<String> {
            guard !ids.isEmpty, let previous,
                  SessionIdentity.same(previous.requests.first?.hostID, requests.first?.hostID) else { return ids }
            guard previous.requests != requests else { return unread.intersection(ids) }
            let seen = Set(previous.requests.flatMap(\.replyIDs)).subtracting(unread)
            let prior = previous.bindings
            var pending = ids
            for request in requests {
                for row in request.tasks where seen.contains(row.taskID) && prior[row.taskID] == row {
                    pending.remove(row.taskID)
                }
            }
            return pending
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.reader == rhs.reader else { return false }
            guard lhs.visible == rhs.visible, lhs.requiresFullList == rhs.requiresFullList, lhs.revisions == rhs.revisions else { return false }
            if lhs.requests == rhs.requests { return true }
            // One host, one selection per task. A live headline can reorder the
            // menu across batch boundaries without changing any reader binding.
            guard lhs.requests.first?.hostID == rhs.requests.first?.hostID,
                  Set(lhs.requests.flatMap(\.replyIDs)) == Set(rhs.requests.flatMap(\.replyIDs)) else { return false }
            let bindings = lhs.bindings
            return rhs.requests.allSatisfy { $0.tasks.allSatisfy { bindings[$0.taskID] == $0 } }
        }

        struct Revision: Equatable {
            let state: TaskState
            let updated: UInt64

            init(_ task: TaskRecord) {
                state = task.state
                updated = state == .working ? task.updatedAtSecs / 20 : task.updatedAtSecs
            }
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
    private typealias Recheck = (at: Instant, early: Bool, partial: PartialRead?)
    @ObservationIgnored private var recheck: Recheck?
    @ObservationIgnored private var readerRecheck: Recheck?
    @ObservationIgnored private var debouncing: PartialRead?
    @ObservationIgnored private var unreadReplies: Set<String> = []
    @ObservationIgnored private var readerCheckAt: Instant?
    @ObservationIgnored private var earliestRead: Instant?
    // The selected History reader observes both edges of a check. A result
    // with the same head does not otherwise notify the Retry button.
    private var readingNow: ConversationRead?
    private enum ReaderStart { case ordinary, opening, completion }
    @ObservationIgnored private var readerStart: ReaderStart?
    private var readerRevision: UInt64 = 0
    private var readerVisit: UInt64 = 0
    struct Refresh {
        fileprivate var reader: Task<Void, Never>?
        fileprivate var grid: Task<Void, Never>?

        var isCancelled: Bool { reader?.isCancelled == true || grid?.isCancelled == true }
        var value: Void {
            get async {
                await reader?.value
                await grid?.value
            }
        }

        fileprivate func cancel() {
            reader?.cancel()
            grid?.cancel()
        }
    }

    @ObservationIgnored private(set) var refresh: Refresh?
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let wait: Wait
    @ObservationIgnored private let now: () -> Instant
    @ObservationIgnored private let sleepUntil: (Instant) async throws -> Void
    @ObservationIgnored private var deadlines: [String: Instant] = [:]
    @ObservationIgnored private(set) var expiry: Task<Void, Never>?
    // Each row observes its own slot, including an empty one. A publication,
    // withdrawal, or preview expiry elsewhere must leave this row alone.
    @ObservationIgnored private var values: [String: SessionGridSummary] = [:]
    // A row can be withdrawn and republished between display callbacks.
    // Revoke any retired address synchronously, before publishing the row.
    @ObservationIgnored private let readers = NSHashTable<SessionPassages>.weakObjects()

    func trackPassages(_ passages: SessionPassages) {
        readers.add(passages)
    }

    private subscript(row id: String) -> SessionGridSummary? {
        access(keyPath: \.[row: id])
        return values[id]
    }

    // A corrected destination can compare equal under Unicode normalization.
    // Compare the source of each actionable passage before skipping a publish.
    // spec[impl markdown.source.utf8]
    private static func unchanged(_ old: SessionSummary?, _ next: SessionSummary?) -> Bool {
        guard old == next else { return false }
        guard let old, let next else { return true }
        return SessionIdentity.same(old.hostID, next.hostID)
            && SessionIdentity.same(old.chapter.title, next.chapter.title)
            && SessionIdentity.same(old.chapter.summary, next.chapter.summary)
            && SessionIdentity.same(old.latest.exchangeID, next.latest.exchangeID)
            && SessionIdentity.same(old.latest.summary, next.latest.summary)
            && SessionIdentity.same(old.pendingTurn?.exchangeID, next.pendingTurn?.exchangeID)
            && SessionIdentity.same(old.pendingTurn?.request, next.pendingTurn?.request)
            && SessionIdentity.same(old.pendingTurn?.response, next.pendingTurn?.response)
            && SessionIdentity.same(old.replyTurn?.exchangeID, next.replyTurn?.exchangeID)
            && SessionIdentity.same(old.replyExcerpt, next.replyExcerpt)
    }

    private var rows: [String: SessionGridSummary] {
        get { values }
        set {
            let readers = readers.allObjects
            for id in Set(values.keys).union(newValue.keys) where !Self.unchanged(values[id]?.summary, newValue[id]?.summary) {
                // A manual retry belongs to one visible head. Even a withdrawal
                // and identical replacement before the next frame retire it.
                if plan?.reader == id { readerVisit &+= 1 }
                for reader in readers where reader.taskID == id {
                    reader.replacing(values[id]?.summary, with: newValue[id]?.summary)
                }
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

    // Hand the existing decoder only the requested rows. The CLI can finish
    // after a scroll, a withdrawal, or the original reply's deadline.
    private func previousRows(_ request: SessionSummaryRequest) -> [String: SessionGridSummary] {
        guard !Task.isCancelled else { return [:] }
        var prior = [String: SessionGridSummary]()
        let instant = now()
        for selection in request.tasks {
            let id = selection.taskID
            guard let entry = values[id] else { continue }
            prior[id] = deadlines[id].map { $0 <= instant } == true ? entry.withoutPreview() : entry
        }
        return prior
    }

    @concurrent static func decode(_ data: Data, for request: SessionSummaryRequest,
                                   previous: [String: SessionGridSummary] = [:], visible: Set<String>? = nil,
                                   timely: Bool = true, final: Set<String> = []) async throws -> [SessionGridSummary] {
        try Task.checkCancellation()
        return try request.read(data).map { row in
            try Task.checkCancellation()
            return SessionGridSummary(row, replacing: previous[row.taskID],
                                      visible: visible?.contains(row.taskID) ?? true,
                                      includePreview: timely && !final.contains(row.taskID))
        }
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
        gridSummary(task)?.summary
    }

    func gridSummary(_ task: TaskRecord) -> SessionGridSummary? {
        guard let row = self[row: task.id], row.summary.matches(task) else { return nil }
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

    private func expire(through cutoff: Instant? = nil, only ids: Set<String>? = nil) {
        guard !deadlines.isEmpty else { return }
        var updated = rows
        for (id, deadline) in deadlines where cutoff.map({ deadline <= $0 }) ?? true {
            guard ids?.contains(id) != false else { continue }
            deadlines[id] = nil
            updated[id] = updated[id]?.withoutPreview()
        }
        if updated != rows { rows = updated }
    }

    func chapterTitle(_ task: TaskRecord) -> String? {
        guard let title = titles[task.id], title.matches(task) else { return nil }
        return title.text
    }

    func setVisible(_ ids: Set<String>, in surface: UUID, grid: Grid? = nil, reading: Bool = false) {
        planned = nil
        var candidates: Set<String> = []
        if let grid, grid.filtering, let previous = surfaces[surface], previous.grid?.archived == grid.archived {
            candidates = previous.candidates
            let room = SessionSummaryRequest.limit - candidates.count
            if room > 0 {
                candidates.formUnion(previous.visible.subtracting(candidates).sorted().prefix(room))
            }
        }
        surfaces[surface] = ids.isEmpty && candidates.isEmpty ? nil
            : Surface(visible: ids, reading: reading && grid == nil, grid: grid, candidates: candidates)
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
        // One identity-preserving event cannot add or remove another row's
        // permission. Keep a visible read alive when an unrelated tool ticks.
        if local, !force, let planned, planned.selected == inputs.selected,
           planned.host == inputs.host, planned.features == inputs.features,
           let changed = state.changedSession(since: planned.sessions),
           canKeepPlan(after: changed, features: features) {
            self.planned = inputs
            return false
        }
        update(local: local, features: features, tasks: local ? state.filteredTasks : [], force: force)
        // Reconsider search candidates and duplicate task IDs on every update.
        if local, plan?.requiresFullList != true { planned = inputs }
        return true
    }

    private func canKeepPlan(after task: TaskRecord, features: DaemonFeatures?) -> Bool {
        guard let plan, !plan.requiresFullList else { return false }
        guard surfaces.values.contains(where: { $0.visible.contains(task.hostIdentity) }) else { return true }
        guard let host = features?.host, plan.visible.contains(task.id),
              plan.revisions[task.id] == Plan.Revision(task),
              let row = SessionSummaryRequest.Row(task, host: host, visible: true) else { return false }
        return plan.requests.contains { $0.tasks.contains(row.selection) }
    }

    /// An open reader can recover after a timeout even when its compact
    /// summary stays the same. Hidden sessions do not launch history reads.
    struct ReaderCheck {
        let revision: UInt64
        let eligible: Bool
        // Scope a manual lookup and its result to the visible summary, even
        // when a replacement uses the same turn number and wording.
        var visit: UInt64 = 0
        // Continue history only after confirming the same head or absence.
        // A publication or withdrawal starts its own read.
        var retry: (@MainActor () async -> Bool)? = nil
        var checkingSummary = false
    }

    func readerCheck(for id: String, active: Bool) -> ReaderCheck {
        ReaderCheck(revision: readerRevision, eligible: active && readerCheckAt != nil &&
            surfaces.values.contains { $0.visible.contains(id) })
    }

    // The history page needs a matching compact row. A manual retry can
    // recover that row without restarting the grid or moving its deadline.
    // spec[impl summary.reader.recovery]
    func readerCheck(for task: TaskRecord, active: Bool,
                     retryWhile current: @escaping @MainActor () -> Bool) -> ReaderCheck {
        let visit = readerVisit
        let id = task.hostIdentity
        var check = readerCheck(for: id, active: active)
        check.visit = visit
        guard check.eligible, let plan, plan.reader == task.id, let request = plan.requests.first,
              request.tasks.count == 1, request.tasks.first == SessionSummaryRequest.Selection(task, host: request.hostID)
        else { return check }
        if readingNow != nil {
            check.checkingSummary = true
            return check
        }
        check.retry = { [weak self] in
            await self?.retryReader(request, visit: visit, identity: id, while: current) ?? false
        }
        return check
    }

    private func retryReader(_ request: SessionSummaryRequest, visit: UInt64, identity: String,
                             while current: @MainActor () -> Bool) async -> Bool {
        let id = request.tasks[0].taskID
        func allowed() -> Bool {
            !Task.isCancelled && readerVisit == visit && plan?.reader == id && plan?.requests.first == request
                && rows[id]?.summary.pendingTurn == nil
                && surfaces.values.contains { $0.reading && $0.visible.contains(identity) }
                && current()
        }
        guard allowed(), readingNow == nil else { return false }
        if let earliestRead {
            let delay = now().duration(to: earliestRead)
            if delay > .zero {
                do { try await wait(delay) } catch { return false }
            }
        }
        guard allowed(), readingNow == nil else { return false }
        let live = conversation(request)
        let loaded = try? await live.load.value
        guard readingNow?.load == live.load else { return false }
        readingNow = nil
        guard allowed() else { return false }
        guard let row = loaded?.first else {
            // An empty, unreadable or withdrawn result retires the prior
            // compact row. Never start a new page with its old head.
            guard rows[id] != nil else { return loaded != nil }
            titles[id] = nil
            rows[id] = nil
            return false
        }
        let timely = now() < live.deadline
        if row.summary.pendingTurn != nil {
            if timely { deadlines[id] = live.deadline }
            if let next = readerRecheck, !next.early {
                let at = min(next.at, now().advanced(by: .seconds(2)))
                readerRecheck = (at, true, PartialRead(needed: [id], due: next.at))
            }
        }
        titles[id] = Title(row.summary)
        rows[id] = timely ? row : row.withoutPreview()
        scheduleExpiry()
        return readerVisit == visit
    }

    // spec[impl session.grid.activity] spec[impl session.summary.generated+2]
    /// A host can publish or withdraw a chapter without changing its session.
    /// Reuse the foreground clock and visible batches, including prior misses.
    func recheckIfDue(while active: @escaping () -> Bool) {
        if let readerCheckAt, now() >= readerCheckAt, active() {
            self.readerCheckAt = now().advanced(by: Self.interval)
            readerRevision &+= 1
        }
        guard let plan, !plan.visible.isEmpty else { return }
        let instant = now()
        let reader = readerRecheck.flatMap { instant >= $0.at ? $0 : nil }
        let grid = recheck.flatMap { instant >= $0.at ? $0 : nil }
        guard (reader != nil || grid != nil), active() else { return }
        load(plan, scheduled: (reader, grid), while: active)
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
            // Only one visible conversation can lead a refresh. Overlapping
            // windows during a transition use the usual coalesced batch.
            let reading = Set(surfaces.values.filter(\.reading).flatMap(\.visible))
            var reader: SessionSummaryRequest.Row?
            var revisions: [String: Plan.Revision] = [:]
            var onScreen: Set<String> = []
            var seen: Set<String> = []
            var requiresFullList = !candidates.isEmpty
            for task in tasks {
                let identity = task.hostIdentity
                let shown = visible.contains(identity)
                let required: SessionSummaryRequest.Selection?
                if shown {
                    // A bare ID and a host-qualified ID can share a reader
                    // selection. Count both before checking eligibility. The
                    // second row can acquire its native binding on a live edit.
                    if !seen.insert(task.id).inserted { requiresFullList = true }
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
                revisions[task.id] = Plan.Revision(task)
                if shown, reading.count == 1, reading.contains(identity), mapWatch == nil {
                    reader = row
                } else {
                    selected.append(row)
                }
            }
            guard !selected.isEmpty || reader != nil else { return nil }
            let limit = SessionSummaryRequest.limit
            var requests: [SessionSummaryRequest] = []
            if let reader {
                guard let first = SessionSummaryRequest(rows: [reader][...], features: features, local: local) else { return nil }
                requests.append(first)
            }
            for index in stride(from: 0, to: selected.count, by: limit) {
                let batch = selected[index...].prefix(limit)
                guard let request = SessionSummaryRequest(rows: batch, features: features, local: local) else { return nil }
                requests.append(request)
            }
            return Plan(requests: requests, reader: reader?.selection.taskID, visible: onScreen,
                        requiresFullList: requiresFullList, revisions: revisions)
        }()
        guard force || next != plan else { return }
        // A state change can replace the first-miss check before it fires.
        // Preserve the full deadline and the IDs still owed a read.
        let interrupted = debouncing ?? recheck?.partial
        debouncing = nil
        let due = interrupted?.due ?? recheck.flatMap { $0.early ? nil : $0.at }
        let previous = plan
        plan = next
        // A scroll cannot postpone the selected row's own publication or
        // withdrawal check. Before first paint, rejoin only its exact read.
        let readerChanged = force || next?.sameReader(as: previous) != true
        let keepReader = !readerChanged && readerStart == nil
        if keepReader {
            refresh?.grid?.cancel()
            refresh?.grid = nil
            expire(only: Set(deadlines.keys.filter { $0 != next?.reader }))
        } else {
            refresh?.cancel()
            refresh = nil
            readerRecheck = nil
            expire()
        }
        recheck = nil
        scheduleExpiry()
        if readerChanged {
            if previous?.reader != nil || next?.reader != nil { readerVisit &+= 1 }
            readingNow?.load.cancel()
            readingNow = nil
            readerStart = next?.reader.map { $0 == previous?.reader ? .ordinary : .opening }
        }
        guard let next else {
            unreadReplies.removeAll()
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
        let arriving = next.firstReplies(replies, since: previous, unread: unreadReplies)
        unreadReplies = arriving
        let shown = rows.filter { id, row in
            next.visible.contains(id) && retained[id] != nil && (row.summary.replyExcerpt == nil || replies.contains(id))
        }
        if shown != rows { rows = shown }
        // The wrapper can report an empty prompt before Trail sees the final
        // reply. Give that transition one early foreground check on the shared
        // clock. A burst of activity while working needs no extra reader.
        var completed = replies.filter { id in
            guard let from = previous?.revisions[id]?.state, let to = next.revisions[id]?.state else { return false }
            return (from == .working || from == .waiting || from == .launching) && (to == .idle || to == .exited)
        }
        // A scroll can replace an initial idle read before it paints.
        // Carry the completion once, only for the same unbroken visit.
        if let id = next.reader {
            if readerStart == .completion { completed.insert(id) }
            if completed.contains(id) { readerStart = .completion }
        }
        // spec[impl summary.reader.recovery] spec[impl summary.final.fallback]
        // Keep the next full check at its original time. Only a settled row
        // that stayed visible with the same binding and access can wait for it.
        var partial: PartialRead?
        let prioritize = readerStart != nil || readingNow != nil
        if !force, mapWatch == nil, let due, due > now(),
           let previous, !previous.requiresFullList, !next.requiresFullList, !replies.isEmpty {
            // A working neighbor may gain a preview before its next event.
            let settled = replies.intersection(previous.requests.flatMap(\.replyIDs)).filter { id in
                if prioritize && next.reader == id { return false }
                guard interrupted?.needed.contains(id) != true,
                      let revision = next.revisions[id], revision == previous.revisions[id],
                      revision.state == .idle || revision.state == .exited,
                      let row = shown[id]?.summary, row.pendingFrom == nil, row.pendingTurn == nil else { return false }
                return row.hasDigest || row.replyExcerpt != nil
            }
            if !settled.isEmpty {
                partial = PartialRead(needed: next.visible.subtracting(settled), due: due)
            }
        }
        load(next, completed: completed, arriving: arriving, partial: partial, prioritize: prioritize,
             keepReader: keepReader)
    }

    private struct PartialRead {
        let needed: Set<String>
        let due: Instant
    }

    private struct ConversationRead {
        let request: SessionSummaryRequest
        let deadline: Instant
        let load: Task<[SessionGridSummary], Error>
    }

    private func conversation(_ request: SessionSummaryRequest, final: Set<String> = []) -> ConversationRead {
        if let current = readingNow, current.request == request { return current }
        readingNow?.load.cancel()
        let start = now()
        earliestRead = start.advanced(by: Self.gridDelay)
        let deadline = start.advanced(by: Self.lifetime)
        let load = Task { [weak self, read, now] in
            try Task.checkCancellation()
            let data = try await read(request)
            return try await Self.decode(data, for: request, previous: self?.previousRows(request) ?? [:],
                                         timely: now() < deadline, final: final)
        }
        let next = ConversationRead(request: request, deadline: deadline, load: load)
        readingNow = next
        return next
    }

    private struct Opening {
        let gridAt: Instant
        let painted = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()

        func release(reader: Bool) {
            if reader { painted.continuation.finish() } else { started.continuation.finish() }
        }
    }

    // One visible conversation can have a fresh result while unrelated
    // sessions are still loading. Lead with its first response, then let its
    // follow-ups keep their own deadlines. Grid requests remain sequential.
    private func load(_ next: Plan, completed: Set<String> = [], arriving: Set<String> = [],
                      partial: PartialRead? = nil, prioritize: Bool = false,
                      keepReader: Bool = false, scheduled: (reader: Recheck?, grid: Recheck?)? = nil,
                      while allowed: @escaping () -> Bool = { true }) {
        let lead = next.reader != nil && !keepReader && (scheduled == nil || scheduled?.reader != nil)
        let grid = (next.reader == nil || next.requests.count > 1) && (scheduled == nil || scheduled?.grid != nil)
        let opening = lead && grid ? Opening(gridAt: now().advanced(by: Self.gridDelay)) : nil
        // A finishing session must not turn a first miss in the other
        // group into a second, full read of all its neighbors.
        let readerFinished = next.reader.map { completed.intersection([$0]) } ?? []
        if refresh == nil { refresh = Refresh() }
        if lead {
            readerRecheck = nil
            // Opening a grid row cancels its grid retry. Give the reader
            // its own first check, even when the binding was already visible.
            let first = readerStart == .opening ? next.requests[0].replyIDs : arriving
            refresh?.reader = worker(next, requests: [next.requests[0]], reader: true,
                completed: readerFinished, arriving: first, partial: scheduled?.reader?.partial,
                allowEarlyCheck: scheduled?.reader?.early != true, prioritize: prioritize,
                opening: opening, while: allowed)
        }
        if grid {
            recheck = nil
            let selected = mapWatch == nil ? (scheduled?.grid?.partial ?? partial) : nil
            let gridFinished = completed.subtracting(readerFinished)
            if gridFinished.isEmpty { debouncing = selected }
            let requests = next.reader == nil ? next.requests : Array(next.requests.dropFirst())
            refresh?.grid = worker(next, requests: requests, reader: false,
                completed: gridFinished, arriving: arriving, partial: selected,
                allowEarlyCheck: scheduled?.grid?.early != true, prioritize: false,
                opening: opening, while: allowed)
        }
    }

    private func isCurrent(_ next: Plan, reader: Bool) -> Bool {
        reader ? next.sameReader(as: plan) : plan == next
    }

    private func worker(_ next: Plan, requests: [SessionSummaryRequest], reader: Bool,
                        completed: Set<String>, arriving: Set<String>, partial: PartialRead?,
                        allowEarlyCheck: Bool, prioritize: Bool,
                        opening: Opening?,
                        while allowed: @escaping () -> Bool) -> Task<Void, Never> {
        Task { [weak self, read, wait, now] in
            // spec[impl session.grid.activity] spec[impl summary.reader.recovery]
            // Poll only the rows with a preview or a publication outstanding.
            // Full batches keep their foreground cadence even when one preview
            // outlives that interval. A cancelled visit cannot arm another read.
            var early: Set<String> = []
            var ordinary = partial?.due
            defer {
                opening?.release(reader: reader)
                if !Task.isCancelled {
                    if !reader { self?.debouncing = nil }
                    let due = ordinary ?? now().advanced(by: Self.interval)
                    let at = early.isEmpty ? due : min(due, now().advanced(by: .seconds(2)))
                    let retry: PartialRead?
                    if early.isEmpty {
                        retry = nil
                    } else if completed.isEmpty && early.isSubset(of: arriving) {
                        // The first read can beat the local index. Check the
                        // missing rows once and keep the original full deadline.
                        retry = PartialRead(needed: early, due: due)
                    } else {
                        retry = partial.map { PartialRead(needed: $0.needed.union(early), due: $0.due) }
                    }
                    let schedule: Recheck = (at, !early.isEmpty, retry)
                    if reader { self?.readerRecheck = schedule } else { self?.recheck = schedule }
                }
            }
            var batch = requests
            var witnessed: [String: Publication] = [:]
            var publicationOnly: Set<String> = []
            for attempt in 0..<Self.maxReads {
                do {
                    if attempt != 0 {
                        try await wait(.seconds(2))
                        // Let the grid issue its first request before a second
                        // reader pass. Never wait for the grid response.
                        if reader, attempt == 1, let opening {
                            for await _ in opening.started.stream {}
                        }
                    } else if !reader, let opening {
                        for await _ in opening.painted.stream {}
                        try Task.checkCancellation()
                        let delay = now().duration(to: opening.gridAt)
                        if delay > .zero { try await wait(delay) }
                    } else if !prioritize {
                        try await wait(Self.gridDelay)
                    } else if self?.readingNow == nil, let due = self?.earliestRead {
                        let delay = now().duration(to: due)
                        if delay > .zero { try await wait(delay) }
                    }
                } catch { return }
                guard !Task.isCancelled else { return }
                if attempt == 0 && !reader { self?.debouncing = nil }
                if let due = ordinary, now() >= due {
                    batch = requests
                    ordinary = nil
                }
                var discarded: Set<String> = []
                var active: [String: Publication] = [:]
                var awaitPublication: Set<String> = []
                for original in batch {
                    guard !Task.isCancelled, self?.isCurrent(next, reader: reader) == true, allowed() else { return }
                    var request = original
                    if attempt == 0, ordinary != nil, let partial {
                        guard let changed = SessionSummaryRequest(following: partial.needed, in: original) else { continue }
                        request = changed
                    }
                    // Start the clock at issue time. A slow response cannot
                    // renew permission for a preview the host has withdrawn.
                    if !reader { opening?.started.continuation.finish() }
                    let front = next.reader != nil && request == next.requests.first
                    let live = front ? self?.conversation(request, final: publicationOnly) : nil
                    let deadline = live?.deadline ?? now().advanced(by: Self.lifetime)
                    let loaded: [SessionGridSummary]
                    do {
                        if let live {
                            loaded = try await live.load.value
                        } else {
                            let data = try await read(request)
                            loaded = try await Self.decode(data, for: request, previous: self?.previousRows(request) ?? [:],
                                                           visible: next.visible, timely: now() < deadline, final: publicationOnly)
                        }
                        // An indexed reply or a chapter behind the latest
                        // turn can also beat publication. A live preview
                        // already has its own follow-up below.
                        if allowEarlyCheck, front, attempt == 0, let row = loaded.first?.summary, arriving.contains(row.taskID),
                           row.pendingTurn == nil, !row.hasDigest || row.pendingFrom != nil {
                            early.insert(row.taskID)
                        }
                        if allowEarlyCheck, loaded.count < request.tasks.count || (attempt == 0 && !completed.isEmpty) {
                            for selection in request.tasks where next.visible.contains(selection.taskID) {
                                let id = selection.taskID
                                let finished = attempt == 0 && completed.contains(id)
                                let shown = self?.rows[id]?.summary
                                let firstRead = attempt == 0 && arriving.contains(id)
                                guard finished || firstRead || shown?.hasDigest == true else { continue }
                                // The final reply can reach the index before
                                // the first summary. Keep it visible and check
                                // once, as for a missing or unchanged result.
                                if let received = loaded.first(where: { $0.summary.taskID == id })?.summary {
                                    if finished, received.replyExcerpt != nil || shown?.showsSameTurn(as: received) == true {
                                        early.insert(id)
                                    }
                                } else {
                                    early.insert(id)
                                }
                            }
                        }
                    } catch {
                        // Clear a withdrawn or unreadable reply immediately. A
                        // late index or a failed final read gets one foreground
                        // retry, including when a wrapper exits instead of idling.
                        loaded = []
                        // A failed read can mean the host withdrew access.
                        // Clear the entire affected batch, including quiet rows.
                        if allowEarlyCheck, attempt == 0 {
                            early.formUnion(request.replyIDs.intersection(completed))
                            // A transport timeout can clear an otherwise
                            // unchanged open reader. Allow one foreground
                            // retry, never retry a malformed or wrong-host row.
                            if front, let id = next.reader, (error as? URLError)?.code == .timedOut {
                                early.insert(id)
                            }
                            if request.tasks.count < original.tasks.count {
                                discarded.formUnion(original.tasks.map(\.taskID))
                            }
                        }
                        request = original
                    }
                    guard let self, !Task.isCancelled, self.isCurrent(next, reader: reader) else { return }
                    if front {
                        self.readingNow = nil
                        self.readerStart = nil
                    }
                    self.unreadReplies.subtract(request.replyIDs)
                    var updated = self.rows
                    var admitted = self.titles
                    for selection in request.tasks {
                        updated[selection.taskID] = nil
                        admitted[selection.taskID] = nil
                        self.deadlines[selection.taskID] = nil
                    }
                    let timely = now() < deadline
                    for entry in loaded {
                        let row = entry.summary
                        admitted[row.taskID] = Title(row)
                        guard next.visible.contains(row.taskID) else { continue }
                        let final = publicationOnly.contains(row.taskID)
                        updated[row.taskID] = timely && !final ? entry : entry.withoutPreview()
                        guard !final, let receipt = Publication(row) else { continue }
                        if row.pendingTurn != nil {
                            // A late reply may signal work in progress. Keep
                            // following it without displaying an expired original.
                            active[row.taskID] = receipt
                            if timely { self.deadlines[row.taskID] = deadline }
                        } else if witnessed[row.taskID] == receipt {
                            // Inference ends before accounting and publication.
                            // Allow one more batch without renewing the original.
                            awaitPublication.insert(row.taskID)
                        }
                    }
                    if self.mapWatch != nil { self.observeMapRead(request, loaded.map(\.summary)) }
                    if admitted != self.titles { self.titles = admitted }
                    // The setter compares the displayed bytes of each row.
                    // Dictionary equality can hide a same-turn correction.
                    self.rows = updated
                    self.scheduleExpiry()
                    if reader { opening?.painted.continuation.finish() }
                }
                // A partial failure can remove verified neighbors. Include
                // them in either kind of early retry, without starting one.
                if !early.isEmpty { early.formUnion(discarded) }
                if ordinary == nil { ordinary = now().advanced(by: Self.interval) }
                guard !active.isEmpty || !awaitPublication.isEmpty else { return }
                // A neighboring preview already has a two-second wakeup.
                // Include late completions once, even across batch boundaries.
                let following = Set(active.keys).union(awaitPublication).union(early)
                early.removeAll()
                batch = batch.compactMap { SessionSummaryRequest(following: following, in: $0) }
                witnessed = active
                publicationOnly = awaitPublication
            }
            // A preview is permission to display original text during a read,
            // never to cache the original indefinitely if the helper stalls.
            guard let self, !Task.isCancelled, self.isCurrent(next, reader: reader) else { return }
            self.expire(only: Set(requests.flatMap { $0.tasks.map(\.taskID) }))
            self.scheduleExpiry()
        }
    }

    func installFixture(_ values: [SessionSummary], store: PoolStore) {
        guard !store.allowConnections else { return }
        rows = Dictionary(uniqueKeysWithValues: values.map { ($0.taskID, SessionGridSummary($0)) })
        titles = rows.mapValues { Title($0.summary) }
    }
}

extension PoolStore {
    var canReadLocalChapters: Bool {
        allowConnections && usesManagedHostEndpoint && sessionsLoaded
            && summaries.accessScope.allows(daemonFeatures?.host) && (isMainWindowOpen || isPopoverOpen)
    }

    func display(_ task: TaskRecord) -> SessionDisplay {
        gridDisplay(task).display
    }

    func gridDisplay(_ task: TaskRecord) -> (display: SessionDisplay, entry: SessionGridSummary?) {
        let local = !allowConnections || canReadLocalChapters
        let entry = local ? summaries.gridSummary(task) : nil
        return (SessionDisplay(task, summary: entry?.summary,
                               current: !allowConnections || (sessionsLoaded && summaries.accessScope.available)), entry)
    }
}
