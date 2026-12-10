// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Audio and system events waiting for the writer, in the order they happened. The audio
/// source offers buffers from its own thread and never waits on the disk; the writer drains
/// the queue at least every 250 ms.
///
/// The bound, and what happens at it. Everything here is allocated once, at a fixed size, so
/// the queue's memory never grows with the recording or with a storm of notifications:
/// - Audio is a ring of `capacity` samples (6 s). A buffer that does not fit is dropped and
///   counted in a gap, and so is every buffer after it until the writer has taken all the
///   audio queued before the gap: a gap is one stretch, and audio from its two sides is
///   never joined. The writer records each gap with its length, ends the piece before it,
///   and starts a new piece after it; the status says how much was lost.
/// - Control events are never dropped and never wait behind audio. The first event that
///   pauses (sleep, a call, the microphone taken or gone, a device change) is kept in a slot
///   of its own with its position, and `pauseRequested` shows it at once, so the writer
///   pauses as soon as it looks, writing only the audio from before it; later pausing events
///   change nothing, since a recording pauses once. Input changes, which only mark the
///   manifest, are merged into one mark. A stop is the owner's own call, never queued.
/// - At most `maxGaps` gaps wait at once. Two is the most that can (a new gap needs the
///   writer to have taken everything before the last one, and the next take returns that
///   gap), so the last slot merges anything further rather than growing.
final class CapturePendingQueue: @unchecked Sendable {
    /// What the writer takes next.
    enum Item: Equatable {
        /// `count` samples were copied into the writer's buffer.
        case samples(Int)
        /// This many samples were dropped here.
        case gap(Int64)
        /// The input changed here (one mark for any number of changes).
        case inputChanged
        /// The first pausing event, here. Everything queued after it is not the recording's.
        case pause(CaptureSystemEvent)
        case empty
    }

    static let maxGaps = 4

    private let lock = NSLock()
    private var ring: [Float]
    private var head = 0
    private var count = 0
    /// Samples accepted and taken so far: positions in the queue's own audio.
    private var accepted: Int64 = 0
    private var taken: Int64 = 0
    /// Gaps, oldest first: the position they start at and the samples dropped.
    private var gaps: [(at: Int64, dropped: Int64)] = []
    /// Dropping into the last gap until the writer catches up.
    private var dropping = false
    private var inputChangedAt: Int64?
    private var pauseMark: (at: Int64, event: CaptureSystemEvent)?
    private var closed = false
    /// The most samples ever waiting, for the memory checks.
    private(set) var highWater = 0

    init(capacity: Int) {
        ring = [Float](repeating: 0, count: max(1, capacity))
        gaps.reserveCapacity(Self.maxGaps)
    }

    var capacity: Int { ring.count }

    /// The bytes this queue holds; fixed once made.
    var bytes: Int {
        ring.capacity * MemoryLayout<Float>.stride + gaps.capacity * MemoryLayout<(at: Int64, dropped: Int64)>.stride
    }

    /// Copies `samples` in, or drops them into a gap. Returns true when the queue was empty,
    /// so the caller schedules a drain.
    @discardableResult
    func offer(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !samples.isEmpty else { return false }
        let wasEmpty = isEmpty
        if dropping || samples.count > ring.count - count {
            if !dropping {
                dropping = true
                if gaps.count < Self.maxGaps { gaps.append((accepted, 0)) }
            }
            gaps[gaps.count - 1].dropped += Int64(samples.count)
            return wasEmpty
        }
        let tail = (head + count) % ring.count
        let first = min(samples.count, ring.count - tail)
        ring.withUnsafeMutableBufferPointer { ring in
            guard let source = samples.baseAddress, let target = ring.baseAddress else { return }
            (target + tail).update(from: source, count: first)
            if first < samples.count { target.update(from: source + first, count: samples.count - first) }
        }
        count += samples.count
        accepted += Int64(samples.count)
        highWater = max(highWater, count)
        return wasEmpty
    }

    @discardableResult
    func offer(_ event: CaptureSystemEvent) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        let wasEmpty = isEmpty
        if event.pauseReason != nil {
            if pauseMark == nil { pauseMark = (accepted, event) }
        } else if inputChangedAt == nil {
            inputChangedAt = accepted
        }
        return wasEmpty
    }

    private var isEmpty: Bool { count == 0 && gaps.isEmpty && inputChangedAt == nil && pauseMark == nil }

    /// The pausing event waiting, if any: the writer acts on it before taking more audio.
    var pauseRequested: CaptureSystemEvent? {
        lock.lock()
        defer { lock.unlock() }
        return pauseMark?.event
    }

    /// The next item: a mark whose position is reached (a gap, then an input change, then a
    /// pause), or samples up to the next mark, at most `into.count` of them.
    func take(into buffer: UnsafeMutableBufferPointer<Float>) -> Item {
        lock.lock()
        defer { lock.unlock() }
        if let gap = gaps.first, gap.at <= taken {
            // Every sample before the gap is taken; one still being dropped into ends here.
            gaps.removeFirst()
            if gaps.isEmpty { dropping = false }
            return .gap(gap.dropped)
        }
        if let at = inputChangedAt, at <= taken {
            inputChangedAt = nil
            return .inputChanged
        }
        if let mark = pauseMark, mark.at <= taken {
            pauseMark = nil
            return .pause(mark.event)
        }
        var limit = count
        for at in [gaps.first?.at, inputChangedAt, pauseMark?.at].compactMap({ $0 }) { limit = min(limit, Int(at - taken)) }
        let n = min(limit, buffer.count)
        guard n > 0 else { return .empty }
        let first = min(n, ring.count - head)
        ring.withUnsafeBufferPointer { ring in
            guard let source = ring.baseAddress, let target = buffer.baseAddress else { return }
            target.update(from: source + head, count: first)
            if first < n { (target + first).update(from: source, count: n - first) }
        }
        head = (head + n) % ring.count
        count -= n
        taken += Int64(n)
        return .samples(n)
    }

    /// Everything still queued, audio and gaps: what was heard after a pause. The queue is
    /// left empty.
    func discardAll() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let dropped = Int64(count) + gaps.reduce(0) { $0 + $1.dropped }
        head = 0
        taken += Int64(count)
        count = 0
        gaps.removeAll(keepingCapacity: true)
        dropping = false
        inputChangedAt = nil
        pauseMark = nil
        return dropped
    }

    /// Refuses everything offered from now on.
    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    /// Takes offers again, empty.
    func reopen() {
        lock.lock()
        closed = false
        dropping = false
        head = 0
        count = 0
        accepted = 0
        taken = 0
        gaps.removeAll(keepingCapacity: true)
        inputChangedAt = nil
        pauseMark = nil
        lock.unlock()
    }
}
