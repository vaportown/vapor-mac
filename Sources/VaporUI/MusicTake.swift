// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import CryptoKit
import Foundation
import VaporMacCore

/// The local Music project and its audio are two independently verified
/// Files. Verify the project hash on the tab before exposing its score.
package struct MusicTake: Sendable {
    package static let audioLimit = 44 + 44_100 * 4 * 240
    let title: String
    let credits: String
    let project: Data
    let audioID: String

    package static func fileID(_ value: String) -> Bool {
        value.utf8.count == 28 && value.hasPrefix("f_")
            && value.utf8.dropFirst(2).allSatisfy { "0123456789abcdefghjkmnpqrstvwxyz".utf8.contains($0) }
    }

    struct Metadata: Decodable, Sendable {
        let id: String
        let bytes: Int
        let sha256: String
        let mime: String
        let name: String

        func accepts(id: String, project: Bool) -> Bool {
            guard self.id == id, MusicTake.fileID(id), sha256.utf8.count == 64 else { return false }
            if project {
                return (1...128 * 1024).contains(bytes) && (mime == "application/vnd.vapor.music+json"
                    || (mime == "application/octet-stream" && name.lowercased().hasSuffix(".vmusic")))
            }
            return mime == "audio/wav" && (48...MusicTake.audioLimit).contains(bytes)
        }

        func matches(_ data: Data) -> Bool {
            bytes == data.count && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sha256
        }
    }

    private struct Project: Decodable {
        let version: UInt8
        let score: String
        let credits: [Credit]
    }

    private struct Credit: Decodable {
        let section: UInt8
        let part: String
        let source: String
        let model: String
        let start: UInt32?
        let end: UInt32?
        let lane: String?

        var valid: Bool {
            let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8
            guard section < 128, source == "self-reported", !part.isEmpty,
                  part.utf8.allSatisfy(letters.contains), model.utf8.count <= 96,
                  let first = model.utf8.first, letters.contains(first),
                  model.utf8.allSatisfy({ letters.contains($0) || "._ /:+@-".utf8.contains($0) }) else { return false }
            if let start, let end { return start < end && lane.map(acceptable) != false }
            return start == nil && end == nil && lane == nil
        }
    }

    private static func acceptable(_ text: String) -> Bool {
        !text.isEmpty && !text.unicodeScalars.contains {
            $0.properties.generalCategory == .control || [0x061c, 0x200e, 0x200f].contains($0.value)
                || (0x2028...0x202e).contains($0.value) || (0x2066...0x206f).contains($0.value)
        }
    }

    init(bytes: Data, audioID: String) throws {
        let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        let validKeys: Set<String> = ["section", "part", "source", "model", "start", "end", "lane"]
        guard Self.fileID(audioID), bytes.count <= 128 * 1024, raw?.count == 3,
              let credits = raw?["credits"] as? [[String: Any]], credits.allSatisfy({ Set($0.keys).isSubset(of: validKeys) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let project = try JSONDecoder().decode(Project.self, from: bytes)
        let score = project.score
        let parts = score.split(separator: "/", omittingEmptySubsequences: false)
        guard project.version == 1, score.hasPrefix("v19.") || score.hasPrefix("v19/"),
              Self.acceptable(score), score.utf16.count <= 65_536,
              !score.contains(where: { $0.isWhitespace || "%?#".contains($0) }),
              let head = parts.first, parts.dropFirst().contains(where: { part in
                  guard let first = part.utf8.first, (65...90).contains(first), let separator = part.firstIndex(of: "=") else {
                      return false
                  }
                  return part.index(after: separator) < part.endIndex
              }), project.credits.allSatisfy(\.valid) else { throw CocoaError(.fileReadCorruptFile) }
        let name = head.dropFirst(4)
        title = name.isEmpty ? "Saved take" : name.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        let models = Set(project.credits.map(\.model)).sorted().joined(separator: ", ")
        self.credits = models.isEmpty ? "No clip credits" : models + " · self-reported"
        self.project = bytes
        self.audioID = audioID
    }

    static func isWAV(_ audio: Data) -> Bool {
        guard (48...audioLimit).contains(audio.count), audio.count % 4 == 0 else { return false }
        let bytes = Array(audio.prefix(44))
        func word(_ start: Int) -> Int {
            bytes[start..<start + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        return bytes[..<4].elementsEqual("RIFF".utf8) && word(4) == audio.count - 8
            && bytes[8..<16].elementsEqual("WAVEfmt ".utf8) && word(16) == 16
            && word(20) == 0x20001 && word(24) == 44_100 && word(28) == 176_400
            && word(32) == 0x100004 && bytes[36..<40].elementsEqual("data".utf8)
            && word(40) == audio.count - 44
    }

    // spec[impl app.music.project]
    static func load(_ library: PanelLibrary, _ scope: FieldSubject, tab: ConversationPanel.Tab) async throws -> Self {
        let ids = tab.target?.components(separatedBy: ":") ?? []
        guard tab.app == .music, ids.count == 2, ids.allSatisfy(fileID), ids[0] != ids[1] else {
            throw CocoaError(.coderInvalidValue)
        }
        let bytes = try await read(library, scope, id: ids[0], projectTab: tab.id)
        return try Self(bytes: bytes, audioID: ids[1])
    }

    func preview(_ library: PanelLibrary, _ scope: FieldSubject) async throws -> SelectedMediaSource {
        let audio = try await Self.read(library, scope, id: audioID, projectTab: nil)
        guard Self.isWAV(audio), let stream = SelectedMediaSource.openVerifiedAudio(audio) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return stream
    }

    private static func read(_ library: PanelLibrary, _ scope: FieldSubject, id: String, projectTab: String?) async throws -> Data {
        let response = try await library.run(scope, .meta, id, Data())
        let meta = try JSONDecoder().decode(Metadata.self, from: response)
        guard meta.accepts(id: id, project: projectTab != nil),
              projectTab.map({ $0 == "take-" + meta.sha256 }) != false else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let bytes = try await library.run(scope, .cat, id, Data())
        guard meta.matches(bytes) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        return bytes
    }
}
#endif
