// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension PhoneSessions {
    // spec[impl session.live.phone]
    // A host can omit this attachment. It carries no request or action.
    struct Views: Codable, Equatable, Sendable {
        let version: Int
        let session: String
        let started: UInt64
        let panels: [Panel]

        func matches(_ sessions: [Row]) -> Bool {
            version == 1 && sessions.count == 1 && sessions[0].id == session
                && sessions[0].started == started && panels.count <= 2
                && Set(panels.map(\.scope)).count == panels.count && panels.allSatisfy(\.valid)
        }
    }

    public struct Panel: Codable, Equatable, Sendable {
        public enum Scope: String, Codable, Sendable { case session, mission }

        public struct Item: Codable, Equatable, Identifiable, Sendable {
            public let id, label, note: String
            public let previous, current: UInt32?
        }

        public let scope: Scope
        public let title, result, finding: String
        public let revision, at: UInt64
        public let unit: String?
        public let above: UInt32?
        public let filtered, bars, pinned: Bool
        public let kept: Set<String>
        public let rows: [Item]

        public func highlighted(_ item: Item) -> Bool {
            guard let above else { return kept.contains(item.id) }
            return item.current.map { $0 > above } ?? true
        }

        public func display(filtered: Bool, byName: Bool) -> [Item] {
            let values = filtered ? rows.filter(highlighted) : rows
            return byName ? values.sorted { $0.label < $1.label } : values
        }

        fileprivate var valid: Bool {
            guard rows.count <= 128, revision > 0, Self.text(title, 96), Self.text(result, 64),
                  Self.text(finding, 128), (unit == nil) == (above == nil),
                  unit.map({ Self.text($0, 12) }) ?? true, (above ?? 0) <= 999_999_999 else { return false }
            let ids = Set(rows.map(\.id))
            guard ids.count == rows.count, kept.isSubset(of: ids) else { return false }
            return rows.allSatisfy { row in
                (1...64).contains(row.id.utf8.count) && row.id.utf8.allSatisfy { byte in
                    switch byte {
                    case 45, 46, 48...57, 65...90, 95, 97...122: true
                    default: false
                    }
                } && Self.text(row.label, 192) && (row.note.isEmpty || Self.text(row.note, 512))
                    && [row.previous, row.current].compactMap { $0 }.allSatisfy { above != nil && $0 <= 999_999_999 }
            }
        }

        private static func text(_ s: String, _ bound: Int) -> Bool {
            guard (1...bound).contains(s.utf8.count), !s.allSatisfy(\.isWhitespace) else { return false }
            return s.unicodeScalars.allSatisfy {
                switch $0.value {
                case 0...31, 127...159, 0x61C, 0x200B, 0x200E, 0x200F, 0x2028...0x202E, 0x2060...0x206F,
                     0xFEFF, 0xFFF9...0xFFFB, 0x10EEEE: false
                default: true
                }
            }
        }
    }
}
