// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import Foundation

/// The local history entry for a close the owning host has already confirmed.
public struct CompanionArchivedSession: Codable, Equatable, Identifiable, Sendable {
    public fileprivate(set) var id: String
    public let host: String
    public let taskId: String
    public let createdAtSecs: UInt64
    private let updatedAtSecs: UInt64
    private let sessionId: String?
    private let pid: UInt32?
    private let rexSession: String
    private let rexWindow: String?
    private let rexBlock: String?
    public let title: String
    public let archivedAt: Date

    public init?(task: TaskRecord, at date: Date = .now) {
        guard let host = task.hostId, !host.isEmpty, !task.id.isEmpty else { return nil }
        self.id = task.hostIdentity
        self.host = host
        taskId = task.id
        createdAtSecs = task.createdAtSecs
        updatedAtSecs = task.updatedAtSecs
        sessionId = task.sessionId
        pid = task.pid
        rexSession = task.rexSession
        rexWindow = task.rexWindow
        rexBlock = task.rexBlock
        title = String(task.title.prefix(200))
        archivedAt = date
    }

    /// Only exact archived records on the selected hosts can supply live row details.
    public static func records(for entries: [Self], among tasks: [TaskRecord]) -> [String: TaskRecord] {
        let marks = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var records: [String: TaskRecord] = [:]
        for task in tasks {
            if let mark = marks[task.hostIdentity], mark.matches(task) { records[mark.id] = task }
        }
        return records
    }

    public func matches(_ task: TaskRecord) -> Bool {
        SessionIdentity.same(host, task.hostId) && SessionIdentity.same(taskId, task.id) && createdAtSecs == task.createdAtSecs &&
        SessionIdentity.same(task.sessionId, sessionId) && task.pid == pid && SessionIdentity.same(task.rexSession, rexSession) &&
        SessionIdentity.same(task.rexWindow, rexWindow) && SessionIdentity.same(task.rexBlock, rexBlock) && !hasResumed(task)
    }

    public func hasResumed(_ task: TaskRecord) -> Bool {
        SessionIdentity.same(task.hostId, host) && SessionIdentity.same(task.id, taskId) && task.createdAtSecs == createdAtSecs &&
        task.updatedAtSecs >= updatedAtSecs && (task.state == .working || task.state == .launching)
    }
}

/// Marks live in Application Support and are sealed to the original origin and pairing.
/// A damaged or unavailable file refuses the edit and preserves the previous marks.
public actor CompanionSessionArchive {
    public static let shared = CompanionSessionArchive()
    private let directory: URL
    private let name = "archived-sessions-v1"

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vapor/SessionArchive", isDirectory: true)
    }

    private func file(_ mode: RelayConnectionMode) throws -> PairedDeviceCache {
        guard let file = PairedDeviceCache(mode: mode, directory: directory, domain: "town.vapor.session-archive.v1") else {
            throw VaporClientError.unauthorized
        }
        return file
    }

    public func entries(_ mode: RelayConnectionMode) throws -> [String: CompanionArchivedSession] {
        let saved = try file(mode).read([String: CompanionArchivedSession].self, name: name) ?? [:]
        var result: [String: CompanionArchivedSession] = [:]
        // v1 keeps the original identifiers alongside the old joined key.
        // Reindex in memory. Only a subsequent archive edit writes the file.
        for (key, value) in saved {
            var entry = value
            entry.id = SessionIdentity.key(host: entry.host, id: entry.taskId)
            guard SessionIdentity.same(key, value.id),
                  SessionIdentity.same(key, entry.id) || SessionIdentity.same(key, "\(entry.host):\(entry.taskId)"),
                  result.updateValue(entry, forKey: entry.id) == nil else { throw CocoaError(.fileReadCorruptFile) }
        }
        return result
    }

    public func eraseLocalData(for mode: RelayConnectionMode) throws {
        try file(mode).remove(name)
    }

    public func update(_ entry: CompanionArchivedSession, archived: Bool,
                       mode: RelayConnectionMode) throws -> [String: CompanionArchivedSession] {
        var entries = try entries(mode)
        if archived {
            entries[entry.id] = entry
        } else if entries[entry.id] == entry {
            entries.removeValue(forKey: entry.id)
        } else { return entries }
        try file(mode).write(entries, name: name)
        return entries
    }

    func removeResumed(_ resumed: [CompanionArchivedSession], mode: RelayConnectionMode) throws -> [String: CompanionArchivedSession] {
        var entries = try entries(mode)
        for entry in resumed where entries[entry.id] == entry { entries.removeValue(forKey: entry.id) }
        try file(mode).write(entries, name: name)
        return entries
    }
}
#endif
