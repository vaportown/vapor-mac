// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// MARK: - Composer Attachment Model

/// A file the user attached to a prompt. User files are referenced in place by absolute path;
/// only pasted screenshots and collapsed pasted text live in the app's own attachments directory.
public struct ComposerAttachment: Identifiable, Equatable, Hashable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable {
        case folder
        case text
        case image
        case file
    }

    /// Stable unique id (independent of the path, so the same file can be re-attached after removal).
    public let id: String
    public let kind: Kind
    /// Absolute path on disk.
    public let path: String
    /// Short label for the chip.
    public let displayName: String
    /// The local file observed when the person chose this attachment. Older drafts have no revision.
    public let fileRevision: FileRevision?

    public struct FileRevision: Equatable, Hashable, Sendable, Codable {
        public let device: Int64, inode: UInt64, bytes: Int64, modifiedSeconds: Int64, modifiedNanoseconds: Int64

        public init(device: Int64, inode: UInt64, bytes: Int64, modifiedSeconds: Int64, modifiedNanoseconds: Int64) {
            self.device = device
            self.inode = inode
            self.bytes = bytes
            self.modifiedSeconds = modifiedSeconds
            self.modifiedNanoseconds = modifiedNanoseconds
        }
    }

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        path: String,
        displayName: String? = nil,
        fileRevision: FileRevision? = nil
    ) {
        self.id = id
        self.kind = kind
        self.path = path
        self.displayName = displayName ?? ComposerPrompt.displayName(forPath: path)
        self.fileRevision = fileRevision
    }

    /// The label when the prompt's one row of chips is tight: what it is for pasted content
    /// and images, whose names say little, and the name for a file or folder.
    public var compactName: String {
        switch kind {
        case .image: return "Image"
        case .text: return "Text"
        case .file, .folder: return displayName
        }
    }
}

// MARK: - Prompt Assembly

public enum ComposerPrompt {
    /// Heading that precedes the attachment path list in an assembled prompt.
    public static let attachmentsHeading = "Attached files:"

    /// File extensions (lowercase, no dot) treated as images.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"]

    /// Pasted text at or above either threshold becomes a "Pasted text" chip instead of inline text.
    public static let collapseByteThreshold = 2000
    public static let collapseLineThreshold = 20

