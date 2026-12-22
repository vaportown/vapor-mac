// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// One explicit disclosure per reader. A control belongs to an immutable
/// parent passage, never a turn number alone. Keep the host request private.
// spec[impl summary.reader.disclosure] spec[impl summary.reader.recovery]
@MainActor @Observable
final class SessionOriginals {
    typealias Read = @MainActor (OriginalTurnRequest, Duration) async throws -> OriginalTurnRequest.Reply
    private struct Item {
        var control: VaporScene.Original
        let request: OriginalTurnRequest
        var reply: OriginalTurnRequest.Reply?
        var confirmed: UInt64?

        mutating func show(_ state: VaporScene.Original.State, revision: UInt64) {
            control = .init(parent: control.parent, turn: control.turn, revision: revision,
                            state: state, binding: control.binding)
            reply = nil
            confirmed = nil
        }
    }

    private var items: [Item] = []
    @ObservationIgnored private var watching = false
    @ObservationIgnored private(set) var visit: UInt64?
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    func clear() {
        pending?.cancel()
        pending = nil
        visit = nil
        if !items.isEmpty { items = [] }
    }

    func keep(_ completed: VaporScene.Passage?, _ response: VaporScene.Passage?) {
        guard items.contains(where: { $0.control.parent !== completed && $0.control.parent !== response }) else { return }
        items.removeAll { $0.control.parent !== completed && $0.control.parent !== response }
        if !items.contains(where: { $0.reply != nil || $0.control.state == .loading }) {
            pending?.cancel()
            pending = nil
        }
    }

    /// Losing just the original-turn feature need not change the summary.
    /// Drop the controls even if the same host returns before another frame.
    private func watchHost(_ store: PoolStore) {
        guard !watching else { return }
        watching = true
        withObservationTracking {
            _ = store.daemonFeatures
        } onChange: { [weak self] in
            // All writes to PoolStore are main-actor isolated.
            MainActor.assumeIsolated {
                self?.watching = false
                self?.clear()
            }
        }
    }

    /// Construct the authenticated request once per parent. The reader clock
    /// can re-confirm an open reply but never opens one or retries a failure.
    func project(_ reader: inout VaporScene.Reader, task: TaskRecord, summary: SessionSummary?, store: PoolStore,
                 visit: UInt64, next: () -> UInt64) -> VaporScene.Original? {
        guard let summary, let response = reader.responseText, store.canReadLocalChapters,
              let features = store.daemonFeatures, features.features.contains("history-turn-original-v1"),
              SessionIdentity.same(store.confirmedApprovalHost, summary.hostID) else { clear(); return nil }
        let check = store.summaries.readerCheck(for: reader.id, active: true)
        guard check.eligible else { clear(); return nil }
        if self.visit != visit { clear(); self.visit = visit }
        watchHost(store)
        let completed = reader.completed?.passage
        keep(completed, response)
        if !items.contains(where: { $0.control.parent === response }) ||
            (completed != nil && !items.contains(where: { $0.control.parent === completed })) {
            guard let request = SessionChapterRequest(task: task, features: features, local: true),
                  request.tracksSummary else { clear(); return nil }
            func add(_ parent: VaporScene.Passage, turn: Int, request: OriginalTurnRequest?) {
                guard let request, !items.contains(where: { $0.control.parent === parent }) else { return }
                let token = next()
                let control = VaporScene.Original(parent: parent, turn: turn, revision: token, binding: token)
                items.append(Item(control: control, request: request))
            }
            if let completed, summary.hasDigest {
                add(completed, turn: summary.latest.turn, request: request.original(summary.latest))
            }
            if let reply = summary.replyTurn {
                add(response, turn: reply.turn, request: request.originalReply(summary))
            } else if summary.hasDigest {
                add(response, turn: summary.latest.turn, request: request.original(summary.latest))
            }
        }
        reader.originals = items.map(\.control)
        guard pending == nil else { return nil }
        return items.first { $0.reply != nil && $0.confirmed != check.revision }?.control
    }

    func parent(of passage: VaporScene.Passage, revision: UInt64) -> VaporScene.Passage? {
        items.first { $0.control.passage === passage && $0.confirmed == revision }?.control.parent
    }

    private static func checkedReply(_ request: OriginalTurnRequest, rechecking revision: UInt64?,
                                     read: Read, current: @MainActor () -> UInt64?) async
        -> (OriginalTurnRequest.Reply, UInt64)? {
        guard !Task.isCancelled, let start = current(), revision == nil || start == revision,
              let value = try? await read(request, revision == nil ? .seconds(20) : .seconds(4)),
              !Task.isCancelled, let end = current() else { return nil }
        // A foreground clock tick can land during the first read. Keep the
        // loading state until one fresh check confirms the same reply.
        if end != start {
            guard revision == nil, let check = try? await read(request, .seconds(4)),
                  !Task.isCancelled, check.confirms(value) else { return nil }
        }
        return (value, end)
    }

    func activate(_ control: VaporScene.Original, revision: UInt64, recheck: Bool,
                  next: () -> UInt64, read: @escaping Read, current: @escaping @MainActor () -> UInt64?) {
        guard let index = items.firstIndex(where: { $0.control == control }) else { return }
        if recheck {
            guard pending == nil, items[index].reply != nil, items[index].confirmed != revision else { return }
        } else {
            pending?.cancel()
            pending = nil
            for i in items.indices where items[i].reply != nil || items[i].control.state == .loading {
                items[i].show(.folded, revision: next())
            }
            guard control.state == .folded || control.state == .unavailable else { return }
            items[index].show(.loading, revision: next())
        }

        let started = items[index].control
        let request = items[index].request
        let textRevision = next(), resultRevision = next()
        pending = Task { [weak self] in
            let result = await Self.checkedReply(request, rechecking: recheck ? revision : nil, read: read, current: current)
            guard !Task.isCancelled, let self, let i = items.firstIndex(where: { $0.control == started }) else { return }
            pending = nil
            guard let (value, confirmed) = result, current() == confirmed else {
                items[i].show(.unavailable, revision: resultRevision)
                return
            }
            if let opened = items[i].reply {
                guard value.confirms(opened) else {
                    items[i].show(.unavailable, revision: resultRevision)
                    return
                }
            } else {
                let text: VaporScene.Passage?
                if (try? value.originalText(for: request)) != nil {
                    text = SessionPassages.markdown(value.response, revision: textRevision)
                } else if let attachment = value.attachments.first, value.contains(attachment, for: request) {
                    text = nil
                } else {
                    items[i].show(.unavailable, revision: resultRevision)
                    return
                }
                items[i].show(.expanded(text, media: value.attachments.count), revision: resultRevision)
                items[i].reply = value
            }
            items[i].confirmed = confirmed
        }
    }
}
