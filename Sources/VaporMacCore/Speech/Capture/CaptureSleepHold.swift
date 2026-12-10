// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

/// The Mac's sleeps waiting for a recording's pause. The system asks before it sleeps; while
/// a recording listens, the answer waits until its pause is on disk (`release`), or until
/// `maxHoldMs` has passed, so a capture that never answers cannot keep the Mac awake past the
/// system's own limit. With nothing listening, the answer is at once.
///
/// `Token` is whatever the system needs back to let the sleep go (IOKit's notification id).
public struct CaptureSleepHold<Token> {
    /// The longest a sleep waits: under the 30 s the system waits for an answer.
    public static var maxHoldMs: Int64 { 20_000 }

    private var waiting: [(token: Token, deadline: Int64)] = []

    public init() {}

    /// Whether any sleep is waiting for an answer.
    public var isHolding: Bool { !waiting.isEmpty }

    /// The earliest time a waiting sleep must be let go by itself.
    public var nextDeadline: Int64? { waiting.map(\.deadline).min() }

    /// The Mac will sleep. Returns the token to let go at once when nothing listens; otherwise
    /// the sleep waits and nil is returned.
    public mutating func willSleep(_ token: Token, listening: Bool, now: Int64) -> Token? {
        guard listening else { return token }
        waiting.append((token, now + Self.maxHoldMs))
        return nil
    }

    /// The recording's pause is on disk, or listening ended some other way: every waiting
    /// sleep goes, oldest first.
    public mutating func release() -> [Token] {
        defer { waiting.removeAll() }
        return waiting.map(\.token)
    }

    /// The sleeps whose wait ran out by `now`, which go without a pause.
    public mutating func expired(now: Int64) -> [Token] {
        let gone = waiting.filter { $0.deadline <= now }.map(\.token)
        waiting.removeAll { $0.deadline <= now }
        return gone
    }
}
