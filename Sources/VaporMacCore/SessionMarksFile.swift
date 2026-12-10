// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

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

    /// Arguments that draw the app's views offscreen. A run with any of them keeps its
    /// marks in memory.
    public static let renderArguments: Set<String> = ["--render-snapshots", "--render-marketing"]

    /// The marks file for one run of the app, or nil to keep the marks in memory.
    ///
    /// - A render, a journey, or a test never gets a file, whatever else is set.
    /// - `VAPOR_MAC_MARKS_PATH` names the file.
    /// - A run with its own `VAPOR_MAC_STATE_PATH` and no marks path (a diagnostics run)
    ///   keeps its marks in memory, so the person's file is neither read nor written.
    /// - Only a plain run of the app uses `defaultURL`.
    ///
    /// `pathVariable` names the variable for another file kept under the same rules.
    public static func location(arguments: [String], environment: [String: String], isTesting: Bool,
                                pathVariable: String = "VAPOR_MAC_MARKS_PATH", defaultURL: () -> URL) -> URL? {
        let value = { (name: String) -> String? in
            environment[name].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        if isTesting || arguments.contains(where: renderArguments.contains) || value("VAPOR_MAC_MENU_BAR_JOURNEY") != nil {
            return nil
        }
        if let path = value(pathVariable) { return URL(fileURLWithPath: path) }
        if value("VAPOR_MAC_STATE_PATH") != nil { return nil }
        return defaultURL()
    }

    /// `~/Library/Application Support/Vapor/session-marks.json`.
    public static func defaultURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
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

    /// Writes a temporary file that is private (0600) from the moment it exists, then
    /// renames it over the old one, so a reader sees the old marks or the new and never a
    /// file readable by others.
    public static func save(_ marks: SessionMarks, to url: URL, fileManager: FileManager = .default) throws {
        try writePrivately(encode(marks), to: url, fileManager: fileManager)
    }

    /// The atomic, private write behind `save`, for the other files kept beside the marks.
    public static func writePrivately(_ data: Data, to url: URL, fileManager: FileManager = .default) throws {
        let directory = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: temporary.path]) }
        var written = 0
        let ok: Bool = data.withUnsafeBytes { buffer in
            while written < buffer.count {
                let n = write(fd, buffer.baseAddress!.advanced(by: written), buffer.count - written)
                if n <= 0 { return false }
                written += n
            }
            return fsync(fd) == 0
        }
        close(fd)
        guard ok, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
    }

    /// The file's size and modification time, to tell whether another process wrote it.
    public static func stamp(of url: URL, fileManager: FileManager = .default) -> String? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return nil }
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.intValue ?? -1
        return "\(size):\(date)"
    }
}
