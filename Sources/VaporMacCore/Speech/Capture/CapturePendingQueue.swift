import Foundation

/// Audio and system events waiting for the writer, in the order they happened. The audio
/// source offers buffers from its own thread and never waits on the disk; the writer drains
/// the queue at least every 250 ms. The audio is a ring of fixed size (6 s), allocated once,
/// so the queue's memory does not grow with the recording. When the writer falls more than
/// that far behind, the newest audio is dropped and the writer is told, so the recording
/// pauses with a reason instead of losing audio without a word.
final class CapturePendingQueue: @unchecked Sendable {
    /// What the writer takes next.
    enum Item: Equatable {
        /// `count` samples were copied into the writer's buffer.
        case samples(Int)
        case event(CaptureSystemEvent)
        /// Audio was dropped here because the writer fell behind.
        case overrun
        case empty
    }

    private let lock = NSLock()
    private var ring: [Float]
    private var head = 0
    private var count = 0
    /// Samples offered so far, and dropped.
    private var offered: Int64 = 0
    private var taken: Int64 = 0
    /// Events and an overrun, each at the number of samples offered before it.
    private var marks: [(at: Int64, item: Item)] = []
    private var overran = false
    private var closed = false
    static let maxMarks = 64

    init(capacity: Int) {
        ring = [Float](repeating: 0, count: max(1, capacity))
    }

    var capacity: Int { ring.count }

    /// Copies `samples` in. Returns true when the queue was empty, so the caller schedules a
    /// drain. Drops them, and marks an overrun once, when they do not fit.
    @discardableResult
    func offer(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !samples.isEmpty else { return false }
        let wasEmpty = count == 0 && marks.isEmpty
        guard samples.count <= ring.count - count else {
            if !overran, marks.count < Self.maxMarks {
                overran = true
                marks.append((offered, .overrun))
            }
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
        offered += Int64(samples.count)
        return wasEmpty
    }

    @discardableResult
    func offer(_ event: CaptureSystemEvent) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        let wasEmpty = count == 0 && marks.isEmpty
        // A storm of notifications keeps the first ones; any of them pauses the recording.
        if marks.count < Self.maxMarks { marks.append((offered, .event(event))) }
        return wasEmpty
    }

    /// The next item: samples up to the next mark, at most `into.count` of them, or the mark.
    func take(into buffer: UnsafeMutableBufferPointer<Float>) -> Item {
        lock.lock()
        defer { lock.unlock() }
        if let mark = marks.first, mark.at <= taken {
            marks.removeFirst()
            if mark.item == .overrun { overran = false }
            return mark.item
        }
        let limit = marks.first.map { Int(min(Int64(count), $0.at - taken)) } ?? count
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
        overran = false
        head = 0
        count = 0
        offered = 0
        taken = 0
        marks.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}
