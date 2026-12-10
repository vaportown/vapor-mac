// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Time in a recording is counted in captured samples from its start, never read from the
// wall clock. A pause adds wall-clock time and no samples, and a change of the device's
// clock moves only the wall-clock labels kept beside each piece.

/// A position or a length in samples of a recording's audio.
public typealias SampleCount = Int64

/// A half-open range of samples, `[from, to)`.
public struct SampleRange: Sendable, Equatable, Hashable {
    public var from: SampleCount
    public var to: SampleCount

    public init(_ from: SampleCount, _ to: SampleCount) {
        precondition(from <= to, "a sample range runs forward")
        self.from = from
        self.to = to
    }

    /// The samples in the range, saturating for a range no recording could have.
    public var length: SampleCount {
        let (length, overflow) = to.subtractingReportingOverflow(from)
        return overflow ? .max : length
    }

    public func contains(_ sample: SampleCount) -> Bool { sample >= from && sample < to }
}

/// Converts between samples and milliseconds at one sample rate, in integers so a position
/// converts the same way on every device.
public struct SampleClock: Sendable, Equatable {
    /// The capture rate: 16 kHz mono.
    public static let capture = SampleClock(rate: 16_000)

    public let rate: Int64

    public init(rate: Int64) {
        precondition(rate > 0, "a sample rate is positive")
        self.rate = rate
    }

    /// Milliseconds from the start to `samples`, rounded down. Negative input counts as 0 and
    /// a result past `Int64.max` stops there: no input traps.
    public func milliseconds(_ samples: SampleCount) -> Int64 {
        let positive = max(0, samples)
        let (whole, rest) = positive.quotientAndRemainder(dividingBy: rate)
        let (wholeMs, overflow1) = whole.multipliedReportingOverflow(by: 1000)
        let (sum, overflow2) = wholeMs.addingReportingOverflow(rest * 1000 / rate)
        return overflow1 || overflow2 ? .max : sum
    }

    /// The first sample at or after `milliseconds`, with the same bounds.
    public func samples(milliseconds: Int64) -> SampleCount {
        let positive = max(0, milliseconds)
        let (whole, rest) = positive.quotientAndRemainder(dividingBy: 1000)
        let (wholeSamples, overflow1) = whole.multipliedReportingOverflow(by: rate)
        let (sum, overflow2) = wholeSamples.addingReportingOverflow((rest * rate + 999) / 1000)
        return overflow1 || overflow2 ? .max : sum
    }

    public func samples(seconds: Int64) -> SampleCount {
        let (value, overflow) = max(0, seconds).multipliedReportingOverflow(by: rate)
        return overflow ? .max : value
    }
}

/// A recording's timeline: its closed pieces in order, and where its pauses fall.
///
/// Elapsed speech time is the sum of the pieces' samples. Pauses sit between pieces at a
/// sample position and carry the wall-clock time they began, so the person can see when
/// something was said without that time entering any position.
public struct RecordingTimeline: Sendable, Equatable {
    public struct Piece: Sendable, Equatable {
        public var range: SampleRange
        /// Wall-clock milliseconds since 1970 when the piece began, as the device read them.
        public var startedAtMs: Int64

        public init(range: SampleRange, startedAtMs: Int64) {
            self.range = range
            self.startedAtMs = startedAtMs
        }
    }

    public let clock: SampleClock
    public private(set) var pieces: [Piece] = []
    /// Sample positions where the recording paused, in order.
    public private(set) var pauses: [SampleCount] = []

    public init(clock: SampleClock = .capture) {
        self.clock = clock
    }

    /// The end of the last closed piece: where the next piece starts.
    public var endSample: SampleCount { pieces.last?.range.to ?? 0 }

    /// Speech time captured so far, in milliseconds. It does not advance while paused.
    public var elapsedMs: Int64 { clock.milliseconds(endSample) }

    /// Adds a closed piece. It must start where the last one ended.
    public mutating func append(_ piece: Piece) -> Bool {
        guard piece.range.from == endSample, piece.range.length > 0 else { return false }
        pieces.append(piece)
        return true
    }

    /// Adds a closed piece in its place by position, leaving a gap where a piece is missing.
    /// A piece that overlaps another is refused.
    public mutating func insert(_ piece: Piece) -> Bool {
        guard piece.range.length > 0 else { return false }
        let at = pieces.firstIndex { $0.range.from >= piece.range.to } ?? pieces.count
        if at > 0, pieces[at - 1].range.to > piece.range.from { return false }
        pieces.insert(piece, at: at)
        return true
    }

    /// Records a pause at the current end. Two pauses with nothing between them are one.
    public mutating func pause() {
        if pauses.last != endSample { pauses.append(endSample) }
    }

    mutating func setPauses(_ positions: [SampleCount]) {
        pauses = positions
    }

    /// The index of the piece that holds `sample`, or nil past the end.
    public func pieceIndex(at sample: SampleCount) -> Int? {
        var low = 0, high = pieces.count
        while low < high {
            let mid = (low + high) / 2
            if pieces[mid].range.to <= sample { low = mid + 1 } else { high = mid }
        }
        return low < pieces.count && pieces[low].range.contains(sample) ? low : nil
    }

    /// The wall-clock time at `sample`: its piece's start plus the offset into the piece.
    public func wallClockMs(at sample: SampleCount) -> Int64? {
        guard let index = pieceIndex(at: sample) else { return nil }
        let piece = pieces[index]
        return piece.startedAtMs + clock.milliseconds(sample - piece.range.from)
    }

    /// Speech milliseconds at which each group of pieces starts and ends.
    public func bounds(of group: ClosedRange<Int>) -> (startMs: Int64, endMs: Int64) {
        (clock.milliseconds(pieces[group.lowerBound].range.from), clock.milliseconds(pieces[group.upperBound].range.to))
    }
}