    /// The prompt text sent to the daemon: the original nonblank text, then (when there are attachments) a blank line and
    /// "Attached files:" followed by one "- <absolute path>" line per attachment, in order, de-duplicated by path.
    /// With attachments but no text the prompt opens with "See the attached file(s)." so it still reads as a request.
    public static func assemble(text: String, attachments: [ComposerAttachment]) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
        let paths = uniquePaths(attachments)
        guard !paths.isEmpty else {
            return body
        }
        let lead = body.isEmpty ? attachmentsOnlyLead(count: paths.count) : body
        let list = paths.map { "- " + $0 }.joined(separator: "\n")
        return lead + "\n\n" + attachmentsHeading + "\n" + list
    }

    /// `prompt` opening with `@project`, which is how a prompt names the project it runs in.
    /// A prompt that already opens with a name keeps it, and a name the daemon would not
    /// read as one (anything but letters, digits, `-`, `_` and `.`) is left out.
    public static func aimed(_ prompt: String, at project: String?) -> String {
        let body = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let project, !project.isEmpty, !body.hasPrefix("@"),
              project.unicodeScalars.allSatisfy({ scalar in
                  scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "-_.".unicodeScalars.contains(scalar))
              }),
              !project.hasSuffix(".")
        else { return prompt }
        return "@\(project) \(prompt)"
    }

    /// Opening line of a prompt that has attachments and no text.
    public static func attachmentsOnlyLead(count: Int) -> String {
        count == 1 ? "See the attached file." : "See the attached files."
    }

    /// True when there is non-whitespace text or at least one attachment.
    public static func canSubmit(text: String, attachments: [ComposerAttachment]) -> Bool {
        if !attachments.isEmpty {
            return true
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether pasted text is long enough to become a "Pasted text" chip instead of inline text
    /// (>= 2000 UTF-8 bytes or >= 20 lines).
    public static func shouldCollapsePastedText(_ text: String) -> Bool {
        text.utf8.count >= collapseByteThreshold || lineCount(of: text) >= collapseLineThreshold
    }

    /// Number of lines in `text`. A single trailing line break does not start another line; empty text has none.
    public static func lineCount(of text: String) -> Int {
        guard let last = text.last else {
            return 0
        }
        var count = 1
        for character in text where character.isNewline {
            count += 1
        }
        if last.isNewline {
            count -= 1
        }
        return count
    }

    /// Chip label for collapsed pasted text, e.g. "Pasted text (42 lines)".
    public static func pastedTextDisplayName(for text: String) -> String {
        let lines = lineCount(of: text)
        return "Pasted text (\(lines) \(lines == 1 ? "line" : "lines"))"
    }

    /// Kind for a file path from its extension / directory flag (png, jpg, jpeg, gif, webp, heic, tiff, bmp → image).
    public static func kind(forPath path: String, isDirectory: Bool) -> ComposerAttachment.Kind {
        if isDirectory {
            return .folder
        }
        let name = lastPathComponent(of: path)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return .file
        }
        let ext = name[name.index(after: dot)...].lowercased()
        return imageExtensions.contains(ext) ? .image : .file
    }

    /// Chip label: file name, middle-truncated to `maxLength` characters (never below 3).
    public static func displayName(forPath path: String, maxLength: Int = 28) -> String {
        middleTruncated(lastPathComponent(of: path), maxLength: maxLength)
    }

    /// Keeps the start and the end (where the extension is) and puts a single "…" between them.
    public static func middleTruncated(_ value: String, maxLength: Int) -> String {
        let limit = max(maxLength, 3)
        guard value.count > limit else {
            return value
        }
        let head = limit / 2
        let tail = limit - 1 - head
        return String(value.prefix(head)) + "…" + String(value.suffix(tail))
    }

    // MARK: Internals

    static func uniquePaths(_ attachments: [ComposerAttachment]) -> [String] {
        var seen = Set<String>()
        return attachments.map(\.path).filter { isSendablePath($0) && seen.insert($0).inserted }
    }

    /// Whether a path can be listed in a prompt. Each attachment is one line of the prompt, so
    /// a path holding a line break or another control character could add lines that read as
    /// the person's own words. Such a path is never sent.
    public static func isSendablePath(_ path: String) -> Bool {
        !path.isEmpty && !path.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .control
                || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator
        }
    }

    /// Last path component without touching the file system; trailing slashes are ignored and "/" stays "/".
    static func lastPathComponent(of path: String) -> String {
        var trimmed = Substring(path)
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let slash = trimmed.lastIndex(of: "/") else {
            return String(trimmed)
        }
        let tail = trimmed[trimmed.index(after: slash)...]
        return tail.isEmpty ? String(trimmed) : String(tail)
    }
}

// MARK: - App-Created Attachment Files

/// File helpers for the directory that holds attachments the app itself creates (pasted screenshots and
/// collapsed pasted text). The user's own files are never copied, moved or deleted by these helpers.
public enum ComposerAttachmentFiles {
    /// Creates `directory` (and missing parents) owner-only (`0700`) when it does not exist yet.
    public static func ensureDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    /// A collision-resistant file name such as `pasted-image-20261205-140322-1a2b3c.png`.
    public static func fileName(
        prefix: String,
        fileExtension: String,
        date: Date = Date(),
        token: String = String(UUID().uuidString.prefix(6)).lowercased()
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(prefix)-\(formatter.string(from: date))-\(token).\(fileExtension)"
    }

    /// Writes `data` to `fileName` inside `directory` (created on demand) as an owner-only (`0600`) file.
    public static func write(_ data: Data, fileName: String, in directory: URL) throws -> URL {
        try ensureDirectory(directory)
        let url = directory.appendingPathComponent(fileName, isDirectory: false)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    /// Deletes regular files directly inside `directory` whose modification date is before `cutoff`.
    /// Sub-directories and symbolic links are left alone, and nothing outside `directory` is touched.
    /// Returns the names of the files it removed.
    @discardableResult
    public static func prune(directory: URL, olderThan cutoff: Date) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        var removed: [String] = []
        for name in names.sorted() {
            let path = directory.appendingPathComponent(name, isDirectory: false).path
            guard let attributes = try? fm.attributesOfItem(atPath: path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  modified < cutoff else {
                continue
            }
            if (try? fm.removeItem(atPath: path)) != nil {
                removed.append(name)
            }
        }
        return removed
    }
}
