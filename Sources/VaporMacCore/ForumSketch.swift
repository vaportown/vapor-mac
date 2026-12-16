// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The fixed-canvas sketch profile in vapor-diagrams. No markup, URLs or
/// commands are evaluated. A rejected sketch stays readable as a code block.
// spec[impl forum.page.diagrams]
public struct ForumSketch: Sendable, Decodable {
    public enum Kind: String, Decodable, Sendable { case frame, box, pill, label, arrow }
    public enum Pen: String, Decodable, Sendable { case ink, blue, orange, purple }
    public enum Alignment: String, Decodable, Sendable { case start, middle, end }
    public enum Face: String, Decodable, Sendable { case draw, mono }
    public enum Head: String, Decodable, Sendable { case none, arrow }

    public struct Item: Decodable, Sendable {
        public let kind: Kind
        public let x, y, width, height, size: Double?
        public let text: String?
        public let points: [[Double]]?
        public let copies: Int?
        public let dashed: Bool?
        public let head: Head?
        public let align: Alignment?
        public let color: Pen?
        public let font: Face?

        package var drawnWidth: Double { kind == .label ? 0 : width ?? 0 }
        package var drawnHeight: Double { kind == .label ? 0 : height ?? 0 }

        fileprivate func fits(width w: Double, height h: Double) -> Bool {
            if kind == .arrow {
                guard let points, (2...4).contains(points.count), text == nil else { return false }
                return points.allSatisfy { p in
                    p.count == 2 && (-w ... 2 * w).contains(p[0]) && (-h ... 2 * h).contains(p[1])
                }
            }
            guard points == nil, let x, let y, (0...w).contains(x), (0...h).contains(y) else { return false }
            if kind != .label {
                guard let width, let height, width >= 1, height >= 1,
                      x + width <= w, y + height <= h, (1...32).contains(copies ?? 1) else { return false }
                let extra = Double((copies ?? 1) - 1)
                guard x >= extra * 19, y + height + extra * 16 <= h else { return false }
            }
            if kind == .frame { return text == nil && (copies ?? 1) == 1 }
            return (4...256).contains(size ?? 36) && ForumSketch.readable(text, limit: 512)
        }
    }

    public let layout, id, ariaLabel: String
    public let width, height: Double
    public let items: [Item]

    private static func readable(_ text: String?, limit: Int) -> Bool {
        guard let text, text.utf8.count <= limit,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 10: true
            case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x206F: false
            default: true
            }
        }
    }

    public static func read(_ source: String) -> ForumSketch? {
        guard source.utf8.count <= 32_768,
              let value = try? JSONDecoder().decode(Self.self, from: Data(source.utf8)),
              value.layout == "sketch", readable(value.id, limit: 128), readable(value.ariaLabel, limit: 1024),
              (32...8192).contains(value.width), (32...8192).contains(value.height),
              (0.25...8.0).contains(value.width / value.height),
              (1...128).contains(value.items.count),
              value.items.allSatisfy({ $0.fits(width: value.width, height: value.height) }),
              value.items.reduce(0, { $0 + ($1.kind == .box || $1.kind == .pill ? $1.copies ?? 1 : 1) }) <= 256
        else { return nil }
        return value
    }
}
