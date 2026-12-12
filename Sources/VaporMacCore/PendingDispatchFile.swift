// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Prompts with no session yet, kept on disk so a relaunch (an update, a crash) never
/// loses one: one small JSON document, written whole and atomically like the marks file.
///
/// A missing, damaged, or newer file reads as "nothing kept". One that cannot be read is
/// moved aside, so later prompts are kept all the same. Unknown fields are ignored, and a
/// row that cannot be read is skipped without losing the others.
public enum PendingDispatchFile {
    public static let fileName = "pending-dispatches.json"
    public static let currentVersion = 1
    /// Names the file for one run, like `VAPOR_MAC_MARKS_PATH` does for the marks.
    public static let pathVariable = "VAPOR_MAC_PENDING_DISPATCHES_PATH"
    /// What a row that was queued when the app quit says after the relaunch.
    public static let interruptedMessage = "Vapor quit before the daemon answered, so it is not known whether this session opened."

    public enum LoadOutcome: Equatable, Sendable {
        case missing
        case loaded
        /// Read, but this many rows could not be. The whole file was first copied to
        /// `asideURL(for:)`, because the next save writes only the rows that were read.
        case loadedPartly(skipped: Int)
        /// Damaged, unreadable, or written by a newer app, and moved to `asideURL(for:)`.
        /// The list starts empty and the file is free to write.
        case setAside
        /// The same, and it could not be moved: nothing is written over it.
        case unusable
    }

    /// The file for one run of the app, or nil to keep the rows in memory. A render, a
    /// journey, a test, and a diagnostics run never get a file (see `SessionMarksFile.location`).
    public static func location(arguments: [String], environment: [String: String], isTesting: Bool,
                                defaultURL: () -> URL) -> URL? {
        SessionMarksFile.location(arguments: arguments, environment: environment, isTesting: isTesting,
                                  pathVariable: pathVariable, defaultURL: defaultURL)
    }

    /// `~/Library/Application Support/Vapor/pending-dispatches.json`.
    public static func defaultURL(fileManager: FileManager = .default) -> URL {
        SessionMarksFile.defaultURL(fileManager: fileManager).deletingLastPathComponent().appendingPathComponent(fileName)
    }

    // MARK: - Codec

    private struct Document: Decodable {
        var version: Int
        var rows: [Lossy<Row>]
    }

