import Foundation

/// Prompts with no session yet, kept on disk so a relaunch (an update, a crash) never
/// loses one: one small JSON document, written whole and atomically like the marks file.
///
/// A missing, damaged, or newer file reads as "nothing kept" and is left as it is. Unknown
/// fields are ignored, and a row that cannot be read is skipped without losing the others.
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
        /// Damaged, unreadable, or written by a newer app. Nothing is written over it.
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
        var provider: ProviderKind
        var hostId: String?
        var sentAtSecs: UInt64
        /// Absent while the prompt was queued.
        var failure: Failure?

        enum CodingKeys: String, CodingKey {
            case id, prompt, attachments, project, provider, failure
            case composerText = "composer_text"
            case hostId = "host_id"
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
        guard let document = try? JSONDecoder().decode(Document.self, from: data),
              (1...currentVersion).contains(document.version) else { return nil }
        return document.rows.compactMap { $0.value.flatMap(dispatch) }
    }

    private static func row(_ pending: PendingDispatch) -> Row {
        Row(
            id: pending.id,
            prompt: pending.prompt,
            composerText: pending.composerText,
            attachments: pending.attachments.isEmpty ? nil : pending.attachments.map {
                Attachment(id: $0.id, kind: $0.kind.rawValue, path: $0.path, displayName: $0.displayName)
            },
            project: pending.project,
            provider: pending.provider,
            hostId: pending.hostId,
            sentAtSecs: pending.sentAtSecs,
            failure: pending.failureCause.map { Failure(cause: $0.rawValue, message: pending.failureMessage ?? "") }
        )
    }

    private static func dispatch(_ row: Row) -> PendingDispatch? {
        guard !row.id.isEmpty, !row.prompt.isEmpty else { return nil }
        // A cause from a newer app reads as a plain failure: never as one that adopts a session.
        let phase: PendingDispatch.Phase = row.failure.map {
            .failed($0.message, PendingDispatch.FailureCause(rawValue: $0.cause) ?? .refused)
        } ?? .queued
        return PendingDispatch(
            id: row.id,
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
            hostId: row.hostId,
            createdAtSecs: row.sentAtSecs,
            phase: phase
        )
    }

    // MARK: - Reading and writing

    public static func load(from url: URL, fileManager: FileManager = .default) -> ([PendingDispatch], LoadOutcome) {
        guard fileManager.fileExists(atPath: url.path) else { return ([], .missing) }
        guard let data = try? Data(contentsOf: url), let rows = decode(data) else { return ([], .unusable) }
        return (rows, .loaded)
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
