// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A Forum post can carry a read-only subset of the existing ViewNode wire format.
public enum ForumInlinePanel {
    private static let fence = "```vapor-view-v1"
    private static let maximumPostBytes = 8192

    public static func isCandidate(_ post: String) -> Bool {
        post.hasPrefix(fence) && post.utf8.prefix(maximumPostBytes + 1).count <= maximumPostBytes
    }

    public static func read(_ post: String) -> VaporViewNode? {
        guard isCandidate(post) else { return nil }
        let lines = post.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        var body = lines[...]
        if body.last?.isEmpty == true { body = body.dropLast() }
        guard body.count >= 3, body.first == Substring(fence), body.last == "```" else { return nil }
        let bytes = Data(body.dropFirst().dropLast().joined(separator: "\n").utf8)
        guard PortableViewJSON.accepts(bytes), let value = try? JSONDecoder().decode(JSONValue.self, from: bytes) else { return nil }
        var budget = Budget()
        guard budget.admits(value, depth: 0) else { return nil }
        return VaporAppCoreBridge.nativeSlot(value, task: nil)
    }

    private struct Budget {
        var nodes = 8
        var rows = 24

        mutating func admits(_ value: JSONValue, depth: Int) -> Bool {
            guard nodes > 0, depth <= 3, case let .object(node) = value else { return false }
            nodes -= 1
            switch node["kind"]?.stringValue {
            case "key_value_card":
                guard Set(node.keys) == ["kind", "title", "rows"], Self.text(node["title"], limit: 96),
                      let entries = node["rows"]?.arrayValue, (1...8).contains(entries.count),
                      entries.count <= rows else { return false }
                rows -= entries.count
                return entries.allSatisfy { entry in
                    guard let pair = entry.arrayValue, pair.count == 2 else { return false }
                    return Self.text(pair[0], limit: 64) && Self.text(pair[1], limit: 256)
                }
            case "stack":
                guard Set(node.keys).isSubset(of: ["kind", "axis", "gap_pt", "children"]),
                      node["axis"]?.stringValue == "vertical", let items = node["children"]?.arrayValue,
                      (1...4).contains(items.count) else { return false }
                if let gap = node["gap_pt"] {
                    guard case let .int(points) = gap, (0...16).contains(points) else { return false }
                }
                for child in items {
                    guard admits(child, depth: depth + 1) else { return false }
                }
                return true
            default:
                return false
            }
        }

        private static func text(_ value: JSONValue?, limit: Int) -> Bool {
            guard let text = value?.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= limit else { return false }
            return text.unicodeScalars.allSatisfy { scalar in
                switch scalar.value {
                case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x206F: false
                default: true
                }
            }
        }
    }
}
