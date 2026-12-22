// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// The compact batch names the chapter. One explicit expansion can read
/// its turns, never another chapter or a previous native conversation.
// spec[impl session.timeline.chapter-reader] spec[impl session.timeline.live-history]
@MainActor @Observable
final class SessionEarlier {
    typealias Read = @MainActor (SessionChapterRequest) async throws -> SessionChapters?
    private static let limit = 32

    private struct Binding {
        let request: SessionChapterRequest
        let summary: SessionSummary
        let visit: UInt64
        let token: UInt64

        /// Verify the whole chapter, then bound the text and Markdown work
        /// on the main thread. The latest turn has its own live paragraph.
        @MainActor func rows(_ read: Read) async -> [SessionChapters.Turn]? {
            guard !Task.isCancelled, let page = try? await read(request), !Task.isCancelled,
                  page.belongs(to: request), SessionIdentity.same(page.trailSessionID, summary.selection.trailID),
                  let history = SessionChapterDisplay(summary: summary, history: page,
                      displayedHead: summary.head, request: request).history,
                  let chapter = history.current, chapter.first == request.expand,
                  let list = chapter.turns, list.count > 1 else { return nil }
            return Array(list.dropLast().suffix(SessionEarlier.limit))
        }
    }

    private(set) var control: VaporScene.Earlier?
    @ObservationIgnored private var binding: Binding?
    @ObservationIgnored private var turns = [SessionChapters.Turn]()
    @ObservationIgnored private var confirmed: UInt64?
    @ObservationIgnored private var reading: UInt64?
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    func clear() {
        pending?.cancel()
        pending = nil
        binding = nil
        turns = []
        confirmed = nil
        reading = nil
        if control != nil { control = nil }
    }

    private static func clock(_ id: String, host: String, store: PoolStore) -> UInt64? {
        guard store.canReadLocalChapters, SessionIdentity.same(store.confirmedApprovalHost, host),
              store.daemonFeatures?.features.contains("history-chapters-v1") == true else { return nil }
        let check = store.summaries.readerCheck(for: id, active: true)
        return check.eligible ? check.revision : nil
    }

    func revision(_ id: String, summary: SessionSummary?, store: PoolStore, visit: UInt64) -> UInt64? {
        guard let binding, binding.visit == visit, summary?.head == binding.summary.head else { return nil }
        return Self.clock(id, host: binding.summary.hostID, store: store)
    }

    /// A withdrawal and restoration can land between two display callbacks.
    /// Retire the old action and cancel its read on the first change.
    private func watch(_ task: TaskRecord, store: PoolStore, model: MainWindowModel, token: UInt64) {
        withObservationTracking {
            _ = store.daemonFeatures
            _ = store.summaries.summary(task)
            _ = model.forumImageVisit
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                if self?.binding?.token == token { self?.clear() }
            }
        }
    }

    func project(_ reader: inout VaporScene.Reader, task: TaskRecord, summary: SessionSummary?,
                 store: PoolStore, model: MainWindowModel, next: () -> UInt64) -> VaporScene.Earlier? {
        guard let summary, summary.hasDigest, summary.chapter.first < summary.latest.turn, summary.latest.turn <= 8_192,
              let clock = Self.clock(reader.id, host: summary.hostID, store: store) else { clear(); return nil }
        if binding?.visit != model.forumImageVisit || binding?.summary.head != summary.head {
            clear()
            // Mission-only receipts lack a native trail on the compact row.
            // Leave those to History, which verifies its own first receipt.
            guard summary.selection.trailID != nil,
                  var query = SessionChapterRequest(task: task, features: store.daemonFeatures, local: true),
                  query.tracksSummary else { return nil }
            query.expand = summary.chapter.first
            let token = next()
            binding = Binding(request: query, summary: summary, visit: model.forumImageVisit, token: token)
            let first = max(summary.chapter.first, summary.latest.turn - Self.limit)
            control = .init(first: first, last: summary.latest.turn - 1, revision: token,
                            hasOlder: first > summary.chapter.first, binding: token)
            watch(task, store: store, model: model, token: token)
        }
        // An initial request can cross one clock boundary. A confirmation
        // or an expanded refresh never queues another read behind itself.
        if let reading, reading != clock, control?.state != .loading || clock != reading &+ 1 {
            close(.unavailable, revision: next())
        }
        reader.earlier = control
        guard pending == nil, case .expanded = control?.state, confirmed != clock else { return nil }
        return control
    }

    func permits(_ passage: VaporScene.Passage, revision: UInt64) -> Bool {
        confirmed == revision && control?.rows.contains { $0.passage === passage } == true
    }

    private func close(_ state: VaporScene.Earlier.State, revision: UInt64) {
        guard let control else { return }
        pending?.cancel()
        pending = nil
        turns = []
        confirmed = nil
        reading = nil
        self.control = .init(first: control.first, last: control.last, revision: revision,
                             state: state, hasOlder: control.hasOlder, binding: control.binding)
    }

    private static func fetch(_ binding: Binding, start: UInt64, recheck: Bool, read: Read,
                              current: @MainActor () -> UInt64?) async -> ([SessionChapters.Turn], UInt64)? {
        guard let before = current(), before == start || (!recheck && before == start &+ 1),
              let rows = await binding.rows(read), let after = current() else { return nil }
        if before == after { return (rows, after) }
        // A tick during the first read needs a fresh page. No stale text is
        // published and an empty, failed or withdrawn page is never retried.
        guard !recheck, after == start &+ 1, let checked = await binding.rows(read) else { return nil }
        return (checked, after)
    }

    func activate(_ offer: VaporScene.Earlier, recheck: Bool, next: @escaping @MainActor () -> UInt64,
                  read: @escaping Read, current: @escaping @MainActor () -> UInt64?) {
        guard offer == control, let binding, let start = current() else { return }
        if recheck {
            guard pending == nil, case .expanded = offer.state, confirmed != start else { return }
        } else {
            switch offer.state {
            case .loading, .expanded: close(.folded, revision: next()); return
            case .folded, .unavailable: close(.loading, revision: next())
            }
        }
        let started = control?.revision
        reading = start
        pending = Task { [weak self] in
            let result = await Self.fetch(binding, start: start, recheck: recheck, read: read, current: current)
            guard !Task.isCancelled, let self, control?.revision == started else { return }
            pending = nil
            reading = nil
            guard let (rows, confirmed) = result, current() == confirmed else {
                close(.unavailable, revision: next())
                return
            }
            publish(rows, confirmed: confirmed, next: next)
        }
    }

    /// Reuse an unchanged passage, including its selection and link targets.
    /// A different exchange or corrected UTF-8 bytes must retire the old one.
    private func publish(_ fresh: [SessionChapters.Turn], confirmed: UInt64, next: () -> UInt64) {
        guard let control else { return }
        let prior = control.rows
        let rows: [VaporScene.Reader.CompletedTurn] = fresh.enumerated().map { index, turn in
            if turns.indices.contains(index), turns[index].turn == turn.turn,
               SessionIdentity.same(turns[index].exchangeID, turn.exchangeID),
               SessionIdentity.same(turns[index].summary, turn.summary) { return prior[index] }
            return .init(number: turn.turn, generated: SessionChapters.isGenerated(turn.summary),
                         passage: SessionPassages.markdown(turn.summary, revision: next()))
        }
        self.confirmed = confirmed
        guard rows != prior else { return }
        turns = fresh
        self.control = .init(first: control.first, last: control.last, revision: next(),
                             state: .expanded(rows), hasOlder: control.hasOlder, binding: control.binding)
    }
}
