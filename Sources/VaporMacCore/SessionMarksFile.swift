import Foundation

/// The grid's marks on disk: one JSON document, written whole and atomically (a temporary
/// file renamed over the old one), so a crash leaves either the old marks or the new.
///
/// A missing file starts empty. A file that cannot be read, cannot be decoded, or comes
/// from a newer app is moved aside with a suffix and the grid starts empty; nothing is
/// written over it, and nothing here can end or delete a session.
public enum SessionMarksFile {
    public enum LoadOutcome: Equatable, Sendable {
        case missing
        case loaded
        /// The damaged or newer file now lives at this path.
        case setAside(String)
        /// The file could not be read or moved. The marks stay in memory and nothing is
        /// written, so the file is left exactly as it was.
        case unwritable
    }

    public static let fileName = "session-marks.json"

    /// `~/Library/Application Support/Vapor/session-marks.json`.
    public static func defaultURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Vapor", isDirectory: true).appendingPathComponent(fileName)
    }

    public static func decode(_ data: Data) throws -> SessionMarks {
        try JSONDecoder().decode(SessionMarks.self, from: data)
    }

    public static func encode(_ marks: SessionMarks) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(marks)
    }

    public static func load(from url: URL, now: Date = Date(), fileManager: FileManager = .default) -> (SessionMarks, LoadOutcome) {
        guard fileManager.fileExists(atPath: url.path) else { return (SessionMarks(), .missing) }
        let reason: String
        if let data = try? Data(contentsOf: url) {
            if let marks = try? decode(data) {
                if marks.version == SessionMarks.currentVersion { return (marks, .loaded) }
                reason = "v\(marks.version)"
            } else {
                reason = "damaged"
            }
        } else {
            reason = "unreadable"
        }
        let stamp = Int64(now.timeIntervalSince1970 * 1000)
        let aside = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).\(reason)-\(stamp)")
        do {
            try fileManager.moveItem(at: url, to: aside)
            return (SessionMarks(), .setAside(aside.path))
        } catch {
            return (SessionMarks(), .unwritable)
        }
    }

    public static func save(_ marks: SessionMarks, to url: URL, fileManager: FileManager = .default) throws {
        let directory = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        try encode(marks).write(to: url, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
