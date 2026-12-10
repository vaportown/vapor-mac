// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

final class SampleTimeTests: XCTestCase {
    private let clock = SampleClock.capture

    func testConvertsSamplesAndMilliseconds() {
        XCTAssertEqual(clock.milliseconds(16_000), 1000)
        XCTAssertEqual(clock.milliseconds(15), 0, "rounded down")
        XCTAssertEqual(clock.milliseconds(16), 1)
        XCTAssertEqual(clock.samples(milliseconds: 1), 16)
        XCTAssertEqual(SampleClock(rate: 44_100).samples(milliseconds: 1), 45, "the first sample at or after")
        XCTAssertEqual(clock.milliseconds(3 * 3600 * 16_000), 10_800_000, "three hours fit with room to spare")
    }

    func testWallClockComesFromThePieceAndPausesAddNoSpeechTime() {
        var timeline = RecordingTimeline()
        XCTAssertTrue(timeline.append(.init(range: SampleRange(0, 480_000), startedAtMs: 1_000_000)))
        timeline.pause()
        // A 10-minute pause, and the device clock set back an hour after it.
        XCTAssertTrue(timeline.append(.init(range: SampleRange(480_000, 640_000), startedAtMs: 1_000_000 + 630_000 - 3_600_000)))
        XCTAssertFalse(timeline.append(.init(range: SampleRange(650_000, 700_000), startedAtMs: 0)), "pieces never leave a gap")
        XCTAssertEqual(timeline.elapsedMs, 40_000)
        XCTAssertEqual(timeline.pauses, [480_000])
        XCTAssertEqual(timeline.wallClockMs(at: 16_000), 1_001_000)
        XCTAssertEqual(timeline.wallClockMs(at: 480_000), 1_000_000 + 630_000 - 3_600_000)
        XCTAssertNil(timeline.wallClockMs(at: 640_000))
        XCTAssertEqual(timeline.pieceIndex(at: 479_999), 0)
        XCTAssertEqual(timeline.pieceIndex(at: 480_000), 1)
        XCTAssertTrue(timeline.bounds(of: 0...1) == (0, 40_000))
    }

    /// Replaying a manifest entry by entry, speech time never goes back, does not move on any
    /// entry but a closed piece, and equals the sum of the pieces. Wall-clock times, pauses
    /// included, change no position: shifting every wall time after any entry (a clock change)
    /// leaves every sample position and every elapsed time the same.
    func testSpeechTimeIsMonotonicAndIgnoresTheWallClock() {
        property("sample-time-monotonic") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 10...50)
            let shiftAfter = rng.int(0...sim.entries.count)
            let shift = rng.int64(-86_400_000...86_400_000)
            var state = ManifestState(), shifted = ManifestState()
            var previous: Int64 = 0
            for (index, entry) in sim.entries.enumerated() {
                XCTAssertTrue(state.apply(entry) == (nil, nil))
                XCTAssertTrue(shifted.apply(index >= shiftAfter ? shiftWall(entry, by: shift) : entry) == (nil, nil))
                let elapsed = state.timeline.elapsedMs
                XCTAssertGreaterThanOrEqual(elapsed, previous)
                if case .piece = entry {} else { XCTAssertEqual(elapsed, previous, "\(entry) moved speech time") }
                XCTAssertEqual(shifted.timeline.elapsedMs, elapsed)
                XCTAssertEqual(shifted.timeline.pieces.map(\.range), state.timeline.pieces.map(\.range))
                XCTAssertEqual(shifted.timeline.pauses, state.timeline.pauses)
                previous = elapsed
            }
            let total = state.pieces.values.reduce(Int64(0)) { $0 + $1.range.length }
            XCTAssertEqual(state.timeline.endSample, total)
            XCTAssertEqual(state.timeline.elapsedMs, state.clock.milliseconds(total))
            XCTAssertEqual(state.recording.speechSamples, total)
        }
    }

    /// Part bounds come from samples: they tile speech time, end to start, from zero to elapsed.
    func testPartBoundsTileSpeechTime() {
        property("sample-time-parts") { rng in
            let sim = ManifestSimulation.random(&rng, steps: 20...60)
            let state = sim.state
            var end: Int64 = 0
            for part in state.parts.keys.sorted().map({ state.parts[$0]! }) {
                let bounds = state.timeline.bounds(of: part)
                XCTAssertEqual(bounds.startMs, end)
                XCTAssertGreaterThan(bounds.endMs, bounds.startMs)
                end = bounds.endMs
            }
            XCTAssertLessThanOrEqual(end, state.timeline.elapsedMs)
        }
    }

    /// No input traps, and negative input counts as zero.
    func testConversionSaturatesAndClampsInsteadOfTrapping() {
        let clock = SampleClock(rate: 48_000)
        XCTAssertEqual(clock.milliseconds(-1), 0)
        XCTAssertEqual(clock.samples(milliseconds: -1), 0)
        XCTAssertEqual(clock.samples(milliseconds: .max), .max)
        XCTAssertEqual(clock.samples(seconds: .max), .max)
        XCTAssertEqual(clock.milliseconds(.max), Int64.max / 48_000 * 1000 + (Int64.max % 48_000) * 1000 / 48_000)
    }

    /// Conversion is monotonic, and a millisecond converted to samples and back is itself.
    func testConversionIsMonotonicAndRoundTrips() {
        property("sample-clock") { rng in
            let clock = SampleClock(rate: rng.pick([8_000, 16_000, 22_050, 44_100, 48_000]))
            let a = rng.int64(0...(4 * 3600 * clock.rate)), b = rng.int64(0...(4 * 3600 * clock.rate))
            XCTAssertLessThanOrEqual(clock.milliseconds(min(a, b)), clock.milliseconds(max(a, b)))
            let ms = rng.int64(0...(4 * 3600 * 1000))
            XCTAssertEqual(clock.milliseconds(clock.samples(milliseconds: ms)), ms)
            XCTAssertLessThanOrEqual(clock.samples(milliseconds: clock.milliseconds(a)), a)
        }
    }

    private func shiftWall(_ entry: ManifestEntry, by shift: Int64) -> ManifestEntry {
        switch entry {
        case .piece(let index, let range, let kind, let rate, let at):
            return .piece(index: index, range: range, kind: kind, rate: rate, startedAtMs: at + shift)
        case .event(let event, let at): return .event(event, atMs: at + shift)
        default: return entry
        }
    }
}
