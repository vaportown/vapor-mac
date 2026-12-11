// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import Observation
import VaporMacCore

/// One session on the authenticated local person connection. The Trail identity is
/// recorded only after the host has resolved this wrapper to its own parent transcript.
struct CompletionScope: Codable, Hashable, Sendable {
    let host: String
    let task: String
    let wrapper: String

    static func identifier(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || "-._:@".utf8.contains($0)
        }
    }

    func request() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["host_id": host, "task_id": task, "session_id": wrapper, "completion_only": true])
    }

    func receipt(from data: Data) throws -> CompletionSnapshot? {
        guard data.count <= 2048, let row = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if row["state"] as? String == "unavailable" { return nil }
        guard Set(row.keys) == ["state","host_id","task_id","session_id","trail_session_id","latest_completed"],
              row["state"] as? String == "ready", row["host_id"] as? String == host, row["task_id"] as? String == task,
              row["session_id"] as? String == wrapper, let trail = row["trail_session_id"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let fields = trail.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, ["codex","claude","antigravity"].contains(String(fields[0])), Self.hashSuffix(fields[1]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if row["latest_completed"] is NSNull { return .init(trail: trail, latest: nil) }
        guard let item = row["latest_completed"] as? [String: Any], Set(item.keys) == ["exchange_id","ended_at_ms"],
              let id = item["exchange_id"] as? String, id.hasPrefix("e_"), Self.hashSuffix(id.dropFirst(2)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        struct Finish: Decodable { let ended_at_ms: UInt64 }
        let end = try JSONDecoder().decode(Finish.self, from: JSONSerialization.data(withJSONObject: item)).ended_at_ms
        guard end > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return .init(trail: trail, latest: .init(id: id, time: end))
    }

    private static func hashSuffix(_ hash: Substring) -> Bool {
        hash.utf8.count == 24 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct CompletionSnapshot: Equatable, Sendable {
    struct Turn: Equatable, Sendable { let id: String; let time: UInt64 }
    let trail: String
    let latest: Turn?
}

@MainActor @Observable
final class SessionCompletionAlerts {
    private struct Watch: Codable {
        let scope: CompletionScope
        let trail: String
        let generation: UUID
        var watermark: UInt64
        var lastID: String?
    }

    private struct Ledger: Codable {
        let version: Int
        let watches: [Watch]
    }

    private let file: URL?
    private let maximumWatches: Int
    private let maximumBytes: Int
    private var unreadableFile = false
    private var watches: [CompletionScope: Watch] = [:]
    private(set) var unavailable = Set<CompletionScope>()
    private(set) var arming: [CompletionScope: UUID] = [:]
    private(set) var writeFailed = false

    init(file: URL?, maximumWatches: Int = 1024, maximumBytes: Int = 1_048_576) {
        self.file = file
        self.maximumWatches = maximumWatches
        self.maximumBytes = maximumBytes
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            let data = try Data(contentsOf: file)
            guard data.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            let ledger = try JSONDecoder().decode(Ledger.self, from: data)
            guard ledger.version == 1 else { throw CocoaError(.fileReadUnsupportedScheme) }
            guard ledger.watches.count <= maximumWatches else { throw CocoaError(.fileReadTooLarge) }
            for watch in ledger.watches {
                guard watches[watch.scope] == nil else { throw CocoaError(.fileReadCorruptFile) }
                watches[watch.scope] = watch
            }
        } catch { watches.removeAll(); unreadableFile = true; writeFailed = true }
    }

    var scopes: Set<CompletionScope> { Set(watches.keys) }
    var tracking: Bool { !watches.isEmpty || !arming.isEmpty }
    func enabled(_ scope: CompletionScope) -> Bool { watches[scope] != nil }
    func generation(_ scope: CompletionScope) -> UUID? { watches[scope]?.generation }

    private func save(_ next: [CompletionScope: Watch]) -> Bool {
        guard !unreadableFile else { return false }
        do {
            guard next.count <= maximumWatches else { throw CocoaError(.fileWriteOutOfSpace) }
            let data = try JSONEncoder().encode(Ledger(version: 1, watches: Array(next.values)))
            guard data.count <= maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            if let file { try SessionMarksFile.writePrivately(data, to: file) }
            watches = next
            writeFailed = false
            return true
        } catch { writeFailed = true; return false }
    }

    func start(_ scope: CompletionScope) -> UUID {
        let token = UUID()
        arming[scope] = token
        unavailable.remove(scope)
        return token
    }

    func cancel(_ scope: CompletionScope) { arming.removeValue(forKey: scope) }

    func arm(_ scope: CompletionScope, token: UUID, baseline: CompletionSnapshot?, now: UInt64) {
        guard arming[scope] == token else { return }
        cancel(scope)
        guard let baseline, baseline.latest.map({ $0.time <= now }) ?? true else {
            unavailable.insert(scope)
            return
        }
        var next = watches
        next[scope] = Watch(scope: scope, trail: baseline.trail, generation: token, watermark: now, lastID: baseline.latest?.id)
        _ = save(next)
    }

    func disable(_ scope: CompletionScope) {
        cancel(scope)
        unavailable.remove(scope)
        var next = watches
        next.removeValue(forKey: scope)
        _ = save(next)
    }

    /// Commit the watermark before delivering. An app crash, repeated read, or muted
    /// notification cannot replay the same native success.
    func observe(_ result: CompletionSnapshot?, for scope: CompletionScope, generation: UUID, now: UInt64,
                 after connectionBoundary: UInt64, muted: Bool) -> NotificationIntent? {
        guard var watch = watches[scope], watch.generation == generation else { return nil }
        guard let result else { unavailable.insert(scope); return nil }
        guard result.trail == watch.trail else { disable(scope); unavailable.insert(scope); return nil }
        unavailable.remove(scope)
        guard let latest = result.latest, latest.time > watch.watermark, latest.time <= now else { return nil }
        let alreadySeen = watch.lastID == latest.id
        watch.lastID = latest.id
        watch.watermark = latest.time
        var next = watches
        next[scope] = watch
        guard save(next), !alreadySeen, !muted, latest.time > connectionBoundary else { return nil }
        let parts = [scope.host, scope.task, scope.wrapper, watch.trail, latest.id]
        let hash = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined()
        return .init(identifier: "turn_completed:" + hash, title: "Session turn finished",
                     body: "Your agent finished a turn.", category: "turn_completed")
    }
}
