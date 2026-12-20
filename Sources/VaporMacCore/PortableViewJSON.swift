// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Validate portable view documents before handing them to Foundation. Foundation accepts
/// trailing commas and may select a different duplicate member than a browser does.
public enum PortableViewJSON {
    public static func accepts(_ data: Data, unsignedIntegersOnly: Bool = false) -> Bool {
        guard data.count <= 8192 else { return false }
        return valid(data, unsignedIntegersOnly: unsignedIntegersOnly)
    }

    /// A local selection can describe up to 1,024 rows to support offline withdrawal.
    /// Codes and imported files still use the smaller portable limit.
    public static func acceptsLocalSessionSelection(_ data: Data) -> Bool {
        guard data.count <= 512 * 1024 else { return false }
        return valid(data, unsignedIntegersOnly: true)
    }

    /// A proposal can include both the old and new 4 KiB instructions, with
    /// escaping. Use the same duplicate-key and unsigned-number checks.
    package static func acceptsMissionEdit(_ data: Data) -> Bool {
        data.count <= MissionEdit.responseLimit && valid(data, unsignedIntegersOnly: true)
    }

    /// The Apple panel and the web player must agree on the selected score.
    static func acceptsMusicProject(_ data: Data) -> Bool {
        data.count <= MusicProject.limit && valid(data, unsignedIntegersOnly: true)
    }

    private static func valid(_ data: Data, unsignedIntegersOnly: Bool) -> Bool {
        guard !data.isEmpty else { return false }
        var parser = Parser(bytes: Array(data), unsignedIntegersOnly: unsignedIntegersOnly)
        guard parser.value(depth: 0) else { return false }
        parser.whitespace()
        return parser.next == nil
    }

    private struct Parser {
        let bytes: [UInt8]
        let unsignedIntegersOnly: Bool
        var index = 0
        var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func take(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            index += 1
            return true
        }

        mutating func whitespace() {
            while let byte = next, byte == 32 || byte == 9 || byte == 10 || byte == 13 { index += 1 }
        }

        mutating func value(depth: Int) -> Bool {
            guard depth <= 16 else { return false }
            whitespace()
            switch next {
            case 123: return collection(object: true, depth: depth)
            case 91: return collection(object: false, depth: depth)
            case 34: return string() != nil
            case 116: return literal("true")
            case 102: return literal("false")
            case 110: return literal("null")
            default: return number()
            }
        }

        mutating func collection(object: Bool, depth: Int) -> Bool {
            index += 1
            let close: UInt8 = object ? 125 : 93
            whitespace()
            if take(close) { return true }
            var keys = Set<String>()
            while true {
                whitespace()
                if object {
                    guard let key = string(), keys.insert(key).inserted else { return false }
                    whitespace()
                    guard take(58) else { return false }
                }
                guard value(depth: depth + 1) else { return false }
                whitespace()
                if take(close) { return true }
                guard take(44) else { return false }
            }
        }

        mutating func string() -> String? {
            let start = index
            guard take(34) else { return nil }
            var escaped = false
            while let byte = next {
                index += 1
                switch byte {
                case 34:
                    // Plain keys and values already have their final spelling.
                    // Validate UTF-8 strictly so malformed input cannot turn into
                    // a replacement character or hide a duplicate key.
                    if #available(macOS 15, iOS 18, *), !escaped {
                        return String(validating: bytes[(start + 1)..<(index - 1)], as: UTF8.self)
                    }
                    return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
                case 92:
                    escaped = true
                    guard let escape = next else { return nil }
                    index += 1
                    switch escape {
                    case 34, 47, 92, 98, 102, 110, 114, 116: break
                    case 117:
                        for _ in 0..<4 {
                            guard let hex = next, (48...57).contains(hex) || (65...70).contains(hex) || (97...102).contains(hex) else { return nil }
                            index += 1
                        }
                    default: return nil
                    }
                case 0..<32: return nil
                default: break
                }
            }
            return nil
        }

        mutating func literal(_ token: StaticString) -> Bool {
            token.withUTF8Buffer { buffer in
                guard bytes[index...].starts(with: buffer) else { return false }
                index += buffer.count
                return true
            }
        }

        mutating func digits() -> Bool {
            let start = index
            while let byte = next, (48...57).contains(byte) { index += 1 }
            return index > start
        }

        mutating func number() -> Bool {
            if unsignedIntegersOnly { return take(48) || digits() }
            _ = take(45)
            if !take(48) && !digits() { return false }
            if take(46) && !digits() { return false }
            if take(69) || take(101) {
                if !take(43) { _ = take(45) }
                return digits()
            }
            return true
        }
    }
}
