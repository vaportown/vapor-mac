// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Where a piece of captured audio ends, which audio each recognition segment reads, and how
// closed pieces are grouped into parts of about five minutes.
//
// A piece ends at the first point at least 20 s after it began that sits in the middle of
// 300 ms of silence, and always at 30 s. A piece cut at 30 s with no pause may split a word,
// so the next segment starts 2 s earlier and the overlap merge keeps each word once. A pause
// or the end of the recording closes the open piece wherever it is.

/// Why a piece ended.
public enum CutKind: String, Sendable, Equatable, CaseIterable {
    /// In a pause in the speech, at least `minimum` after the piece began.
    case silence
    /// At `maximum`, with no pause in reach.
    case forced
    /// The person paused, or the recording ended.
    case stop
    /// A sealed chunk with no final segment, named for its verified whole segments: written
    /// only by recovery and by the live failure path, in format 2 manifests. Its length
    /// rule is `stop`'s.
    case open
}

/// The cut rules, in samples.
public struct CutRules: Sendable, Equatable {
    public var minimum: SampleCount
    public var maximum: SampleCount
    /// The silence a cut needs around it: half before the cut point, half after.
    public var silence: SampleCount
    /// How far the segment after a forced cut reaches back.
    public var overlap: SampleCount
    /// How late the voice activity detector reports silence. A forced cut waits this long
    /// past the half-silence after 30 s, so a pause the detector is still reporting wins.
    public var detectorLatency: SampleCount

    public init(minimum: SampleCount, maximum: SampleCount, silence: SampleCount, overlap: SampleCount, detectorLatency: SampleCount = 0) {
        precondition(0 < minimum && minimum <= maximum && silence >= 0 && overlap >= 0 && detectorLatency >= 0)
        self.minimum = minimum
        self.maximum = maximum
        self.silence = silence
        self.overlap = overlap
        self.detectorLatency = detectorLatency
    }

    /// 20 s, 30 s, 300 ms, 2 s, and a detector latency of 100 ms, at `clock`'s rate.
    public static func standard(_ clock: SampleClock) -> CutRules {
        CutRules(minimum: clock.samples(seconds: 20), maximum: clock.samples(seconds: 30), silence: clock.samples(milliseconds: 300),
                 overlap: clock.samples(seconds: 2), detectorLatency: clock.samples(milliseconds: 100))
    }

    /// The standard rules at the capture rate.
    public static let standard = CutRules.standard(.capture)

    private var before: SampleCount { silence / 2 }
    private var after: SampleCount { silence - silence / 2 }

    /// What to do with the piece that began at `start`, having heard audio up to `heard` and
    /// the silences found so far (sorted, disjoint; the last may still be growing at `heard`).
    /// Returns the cut, or nil to keep listening. `final` says no audio follows `heard` before
    /// a stop. A forced cut waits until the half-silence after 30 s and the detector's latency
    /// have passed, so a pause that ends right at 30 s still wins; that is 250 ms the writer
    /// holds in memory. A stop is the caller's: it closes the piece at the stop when no cut
    /// came first.
    public func cut(pieceStart start: SampleCount, heard: SampleCount, silences: [SampleRange], final: Bool = false) -> (at: SampleCount, kind: CutKind)? {
        let earliest = start + minimum
        let latest = start + maximum
        for gap in silences where gap.to > earliest {
            let point = max(gap.from + before, earliest)
            if point > latest { break }
            // The cut needs silence on both sides, and that silence must have been heard.
            if point + after <= gap.to, point + after <= heard { return (point, .silence) }
            if point + after > heard { break }
        }
        return heard >= latest + (final ? 0 : after + detectorLatency) ? (latest, .forced) : nil
    }

    /// Cuts a whole recording offline: `stops` are the sample positions where it paused and
    /// where it ended (sorted, the last is the end). Equal to running `cut` as audio arrives.
    public func pieces(stops: [SampleCount], silences: [SampleRange]) -> [(range: SampleRange, kind: CutKind)] {
        var result: [(range: SampleRange, kind: CutKind)] = []
        var start: SampleCount = 0
        for stop in stops where stop > start {
            while start < stop {
                if let cut = cut(pieceStart: start, heard: stop, silences: silences, final: true), cut.at < stop {
                    result.append((SampleRange(start, cut.at), cut.kind))
                    start = cut.at
                } else {
                    result.append((SampleRange(start, stop), .stop))
                    start = stop
                }
            }
        }
        return result
    }

    /// The audio each piece's recognition segment reads: the piece itself, reaching back by
    /// `overlap` (never past the previous piece's start) when the previous piece was forced.
    public func segments(_ pieces: [(range: SampleRange, kind: CutKind)]) -> [SampleRange] {
        pieces.indices.map { index in
            let range = pieces[index].range
            guard index > 0, pieces[index - 1].kind == .forced else { return range }
            let previous = pieces[index - 1].range
            return SampleRange(max(previous.from, range.from - overlap), range.to)
        }
    }
}

/// Groups closed pieces into parts: ten pieces, or fewer when a pause or the end closes the
/// group. The last group stays open until it is closed; at recovery it is closed as it is.
public enum PartGrouping {
    public static let piecesPerPart = 10

    /// Closed parts as ranges of piece indices, and the pieces of the open group.
    public static func groups(_ kinds: [CutKind]) -> (closed: [ClosedRange<Int>], open: Range<Int>) {
        var closed: [ClosedRange<Int>] = []
        var first = 0
        for (index, kind) in kinds.enumerated() where kind == .stop || kind == .open || index - first + 1 == piecesPerPart {
            closed.append(first...index)
            first = index + 1
        }
        return (closed, first..<kinds.count)
    }
}
