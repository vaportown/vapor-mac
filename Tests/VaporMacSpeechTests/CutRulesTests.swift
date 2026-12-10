// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

final class CutRulesTests: XCTestCase {
    private let rules = CutRules.standard
    private let s: Int64 = 16_000
    private var ms: Int64 { s / 1000 }

    // MARK: Worked examples

    func testCutsInTheFirstPauseAfterTwentySeconds() {
        // A 0.5 s pause at 12 s is too early; a 0.2 s pause at 21 s is too short; a 0.4 s pause
        // from 23.0 s takes the cut 150 ms into it.
        let silences = [SampleRange(12 * s, 12 * s + 500 * ms), SampleRange(21 * s, 21 * s + 200 * ms),
                        SampleRange(23 * s, 23 * s + 400 * ms)]
        let cut = rules.cut(pieceStart: 0, heard: 40 * s, silences: silences)
        XCTAssertEqual(cut?.at, 23 * s + 150 * ms)
        XCTAssertEqual(cut?.kind, .silence)
    }

    func testAPauseThatBeganBeforeTwentySecondsCutsAtTwenty() {
        let cut = rules.cut(pieceStart: 0, heard: 40 * s, silences: [SampleRange(19 * s, 21 * s)])
        XCTAssertEqual(cut?.at, 20 * s)
    }

    func testWaitsUntilThePauseHasLastedLongEnough() {
        let silences = [SampleRange(22 * s, 22 * s + 100 * ms)]  // still growing at `heard`
        XCTAssertNil(rules.cut(pieceStart: 0, heard: 22 * s + 100 * ms, silences: silences))
        let grown = [SampleRange(22 * s, 22 * s + 300 * ms)]
        XCTAssertEqual(rules.cut(pieceStart: 0, heard: 22 * s + 300 * ms, silences: grown)?.at, 22 * s + 150 * ms)
    }

    func testThirtySecondsWithoutABreathForcesACutAndOverlapsTwoSeconds() {
        let pieces = rules.pieces(stops: [70 * s], silences: [])
        XCTAssertEqual(pieces.map(\.range), [SampleRange(0, 30 * s), SampleRange(30 * s, 60 * s), SampleRange(60 * s, 70 * s)])
        XCTAssertEqual(pieces.map(\.kind), [.forced, .forced, .stop])
        XCTAssertEqual(rules.segments(pieces), [SampleRange(0, 30 * s), SampleRange(28 * s, 60 * s), SampleRange(58 * s, 70 * s)])
    }

    func testAPauseByThePersonClosesThePieceWithNoOverlap() {
        let pieces = rules.pieces(stops: [12 * s, 50 * s], silences: [SampleRange(33 * s, 34 * s)])
        // The piece after the stop began at 12 s, so its first cut can come at 32 s: the pause at 33 s.
        XCTAssertEqual(pieces.map(\.range), [SampleRange(0, 12 * s), SampleRange(12 * s, 33 * s + 150 * ms), SampleRange(33 * s + 150 * ms, 50 * s)])
        XCTAssertEqual(pieces.map(\.kind), [.stop, .silence, .stop])
        XCTAssertEqual(rules.segments(pieces), pieces.map(\.range))
    }

    func testAnHourOfUnbrokenSpeechMakesTwelveParts() {
        let pieces = rules.pieces(stops: [3600 * s], silences: [])
        XCTAssertEqual(pieces.count, 120)
        let groups = PartGrouping.groups(pieces.map(\.kind))
        XCTAssertEqual(groups.closed.count, 12)
        XCTAssertTrue(groups.closed.allSatisfy { $0.count == 10 })
        XCTAssertTrue(groups.open.isEmpty)
    }

    func testAPauseClosesAShortPart() {
        let groups = PartGrouping.groups([.forced, .silence, .stop, .forced, .forced])
        XCTAssertEqual(groups.closed, [0...2])
        XCTAssertEqual(groups.open, 3..<5)
    }

    // MARK: Properties

    private func randomSilences(_ rng: inout SeededGenerator, until end: Int64) -> [SampleRange] {
        var result: [SampleRange] = []
        var at = rng.int64(0...(5 * s))
        while at < end {
            let length = rng.int64(1...(rng.chance(0.3) ? 2 * s : 600 * ms))
            result.append(SampleRange(at, min(end, at + length)))
            at += length + rng.int64(1...(20 * s))
        }
        return result
    }

    private func randomStops(_ rng: inout SeededGenerator) -> [Int64] {
        var stops: [Int64] = []
        var at: Int64 = 0
        for _ in 0..<rng.int(1...5) {
            at += rng.int64(1...(150 * s))
            stops.append(at)
        }
        return stops
    }

