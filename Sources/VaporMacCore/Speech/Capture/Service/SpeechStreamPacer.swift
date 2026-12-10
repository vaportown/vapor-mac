// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// How the XPC service sends the app its two streams, `level` and `caption`. XPC's
// asynchronous sends have no documented bound or flow control, so each of them is sent as a
// message that expects a reply, and at most one of each kind is awaiting its reply at a time:
//
// - A newer value offered while one is awaiting replaces any value held back; only the newest
//   is sent when the reply comes. Nothing queues behind it.
// - `level` goes out at most every 100 ms.
// - A reply not received within 2 s marks the app as not reading, and that message counts as
//   lost: its stream no longer awaits it, so a reply that never comes (an error in its place)
//   cannot hold the stream for good. From then on nothing of either stream is sent, and offers
//   are dropped, until a reply arrives, late or not. `state` and
//   `refused` do not pass through here: they are sent in order and never dropped.
//
// Times are milliseconds of a monotonic clock, given by the caller, so tests need no waiting.

/// The two paced streams.
public enum SpeechStreamKind: Sendable, Hashable, CaseIterable {
    case level
    case caption
}

public struct SpeechStreamPacer: Sendable {
    /// The least time between two `level` messages.
    public static let levelSpacingMs: Int64 = 100
    /// A reply later than this marks the app as not reading.
    public static let replyTimeoutMs: Int64 = 2_000

    private struct Stream: Sendable {
        /// When the message awaiting its reply was sent.
        var awaitingSince: Int64?
        /// The message's reply was overdue; a late reply still means the app reads again.
        var lost = false
        /// The newest value not sent yet.
        var held: SpeechServiceReply?
        var lastSent: Int64?
    }

    private var streams: [SpeechStreamKind: Stream] = [.level: Stream(), .caption: Stream()]

    /// False from a reply's 2 s timeout until the next reply.
    public private(set) var appIsReading = true

    public init() {}

    public static func kind(of reply: SpeechServiceReply) -> SpeechStreamKind? {
        switch reply {
        case .level: return .level
        case .caption: return .caption
        default: return nil
        }
    }

    /// Whether a message of `kind` is awaiting its reply.
    public func isAwaiting(_ kind: SpeechStreamKind) -> Bool { streams[kind]?.awaitingSince != nil }

    /// A new value. Returns it when it is to be sent now; otherwise it is held (replacing any
    /// older held value of its kind) or, while the app is not reading, dropped. Replies other
    /// than `level` and `caption` are returned as they are: they are not paced.
    public mutating func offer(_ reply: SpeechServiceReply, now: Int64) -> SpeechServiceReply? {
        guard let kind = Self.kind(of: reply) else { return reply }
        guard appIsReading else { return nil }
        streams[kind]?.held = reply
        return release(kind, now: now)
    }

    /// The reply to the message of `kind` arrived. Returns the held value of that kind when it
    /// is to be sent now.
    public mutating func replied(_ kind: SpeechStreamKind, now: Int64) -> SpeechServiceReply? {
        guard let stream = streams[kind], stream.awaitingSince != nil || stream.lost else { return nil }
        streams[kind]?.awaitingSince = nil
        streams[kind]?.lost = false
        appIsReading = true
        return release(kind, now: now)
    }

    /// Acts on the time: a reply overdue marks the app as not reading and drops what is held;
    /// a held `level` whose spacing has passed is returned to be sent.
    public mutating func tick(now: Int64) -> [SpeechServiceReply] {
        for kind in SpeechStreamKind.allCases {
            if let since = streams[kind]?.awaitingSince, now - since >= Self.replyTimeoutMs {
                appIsReading = false
                streams[kind]?.awaitingSince = nil
                streams[kind]?.lost = true
            }
        }
        if !appIsReading {
            for kind in SpeechStreamKind.allCases { streams[kind]?.held = nil }
            return []
        }
        return SpeechStreamKind.allCases.compactMap { release($0, now: now) }
    }

    /// The next time `tick` has something to do, if any.
    public func nextDeadline() -> Int64? {
        var deadlines: [Int64] = []
        for kind in SpeechStreamKind.allCases {
            guard let stream = streams[kind] else { continue }
            if let since = stream.awaitingSince { deadlines.append(since + Self.replyTimeoutMs) }
            if kind == .level, stream.held != nil, stream.awaitingSince == nil, let last = stream.lastSent {
                deadlines.append(last + Self.levelSpacingMs)
            }
        }
        return deadlines.min()
    }

    private mutating func release(_ kind: SpeechStreamKind, now: Int64) -> SpeechServiceReply? {
        guard let stream = streams[kind], let held = stream.held, stream.awaitingSince == nil else { return nil }
        if kind == .level, let last = stream.lastSent, now - last < Self.levelSpacingMs { return nil }
        streams[kind] = Stream(awaitingSince: now, lost: false, held: nil, lastSent: now)
        return held
    }
}
