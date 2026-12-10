// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The id of a sealed recording's key, as a format 2 manifest's `key` line names it. Kept
// beside the manifest, outside the capture and sealing code, because the manifest uses it.

/// The 8-byte id of a device audio key or a recording key: random bytes made with the key,
/// shown as 16 lower-case hex digits.
public struct AudioKeyId: Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    /// Nil unless `bytes` holds exactly 8 bytes.
    public init?(_ bytes: [UInt8]) {
        guard bytes.count == 8 else { return nil }
        self.bytes = bytes
    }

    /// Nil unless `hex` is exactly 16 lower-case hex digits.
    public init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count == 16 else { return nil }
        var out: [UInt8] = []
        for pair in stride(from: 0, to: 16, by: 2) {
            guard let high = Self.digit(digits[pair]), let low = Self.digit(digits[pair + 1]) else { return nil }
            out.append(high << 4 | low)
        }
        bytes = out
    }

    /// 8 bytes from `generator`.
    public static func random(using generator: inout some RandomNumberGenerator) -> AudioKeyId {
        AudioKeyId((0..<8).map { _ in UInt8.random(in: 0 ... .max, using: &generator) })!
    }

    public var hex: String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0xF)]] }, as: UTF8.self)
    }

    public var description: String { hex }

    private static func digit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}