    /// Pieces tile the recording, never pass 30 s, end at every stop, and each silence cut is
    /// the earliest point at least 20 s in with 300 ms of silence around it.
    func testPiecesFollowTheRules() {
        property("cut-rules") { rng in
            let stops = randomStops(&rng)
            let silences = randomSilences(&rng, until: stops.last!)
            let pieces = rules.pieces(stops: stops, silences: silences)
            XCTAssertEqual(pieces.first?.range.from, 0)
            XCTAssertEqual(pieces.last?.range.to, stops.last)
            for (a, b) in zip(pieces, pieces.dropFirst()) { XCTAssertEqual(a.range.to, b.range.from) }
            XCTAssertEqual(Set(pieces.filter { $0.kind == .stop }.map(\.range.to)), Set(stops))
            for piece in pieces {
                XCTAssertGreaterThan(piece.range.length, 0)
                XCTAssertLessThanOrEqual(piece.range.length, rules.maximum)
                let first = earliestQuiet(after: piece.range.from + rules.minimum, silences: silences)
                switch piece.kind {
                case .silence:
                    XCTAssertGreaterThanOrEqual(piece.range.length, rules.minimum)
                    XCTAssertEqual(piece.range.to, first)
                case .forced, .stop, .open:
                    // No pause in reach that was heard before the next stop.
                    let nextStop = stops.first { $0 >= piece.range.to }!
                    if let first, first <= piece.range.to {
                        XCTAssertGreaterThan(first + rules.silence - rules.silence / 2, nextStop, "a \(piece.kind) cut passed a pause at \(first)")
                    }
                    if piece.kind == .forced { XCTAssertEqual(piece.range.length, rules.maximum) }
                }
            }
        }
    }

    /// The earliest point at or after `from` with half the silence before it and half after.
    private func earliestQuiet(after from: Int64, silences: [SampleRange]) -> Int64? {
        for gap in silences {
            let point = max(gap.from + rules.silence / 2, from)
            if point + (rules.silence - rules.silence / 2) <= gap.to { return point }
        }
        return nil
    }

    /// Cutting as audio arrives, in uneven steps, gives the same pieces as cutting afterwards.
    func testStreamingEqualsOffline() {
        property("cut-streaming") { rng in
            let stops = randomStops(&rng)
            let silences = randomSilences(&rng, until: stops.last!)
            var streamed: [SampleRange] = []
            var start: Int64 = 0
            var heard: Int64 = 0
            for stop in stops {
                while start < stop {
                    heard = min(stop, heard + rng.int64(1...(3 * s)))
                    // Only what has been heard: silences clipped at `heard`.
                    let known = silences.compactMap { $0.from < heard ? SampleRange($0.from, min($0.to, heard)) : nil }
                    if let cut = rules.cut(pieceStart: start, heard: heard, silences: known, final: heard == stop), cut.at < stop {
                        streamed.append(SampleRange(start, cut.at))
                        start = cut.at
                    } else if heard == stop {
                        streamed.append(SampleRange(start, stop))
                        start = stop
                    }
                }
            }
            XCTAssertEqual(streamed, rules.pieces(stops: stops, silences: silences).map(\.range))
        }
    }

    /// A segment reaches back 2 s only after a forced cut, and never before the piece before it.
    func testSegmentsOverlapOnlyAfterForcedCuts() {
        property("cut-segments") { rng in
            let stops = randomStops(&rng)
            let pieces = rules.pieces(stops: stops, silences: randomSilences(&rng, until: stops.last!))
            let segments = rules.segments(pieces)
            XCTAssertEqual(segments.count, pieces.count)
            for index in pieces.indices {
                XCTAssertEqual(segments[index].to, pieces[index].range.to)
                let reach = pieces[index].range.from - segments[index].from
                if index > 0, pieces[index - 1].kind == .forced {
                    XCTAssertEqual(reach, min(rules.overlap, pieces[index - 1].range.length))
                } else {
                    XCTAssertEqual(reach, 0)
                }
            }
        }
    }

    /// Parts cover the closed pieces in order, hold at most ten, end early only at a stop, and
    /// the open group holds fewer than ten pieces and no stop.
    func testPartsGroupPiecesInOrder() {
        property("part-grouping") { rng in
            let kinds = (0..<rng.int(0...60)).map { _ in rng.chance(0.15) ? CutKind.stop : rng.pick([.silence, .forced]) }
            let groups = PartGrouping.groups(kinds)
            var next = 0
            for part in groups.closed {
                XCTAssertEqual(part.lowerBound, next)
                XCTAssertLessThanOrEqual(part.count, PartGrouping.piecesPerPart)
                if part.count < PartGrouping.piecesPerPart { XCTAssertEqual(kinds[part.upperBound], .stop) }
                XCTAssertFalse(kinds[part.lowerBound..<part.upperBound].contains(.stop), "a stop inside a part")
                next = part.upperBound + 1
            }
            XCTAssertEqual(groups.open.lowerBound, next)
            XCTAssertEqual(groups.open.upperBound, kinds.count)
            XCTAssertLessThan(groups.open.count, PartGrouping.piecesPerPart)
            XCTAssertFalse(kinds[groups.open].contains(.stop))
        }
    }
}
