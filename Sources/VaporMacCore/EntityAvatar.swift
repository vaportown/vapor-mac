// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// The shared block pattern used by the app and by older clients requesting an icon PNG.
public struct EntityAvatar: Equatable, Sendable {
    public enum Kind: String, Sendable { case session, mission }
    public static let background: UInt32 = 0x18202B
    private static let palette: [UInt32] = [0x71D4CB, 0xF8A86A, 0xB5A2FF, 0xF689A4,
                                           0x91D382, 0x8EBEFF, 0xE8CF6C, 0xDA9DE3]
    public let accent: UInt32
    // Each row uses three bits for the two outer columns, the two inner columns, and the center.
    private let rows: [UInt8]

    /// spec[impl session.grid.silhouette]
    /// Only the Mac grid supplies this local colour. Keep the shared and
    /// persisted avatar seed independent of any session text.
    package static func topicAccent(_ topic: Int) -> UInt32? {
        palette.indices.contains(topic) ? palette[topic] : nil
    }

    public init(kind: Kind, id: String, topic: Int? = nil) {
        let digest = Array(SHA256.hash(data: Data(("vapor.avatar.v1/" + kind.rawValue + "/" + id).utf8)))
        let subject = kind == .session ? topic.flatMap(Self.topicAccent) : nil
        accent = subject ?? Self.palette[Int(digest[0] % 8)]
        rows = [kind == .session ? 1 : 4] + digest[1...4].map { byte in
            let row = byte & 7
            return row == 0 ? 2 : row
        }
    }

    /// Older hosts project their first-party tile before they have persisted its digest.
    /// Match its precise glyph and color for either shipped seed format. Custom presenters
    /// keep their own images, colors, and composition with the native tile.
    static func matchesSessionPresenter(record: VaporTask, glyph: String?, accent: String?) -> Bool {
        guard let glyph, let accent else { return false }
        let glyphs = ["\u{f06a9}", "\u{f01a8}", "\u{f04c5}", "\u{f029a}", "\u{f0318}", "\u{f048b}"]
        guard glyphs.contains(glyph) else { return false }
        if let art = record.facets["session-art"] {
            return (art["fallback_glyph"]?.stringValue ?? glyphs[0]) == glyph &&
                (art["accent_hex"]?.stringValue ?? "#e85d2a").lowercased() == accent.lowercased()
        }
        let old = Array(SHA256.hash(data: Data((record.project + ":" + record.title).utf8)))
        let oldColors = [VaporSurfaceTokens.claude, VaporSurfaceTokens.codex, VaporSurfaceTokens.antigravity,
                         VaporSurfaceTokens.provider4, VaporSurfaceTokens.provider5, VaporSurfaceTokens.provider6]
        guard accent.first == "#", accent.utf8.count == 7, let rgb = UInt32(accent.dropFirst(), radix: 16) else { return false }
        if glyph == glyphs[Int(old[1]) % 6], rgb == oldColors[Int(old[0]) % 6] { return true }
        let current = Array(SHA256.hash(data: Data(("vapor.avatar.v1/session/" + record.id).utf8)))
        return glyph == glyphs[Int(current[5]) % 6] && rgb == palette[Int(current[0]) % 8]
    }

    /// Coordinates include the one-cell margin around the 5×5 pattern.
    public func isLit(column: Int, row: Int) -> Bool {
        guard (1...5).contains(column), (1...5).contains(row) else { return false }
        return rows[row - 1] & (1 << min(column - 1, 5 - column)) != 0
    }
}
#endif
