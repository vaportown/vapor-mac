// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// These are the same identifiers the phone uses to dismiss a question on
/// session replacement. Only a device-keyed digest survives a visit.
public struct PairedQuestionSession: Encodable, Hashable, Sendable {
    private let created: UInt64
    private let pid: UInt32?
    private let ids: [Data?]

    public init(_ row: TaskRecord) {
        self.init(row, wrapper: row.sessionId, process: row.pid)
    }

    /// A fresh dispatch can return before its process registers. Only
    /// a field absent in that launch receipt may be filled in later.
    init(_ row: TaskRecord, attachingTo launch: TaskRecord) {
        self.init(row, wrapper: launch.sessionId == nil ? nil : row.sessionId,
                  process: launch.pid == nil ? nil : row.pid)
    }

    private init(_ row: TaskRecord, wrapper: String?, process: UInt32?) {
        created = row.createdAtSecs
        pid = process
        let native = row.facets["vapor.native_session"]
        let parts: [String?] = [row.hostId, row.id, row.accountId, row.provider.rawValue, wrapper,
                                row.rexSession, row.rexWindow, row.rexBlock,
                                native?["id"]?.stringValue, native?["account_id"]?.stringValue]
        ids = parts.map { $0.map { Data($0.utf8) } }
    }

    func key(witness: Data, using digest: (Data) -> String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try digest(Data("paired.receipt.v1".utf8) + witness + encoder.encode(self))
    }
}

/// Opening this reference can only ask what happened to an existing request.
/// It never reads a form, presents an answer or carries the device credential.
@MainActor
public final class PairedReceipt {
    public enum Outcome: String, Decodable, Sendable {
        case applied, elsewhere = "already_resolved_elsewhere", notApplied = "not_applied"
        case unknown = "outcome_unknown", unavailable
    }

    fileprivate struct Entry: Codable, Equatable {
        let id: UUID
        let created: UInt64
        let scope: String
        let locator: Data
        let request: String

        func remaining(at time: UInt64) -> UInt64 {
            let lifetime: UInt64 = 15 * 60
            guard created <= time, time - created < lifetime else { return 0 }
            return lifetime - (time - created)
        }
    }

    /// Keep one unresolved receipt per session, bounded even when a phone
    /// switches between hosts while offline. The per-grant retry ID is separate.
    @MainActor struct Store {
        private static let limit = 4
        let read: () throws -> String?
        let write: (String?) throws -> Void
        let now: () -> UInt64
        var schedule: (@MainActor (UInt64?) -> Void)?

        func clear() throws {
            try write(nil)
            schedule?(nil)
        }

        fileprivate func active(reschedule: Bool = false) throws -> [Entry] {
            guard let raw = try read() else { schedule?(nil); return [] }
            guard raw.utf8.count <= 32 * 1024,
                  let entries = try? JSONDecoder().decode([Entry].self, from: Data(raw.utf8)),
                  entries.count <= Self.limit, Set(entries.map(\.scope)).count == entries.count else {
                try clear()
                return []
            }
            let time = now()
            let valid = entries.filter {
                $0.remaining(at: time) > 0 &&
                PairedQuestionLocator.receiptID($0.scope) && PairedQuestionLocator.receiptID($0.request) &&
                (try? PairedQuestionLocator($0.locator)) != nil
            }
            if valid.count != entries.count { try persist(valid) }
            else if reschedule { schedule?(valid.map { $0.remaining(at: time) }.min()) }
            return valid
        }

        fileprivate func persist(_ entries: [Entry]) throws {
            guard !entries.isEmpty else { try clear(); return }
            let kept = Array(entries.suffix(Self.limit))
            let data = try JSONEncoder().encode(kept)
            guard data.count <= 32 * 1024 else { throw PairedQuestionError.unavailable }
            try write(String(decoding: data, as: UTF8.self))
            let time = now()
            schedule?(kept.map { $0.remaining(at: time) }.min())
        }

        func prune() throws { _ = try active(reschedule: true) }
    }

    @MainActor struct Index {
        let store: Store
        let host: String
        let scope: String

        func remember(_ locator: PairedQuestionLocator, request: String) throws {
            guard PairedQuestionLocator.receiptID(scope), PairedQuestionLocator.receiptID(request),
                  locator.host_id.utf8.elementsEqual(host.utf8) else { throw PairedQuestionError.unavailable }
            var entries = try store.active().filter { $0.scope != scope }
            entries.append(try Entry(id: UUID(), created: store.now(), scope: scope, locator: locator.json, request: request))
            try store.persist(entries)
        }

        func consume(_ locator: PairedQuestionLocator, request: String) throws {
            let data = try locator.json
            let entries = try store.active()
            guard let index = entries.firstIndex(where: {
                $0.scope == scope && $0.locator == data && $0.request == request
            }) else { return }
            var remaining = entries
            remaining.remove(at: index)
            try store.persist(remaining)
        }

        func open(current: @escaping @MainActor () -> Bool,
                  lookup: @escaping @MainActor (Data, String) async throws -> Data) throws -> PairedReceipt? {
            guard current(), let entry = try store.active().first(where: { $0.scope == scope }),
                  try PairedQuestionLocator(entry.locator).host_id.utf8.elementsEqual(host.utf8) else { return nil }
            return PairedReceipt(entry: entry, store: store, current: current, lookup: lookup)
        }
    }

    private let entry: Entry
    private let store: Store
    private let current: @MainActor () -> Bool
    private let lookup: @MainActor (Data, String) async throws -> Data
    private var busy = false

    private init(entry: Entry, store: Store, current: @escaping @MainActor () -> Bool,
                 lookup: @escaping @MainActor (Data, String) async throws -> Data) {
        self.entry = entry
        self.store = store
        self.current = current
        self.lookup = lookup
    }

    public var secondsRemaining: UInt64 { entry.remaining(at: store.now()) }

    public func expire() { try? store.prune() }

    // spec[impl session.live.retry] spec[impl session.live.revocation]
    public func check() async -> Outcome {
        guard !busy, !Task.isCancelled, current() else { return .unavailable }
        busy = true
        defer { busy = false }
        do {
            guard try store.active().contains(entry) else { return .unavailable }
            let result = try await lookup(entry.locator, entry.request)
            guard !Task.isCancelled, current() else { return .unavailable }
            let outcome = try PairedSessionQuestion.Receipt(result, for: entry.request).disposition
            var entries = try store.active()
            guard let i = entries.firstIndex(of: entry) else { return .unavailable }
            if outcome != .unknown {
                entries.remove(at: i)
                try store.persist(entries)
            }
            return outcome
        } catch {
            guard !Task.isCancelled, current(), (try? store.active().contains(entry)) == true else { return .unavailable }
            return .unknown
        }
    }
}