    /// Decodes to nil instead of failing the whole document.
    private struct Lossy<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }

    private struct Row: Codable {
        var id: String
        var prompt: String
        var composerText: String?
        var attachments: [Attachment]?
        var project: String?
        var provider: ProviderKind?
        var route: SessionModelPreference?
        var hostId: String?
        var launchID: String?
        /// Which daemon the prompt was sent to: `local:` with its address, or `relay:`
        /// with the relay's host. Never a token.
        var connection: String?
        /// The ids of the sessions listed when the prompt was sent.
        var knownSessions: [String]?
        var sentAtSecs: UInt64
        /// Absent while the prompt was queued.
        var failure: Failure?

        enum CodingKeys: String, CodingKey {
            case id, prompt, attachments, project, provider, route, failure, connection
            case composerText = "composer_text"
            case hostId = "host_id"
            case launchID = "launch_id"
            case knownSessions = "known_sessions"
            case sentAtSecs = "sent_at_secs"
        }
    }

    private struct Attachment: Codable {
        var id: String
        var kind: String
        var path: String
        var displayName: String

        enum CodingKeys: String, CodingKey {
            case id, kind, path
            case displayName = "display_name"
        }
    }

    private struct Failure: Codable {
        var cause: String
        var message: String
        // Readers that predate unconfirmed launches must keep watching for a late session.
        var unconfirmed: Bool?

        init(_ reason: PendingDispatch.FailureCause, message: String) {
            cause = (reason == .unconfirmed ? PendingDispatch.FailureCause.interrupted : reason).rawValue
            self.message = message
            unconfirmed = reason == .unconfirmed ? true : nil
        }

        var reason: PendingDispatch.FailureCause {
            let reason = PendingDispatch.FailureCause(rawValue: cause) ?? .refused
            return reason == .interrupted && unconfirmed == true ? .unconfirmed : reason
        }
    }

    public static func encode(_ rows: [PendingDispatch]) throws -> Data {
        struct Output: Encodable {
            var version: Int
            var rows: [Row]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(Output(version: currentVersion, rows: rows.map(row)))
    }

    /// The rows in `data`, or nil when it is not a document this app can read.
    public static func decode(_ data: Data) -> [PendingDispatch]? {
        decodeCounting(data)?.rows
    }

    /// The same, with the number of rows that could not be read and were left out.
    public static func decodeCounting(_ data: Data) -> (rows: [PendingDispatch], skipped: Int)? {
        guard let document = try? JSONDecoder().decode(Document.self, from: data),
              (1...currentVersion).contains(document.version) else { return nil }
        let rows = document.rows.compactMap { $0.value.flatMap(dispatch) }
        return (rows, document.rows.count - rows.count)
    }

    // Older versions discard unknown fields on save but round-trip the opaque
    // row ID. Preserve the launch in that ID without changing list identity.
    private static let receiptPrefix = "dispatch-receipt-v1:"

    private static func identity(_ row: Row) -> (id: String, launch: String?)? {
        var id = row.id
        var launch = row.launchID
        if id.hasPrefix(receiptPrefix) {
            let payload = id.dropFirst(receiptPrefix.count)
            guard let separator = payload.firstIndex(of: ":") else { return nil }
            let saved = String(payload[..<separator])
            guard launch == nil || launch == saved else { return nil }
            launch = saved
            id = String(payload[payload.index(after: separator)...])
        }
        if let launch {
            guard launch.utf8.count == 32,
                  launch.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  row.route != nil, let host = row.hostId,
                  !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        guard !id.isEmpty, !id.hasPrefix(receiptPrefix) else { return nil }
        return (id, launch)
    }

    // Older readers keep a local receipt only with a model route. Reserve a key
    // outside both the URL and Unix socket forms so a downgrade preserves the
    // row without ever offering it on a model queue.
    private static let local = RelayConnectionMode.local(.defaultLocal).connectionKey
    private static let providerReceipt = RelayConnectionMode.localKeyPrefix + "provider-receipt-v1:"

    private static func row(_ pending: PendingDispatch) -> Row {
        let pinned = pending.launchID != nil && pending.canTrackLaunch ? pending.provider : nil
        return Row(
            id: pending.launchID.map { "\(receiptPrefix)\($0):\(pending.id)" } ?? pending.id,
            prompt: pending.prompt,
            composerText: pending.composerText,
            attachments: pending.attachments.isEmpty ? nil : pending.attachments.map {
                Attachment(id: $0.id, kind: $0.kind.rawValue, path: $0.path, displayName: $0.displayName)
            },
            project: pending.project,
            provider: pinned == nil ? pending.provider : nil,
            route: pinned == nil ? pending.route : .init(),
            hostId: pending.hostId,
            launchID: pending.launchID,
            connection: pinned.map { providerReceipt + $0.rawValue } ?? pending.connection,
            knownSessions: pending.knownSessions.map { $0.sorted() },
            sentAtSecs: pending.sentAtSecs,
            failure: pending.failureCause.map { Failure($0, message: pending.failureMessage ?? "") }
        )
    }

    private static func dispatch(_ row: Row) -> PendingDispatch? {
        guard let identity = identity(row), !row.prompt.isEmpty,
              (row.provider != nil) != (row.route != nil) else { return nil }
        var row = row
        if let key = row.connection, key.hasPrefix(providerReceipt) {
            let provider = ProviderKind(rawValue: String(key.dropFirst(providerReceipt.count)))
            guard identity.launch != nil, row.route == .init(), provider.localLaunchArgument != nil else { return nil }
            row.provider = provider
            row.route = nil
            row.connection = local
        }
        // A cause from a newer app reads as a known failure: never as one that adopts a session.
        let phase: PendingDispatch.Phase = row.failure.map {
            .failed($0.message, $0.reason)
        } ?? .queued
        return PendingDispatch(
            id: identity.id,
            prompt: row.prompt,
            composerText: row.composerText ?? row.prompt,
            // An attachment of a kind this app does not know is left out; its text is
            // already part of the prompt.
            attachments: (row.attachments ?? []).compactMap { item in
                ComposerAttachment.Kind(rawValue: item.kind).map {
                    ComposerAttachment(id: item.id, kind: $0, path: item.path, displayName: item.displayName)
                }
            },
            project: row.project,
            provider: row.provider,
            route: row.route,
            hostId: row.hostId,
            launchID: identity.launch,
            connection: row.connection,
            knownSessions: row.knownSessions.map(Set.init),
            createdAtSecs: row.sentAtSecs,
            phase: phase
        )
    }

    // MARK: - Reading and writing

    /// Where a file that cannot be read is kept: one copy, replaced by the next.
    public static func asideURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).unreadable")
    }

    /// Reads the kept rows. A file that cannot be read is moved aside so that one bad
    /// write, or a file from a newer app, does not stop prompts from being kept.
    public static func load(from url: URL, fileManager: FileManager = .default) -> ([PendingDispatch], LoadOutcome) {
        guard fileManager.fileExists(atPath: url.path) else { return ([], .missing) }
        let aside = asideURL(for: url)
        if let data = try? Data(contentsOf: url), let read = decodeCounting(data) {
            guard read.skipped > 0 else { return (read.rows, .loaded) }
            // The rows that could not be read would be gone after the next save.
            try? fileManager.removeItem(at: aside)
            try? fileManager.copyItem(at: url, to: aside)
            return (read.rows, .loadedPartly(skipped: read.skipped))
        }
        try? fileManager.removeItem(at: aside)
        do {
            try fileManager.moveItem(at: url, to: aside)
            return ([], .setAside)
        } catch {
            return ([], .unusable)
        }
    }

    /// Writes the rows privately (0600) and atomically. With no rows the file is removed,
    /// so a prompt is on disk only while it has no session.
    public static func save(_ rows: [PendingDispatch], to url: URL, fileManager: FileManager = .default) throws {
        guard !rows.isEmpty else {
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            return
        }
        try SessionMarksFile.writePrivately(encode(rows), to: url, fileManager: fileManager)
    }
}
