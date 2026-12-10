// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// The two secrets of the speech service. How they travel between the app and the service is
// the transport's business, which is not in this code.
//
// The capability: 32 random bytes the app mints when it starts the service and hands to it
// out of band. The service serves nothing to anyone until a connection says `hello` with these
// bytes, within 10 s of the service starting. The first such `hello` consumes them; any later
// `hello` (a replay) is refused and its connection closed.
//
// The session secret: any later connection says `attach` with the secret the service gave in
// its newest `welcome`, and nothing else is served without it. It has the capability's form:
// 32 random bytes, compared in constant time, never logged, new at every `welcome`, and held
// by the app in memory only.
//
// Zeroing: the stored and presented values are zeroed when done with, and a line buffer zeroes
// its partial line on `wipe()` (`zeroBytes` is there for whatever transport holds the lines).
// Strings (the base64 text), `Data` from decoding, and the JSON decoder's own copies cannot be
// zeroed from Swift and are not.

/// The one-time capability the app hands the speech service.
public struct SpeechServiceCapability: Sendable, CustomStringConvertible, CustomReflectable {
    public static let byteCount = 32
    /// How long the service waits for the app's `hello` before it exits.
    public static let presentationMs: Int64 = 10_000

    private(set) var bytes: [UInt8]

    init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    /// 32 bytes from `generator`.
    public static func mint<G: RandomNumberGenerator>(using generator: inout G) -> SpeechServiceCapability {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(byteCount)
        while bytes.count < byteCount {
            let word = generator.next()
            for shift in stride(from: 0, to: 64, by: 8) where bytes.count < byteCount { bytes.append(UInt8(truncatingIfNeeded: word >> UInt64(shift))) }
        }
        return SpeechServiceCapability(bytes: bytes)!
    }

    /// 32 bytes from the system's secure random source.
    public static func mint() -> SpeechServiceCapability {
        var generator = SystemRandomNumberGenerator()
        return mint(using: &generator)
    }

    /// The form a `hello` line carries: base64, 44 characters.
    public var wireText: String { Data(bytes).base64EncodedString() }

    /// Nil unless `text` is base64 of exactly 32 bytes in its one canonical spelling.
    public init?(wireText text: String) {
        guard text.utf8.count == 44, let data = Data(base64Encoded: text), data.count == Self.byteCount,
              data.base64EncodedString() == text
        else { return nil }
        bytes = Array(data)
    }

    /// Compares in time that does not depend on where the bytes differ.
    func matches(_ other: SpeechServiceCapability) -> Bool {
        guard bytes.count == Self.byteCount, other.bytes.count == Self.byteCount else { return false }
        var difference: UInt8 = 0
        for index in 0..<Self.byteCount { difference |= bytes[index] ^ other.bytes[index] }
        return difference == 0
    }

    /// Never the bytes.
    public var description: String { "SpeechServiceCapability(redacted)" }

    /// No children, so `dump` and `Mirror` never reach the bytes.
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }

    /// Zeroes the bytes this value holds; it matches nothing after.
    mutating func wipe() {
        bytes.withUnsafeMutableBufferPointer { buffer in
            for index in buffer.indices { buffer[index] = 0 }
        }
        bytes = []
    }
}

/// The secret a `welcome` gives the attached app, which the same app presents to take over its
/// own connection. Same form and handling as the capability.
public typealias SpeechSessionSecret = SpeechServiceCapability

/// A monotonic clock in milliseconds, for deadlines. Tests give a stub.
public protocol SpeechServiceClock: AnyObject {
    func monotonicMs() -> Int64
}

/// The system's monotonic clock.
public final class SystemSpeechServiceClock: SpeechServiceClock {
    public init() {}

    public func monotonicMs() -> Int64 {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000
    }
}
