// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import VaporMacCore

/// The prompt being written, kept in `relaunch-draft.txt` beside the unsettled prompts' file
/// across the one relaunch an update makes, so dictated or typed words in the composer are
/// never dropped by it. Written only just before an update relaunches, with the build that
/// wrote it and when. Read once, when the next store is made, and always removed then: it is
/// put back when it is at most `maxAge` old, whatever the build, so the words also come back
/// when the install failed and the same build relaunched. A draft left by a relaunch that never
/// came is not put back at some much later launch.
/// Only the app as a person runs it is given a file.
enum RelaunchDraft {
    static let fileName = "relaunch-draft.txt"
    /// An update relaunches within seconds of the write; ten minutes allows a slow install.
    static let maxAge: TimeInterval = 10 * 60
    /// Larger than any draft the composer holds; a larger file is not read.
    static let maxBytes = 4 * 1024 * 1024

    private struct Document: Codable {
        var build: String
        var savedAt: Double
        var text: String
        var sourceDigest: Data?
    }

    /// Beside the unsettled prompts' file, so a render, a journey, or a test, which get none,
    /// get no draft file either.
    static func url(besidePendingDispatches pending: URL?) -> URL? {
        pending?.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    /// Writes the draft with the build writing it and the time; an empty one removes the file.
    static func save(_ text: String, build: String, now: Date, to url: URL, sourceText: String? = nil, fileManager: FileManager = .default) throws {
        guard !text.isEmpty else {
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            return
        }
        let data = try JSONEncoder().encode(Document(build: build, savedAt: now.timeIntervalSince1970, text: text, sourceDigest: sourceText.map { Data(SHA256.hash(data: Data($0.utf8))) }))
        try SessionMarksFile.writePrivately(data, to: url, fileManager: fileManager)
    }

    /// Why a kept draft was or was not put back.
    enum Outcome: Equatable {
        case missing
        /// Put back; `buildChanged` is false when the update did not install.
        case restored(String, buildChanged: Bool)
        /// Not a regular file owned by this user, or too large: removed unread.
        case refused
        /// Unreadable, empty, older than `maxAge`, or dated in the future: removed.
        case discarded
    }

    /// Reads and removes the kept draft. It comes back within `maxAge`, from any build.
    static func take(from url: URL, build: String, now: Date, currentText: String? = nil, fileManager: FileManager = .default) -> Outcome {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        // Removed in every case: a link itself, never what it points at; an empty folder too.
        defer { if unlink(url.path) != 0 { rmdir(url.path) } }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= off_t(maxBytes) else {
            return .refused
        }
        // Opened without following a link swapped in since the check.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return .refused }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: maxBytes + 1), data.count <= maxBytes,
              let document = try? JSONDecoder().decode(Document.self, from: data) else {
            return .discarded
        }
        let age = now.timeIntervalSince1970 - document.savedAt
        guard age >= 0, age <= maxAge, !document.text.isEmpty else { return .discarded }
        if let currentText {
            // Pre-checkpoint builds never recorded the source revision. A saved newer draft wins.
            let matches = document.sourceDigest.map { Data(SHA256.hash(data: Data(currentText.utf8))) == $0 }
                ?? (currentText == document.text)
            guard matches else { return .discarded }
        }
        return .restored(document.text, buildChanged: document.build != build)
    }
}
