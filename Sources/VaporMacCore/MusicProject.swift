// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The desktop and iPhone players read the exact project a person chose.
/// A project contains only the score and its local clip credits. The WAV
/// remains a separate selection, and the player link never includes it.
// spec[impl app.music.project]
public struct MusicProject: Sendable {
    public static let limit = 128 * 1024
    // Vapor Music renders four seconds of effects after the last note of a
    // score up to 240 seconds long, at 44.1 kHz in stereo 16-bit PCM.
    public static let audioLimit = 44 + (240 + 4) * 44_100 * 4
    public let title: String
    public let credits: String
    public let playerLink: String?
    public let bytes: Data
    public let score: String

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
        !text.isEmpty && text.unicodeScalars.allSatisfy(visible)
    }

    private static func visible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x206f: return false
        default: return scalar.properties.generalCategory != .control
        }
    }

    private static func validScore(_ score: String) -> Bool {
        guard score.utf16.count <= 65_536, score.hasPrefix("v19.") || score.hasPrefix("v19/") else { return false }
        return score.unicodeScalars.allSatisfy { scalar in
            if scalar.isASCII {
                switch scalar.value {
                case 0...32, 35, 37, 63, 127: return false // Controls, space, #, % and ?.
                default: return true
                }
            }
            return visible(scalar) && !scalar.properties.isWhitespace && scalar.value != 0xFEFF
        }
    }

    public init(bytes: Data) throws {
        guard PortableViewJSON.acceptsMusicProject(bytes) else { throw CocoaError(.fileReadCorruptFile) }
        let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        let validKeys: Set<String> = ["section", "part", "source", "model", "start", "end", "lane"]
        guard raw?.count == 3,
              let credits = raw?["credits"] as? [[String: Any]], credits.allSatisfy({ Set($0.keys).isSubset(of: validKeys) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let project = try JSONDecoder().decode(Project.self, from: bytes)
        let score = project.score
        // Reject an oversized score before walking its graphemes or looking for parts.
        guard project.version == 1, Self.validScore(score) else { throw CocoaError(.fileReadCorruptFile) }
        let parts = score.split(separator: "/", omittingEmptySubsequences: false)
        guard let head = parts.first, parts.dropFirst().contains(where: { part in
                  guard let first = part.utf8.first, (65...90).contains(first), let separator = part.firstIndex(of: "=") else {
                      return false
                  }
                  return part.index(after: separator) < part.endIndex
              }), project.credits.allSatisfy(\.valid) else { throw CocoaError(.fileReadCorruptFile) }
        let name = head.dropFirst(4)
        // Match vapor-music link. URL parsing treats each slash as a separator
        // even when a combining mark makes it part of a larger Swift Character.
        let dotSegment = score.utf8.split(separator: 47).contains {
            $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8)
        }
        playerLink = score.utf8.contains(92) || dotSegment ? nil : Self.link(to: score)
        title = name.isEmpty ? "Saved take" : name.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        let models = Set(project.credits.map(\.model)).sorted().joined(separator: ", ")
        self.credits = models.isEmpty ? "No clip credits" : models + " · self-reported"
        self.bytes = bytes
        self.score = score
    }

    /// Match vapor-music scoreURL. The path limit counts encoded ASCII
    /// bytes, including /music/. A longer score travels in the fragment.
    private static func link(to score: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var path = [UInt8]()
        path.reserveCapacity(score.utf8.count)
        for byte in score.utf8 {
            switch byte {
            case 0...32, 34, 35, 60, 62, 63, 94, 96, 123, 125, 127...255:
                path.append(37)
                path.append(hex[Int(byte >> 4)])
                path.append(hex[Int(byte & 15)])
            default:
                path.append(byte)
            }
        }
        let start = path.count + "/music/".utf8.count <= 6144 ? "/music/" : "/music/play/#/"
        return "https://vapor.town" + start + String(decoding: path, as: UTF8.self)
    }

    public static func isWAV(_ audio: Data) -> Bool {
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
}
