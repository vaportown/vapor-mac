import Foundation
import VaporMacCore

/// The prompt being written, kept in `relaunch-draft.txt` beside the unsettled prompts' file across the one
/// relaunch an update makes, so dictated or typed words in the composer are never dropped by
/// it. Written only just before an update relaunches; read and removed when the next store is
/// made. Only the app as a person runs it is given a file.
enum RelaunchDraft {
    static let fileName = "relaunch-draft.txt"
    /// Beside the unsettled prompts' file, so a render, a journey, or a test, which get none,
    /// get no draft file either.
    static func url(besidePendingDispatches pending: URL?) -> URL? {
        pending?.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    /// Writes the draft; an empty one removes the file.
    static func save(_ text: String, to url: URL, fileManager: FileManager = .default) throws {
        guard !text.isEmpty else {
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            return
        }
        try SessionMarksFile.writePrivately(Data(text.utf8), to: url, fileManager: fileManager)
    }

    /// The kept draft, removed as it is read so it comes back once.
    static func take(from url: URL, fileManager: FileManager = .default) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? fileManager.removeItem(at: url)
        let text = String(decoding: data, as: UTF8.self)
        return text.isEmpty ? nil : text
    }
}
