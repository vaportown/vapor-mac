// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

final class OverlapMergeTests: XCTestCase {
    private func word(_ text: String, _ start: Int64, _ end: Int64) -> SpokenWord {
        SpokenWord(text, startMs: start, endMs: end)
    }

    private func texts(_ words: [SpokenWord]) -> [String] { words.map(\.text) }

    // MARK: Worked examples

    /// A forced cut at 30 s: the right segment starts at 28 s. Both heard "merge queue
    /// before"; the left cut "lunch" in half and the right heard all of it.
    func testKeepsEachOverlapWordOnceAndTheFullerCopyOfTheEdge() {
        let left = [word("land", 26_000, 26_400), word("the", 26_500, 26_700), word("merge", 28_200, 28_600),
                    word("queue", 28_700, 29_100), word("before", 29_200, 29_600), word("lun", 29_700, 30_000)]
        let right = [word("merge", 28_210, 28_590), word("queue", 28_720, 29_080), word("before", 29_190, 29_610),
                     word("lunch,", 29_700, 30_200), word("then", 30_400, 30_700)]
        let result = OverlapMerge.merge(left, right, window: (28_000, 30_000))
        XCTAssertTrue(result.confident)
        XCTAssertEqual(result.paired, 3)
        XCTAssertEqual(texts(result.words), ["land", "the", "merge", "queue", "before", "lun", "lunch,", "then"],
                       "a word heard differently by each side is kept from both")
        // "merge" sits 1.6 s from the left edge and 0.4 s from the right's start: the left's copy.
        XCTAssertEqual(result.words[2], left[2])
        // "before" sits 0.6 s from the left edge and 1.4 s from the right's start: the right's copy.
        XCTAssertEqual(result.words[4], right[2])
    }

    func testKeepsBothSidesWhenTheyDoNotAlign() {
        let left = [word("so", 27_000, 27_200), word("fluid", 28_100, 28_500), word("audio", 28_600, 29_000)]
        let right = [word("flu", 28_100, 28_400), word("a", 28_450, 28_500), word("dio", 28_600, 29_000), word("works", 30_100, 30_500)]
        let result = OverlapMerge.merge(left, right, window: (28_000, 30_000))
        XCTAssertFalse(result.confident)
        XCTAssertEqual(texts(result.words), ["so", "flu", "fluid", "a", "audio", "dio", "works"],
                       "both sides are kept, in time order, left first on a tie")
    }

    /// The reviewer's case: the left heard "tuesday" where the right heard "on". The old merge
    /// put "on" after "tuesday"; every word now sits at its time.
    func testNeverReordersWhatWasSaid() {
        let left = [word("we", 26_850, 27_150), word("ship", 28_100, 28_400), word("tuesday", 29_300, 29_600), word("then", 29_800, 30_100)]
        let right = [word("ship", 28_100, 28_400), word("on", 28_600, 28_900), word("then", 29_800, 30_100), word("fix", 30_200, 30_500)]
        let result = OverlapMerge.merge(left, right, window: (28_000, 30_000))
        XCTAssertTrue(result.confident)
        XCTAssertEqual(result.paired, 2)
        XCTAssertEqual(texts(result.words), ["we", "ship", "on", "tuesday", "then", "fix"])
    }

    /// Outside the window, a side's words stay where they were said, whatever their times:
    /// "York" timed 10 ms before "New" stays after it.
    func testATimestampGlitchOutsideTheWindowMovesNothing() {
        let left = [word("in", 20_000, 20_200), word("New", 20_300, 20_600), word("York", 20_290, 20_590), word("so", 28_100, 28_300)]
        let right = [word("so", 28_100, 28_300), word("later", 31_000, 31_300), word("glitch", 0, 0), word("end", 31_600, 31_800)]
        let result = OverlapMerge.merge(left, right, window: (28_000, 30_000))
        XCTAssertEqual(texts(result.words), ["in", "New", "York", "so", "later", "glitch", "end"])
    }

    /// Inside the window, too, one side's words keep their order: only the two sides are
    /// interleaved.
    func testATimestampGlitchInsideTheWindowKeepsTheSidesOrder() {
        let left = [word("in", 28_100, 28_300), word("New", 28_400, 28_700), word("York", 28_390, 28_690)]
        let result = OverlapMerge.merge(left, [], window: (28_000, 30_000))
        XCTAssertEqual(texts(result.words), ["in", "New", "York"])
    }

    /// A repeated word heard twice by both sides stays two words.
    func testARepeatedWordHeardTwiceByBothSidesStaysTwoWords() {
        let left = [word("the", 28_100, 28_200), word("the", 28_250, 28_350)]
        let right = [word("the", 28_100, 28_200), word("the", 28_250, 28_350)]
        XCTAssertEqual(texts(OverlapMerge.merge(left, right, window: (28_000, 30_000)).words), ["the", "the"])
        let shifted = [word("the", 28_240, 28_340), word("the", 28_390, 28_490)]
        XCTAssertEqual(texts(OverlapMerge.merge(left, shifted, window: (28_000, 30_000)).words), ["the", "the"])
    }

    /// Confidence is judged against the shorter side: one side that heard little still aligns.
    func testConfidenceCountsAgainstTheShorterSide() {
        let left = [word("a", 28_100, 28_300), word("b", 28_400, 28_600), word("c", 28_700, 28_900), word("d", 29_000, 29_200)]
        let right = [word("d", 29_000, 29_200)]
        let result = OverlapMerge.merge(left, right, window: (28_000, 30_000))
        XCTAssertTrue(result.confident)
        XCTAssertEqual(texts(result.words), ["a", "b", "c", "d"])
    }

    /// The right segment's first word timed late, past the window and after the word that
    /// follows it: the window comes out once, not twice.
    func testALateFirstWordOnTheRightDoesNotRepeatTheWindow() {
        let left = [word("a", 27_000, 27_300), word("b", 28_400, 28_700), word("c", 29_200, 29_500)]
        let right = [word("b", 30_400, 30_700), word("c", 29_210, 29_490), word("d", 30_800, 31_100)]
        XCTAssertEqual(texts(OverlapMerge.merge(left, right, window: (28_000, 30_000)).words), ["a", "b", "c", "d"])
        // The right's first word alone in the window, timed after the word that follows it.
        let alone = [word("x", 31_400, 31_700), word("d", 31_000, 31_300)]
        let leftX = [word("a", 27_000, 27_300), word("x", 29_000, 29_300)]
        XCTAssertEqual(texts(OverlapMerge.merge(leftX, alone, window: (28_000, 30_000)).words), ["a", "x", "d"])
        // Timed past the window but in order, it may be a word the left never heard: kept.
        let inOrder = [word("x", 30_500, 30_800), word("d", 31_000, 31_300)]
        XCTAssertEqual(texts(OverlapMerge.merge(leftX, inOrder, window: (28_000, 30_000)).words), ["a", "x", "x", "d"])
        // The left's copy is kept, at its own time.
        XCTAssertEqual(OverlapMerge.merge(leftX, alone, window: (28_000, 30_000)).words[1], leftX[1])
    }

    /// Both sides heard the same words, a little off in time, and the right's first word is
    /// timed late by any amount past the window and the word after it: no word comes out
    /// more often than the larger of its counts in the two sides inside the window, and the
    /// speech comes back word for word.
    func testALateFirstWordNeverRepeatsAWord() {
        property("merge-late-first-word") { rng in
            let cut = rng.int64(22_000...30_000)
            let window = (startMs: cut - 2_000, endMs: cut)
            var truth: [SpokenWord] = []
            var at = rng.int64(0...300)
            while at < 40_000 {
                let length = rng.int64(120...300)
                truth.append(word(rng.pick(["the", "a", "so", "ship", "it"]), at, at + length))
                at += length + rng.int64(200...600)
            }
            let inWindow = { (w: SpokenWord) in w.midMs >= window.startMs && w.midMs < window.endMs }
            // Each side's copy is off by up to 50 ms, never across a window edge.
            func heard(_ w: SpokenWord, _ rng: inout SeededGenerator) -> SpokenWord {
                var w = w
                let jitter = rng.int64(-50...50)
                let moved = w.midMs + jitter
                guard (moved >= window.startMs) == (w.midMs >= window.startMs), (moved >= window.endMs) == (w.midMs >= window.endMs)
                else { return w }
                w.startMs += jitter
                w.endMs += jitter
                return w
            }
            let left = truth.filter { $0.midMs < window.endMs }.map { heard($0, &rng) }
            var right = truth.filter { $0.midMs >= window.startMs }.map { heard($0, &rng) }
            guard right.count >= 2 else { return }
            let late = max(window.endMs, right[1].endMs + 1) + rng.int64(0...3_000) - right[0].startMs
            right[0].startMs += max(0, late)
            right[0].endMs += max(0, late)
            let result = OverlapMerge.merge(left, right, window: window)
            func counts(_ words: [SpokenWord]) -> [String: Int] { Dictionary(grouping: words, by: \.text).mapValues(\.count) }
            let outside = counts(truth.filter { !inWindow($0) }), insideLeft = counts(left.filter(inWindow))
            let insideRight = counts(truth.filter(inWindow))
            for (text, count) in counts(result.words) {
                XCTAssertLessThanOrEqual(count, (outside[text] ?? 0) + max(insideLeft[text] ?? 0, insideRight[text] ?? 0), text)
            }
            XCTAssertEqual(texts(result.words), texts(truth), "the speech, word for word")
        }
    }

    func testSameSpellingFarApartIsNotAPair() {
        let left = [word("okay", 28_100, 28_300)]
        let right = [word("okay", 29_500, 29_800)]
        let result = OverlapMerge.merge(left, right, window: (28_000, 30_000))
        XCTAssertEqual(texts(result.words), ["okay", "okay"], "two utterances 1.4 s apart are two words")
    }

    // MARK: Generators

    private let vocabulary = ["the", "a", "merge", "queue", "parser", "land", "first", "then", "okay", "so", "we",
                              "ship", "it", "test", "Vapor", "session", "and", "of", "to", "fix", "build", "cut"]

    /// Speech with word times, from `start` to `end` milliseconds.
    private func speech(_ rng: inout SeededGenerator, from start: Int64, to end: Int64) -> [SpokenWord] {
        var words: [SpokenWord] = []
        var at = start + rng.int64(0...300)
        while true {
            let length = rng.int64(120...600)
            guard at + length <= end else { return words }
            words.append(word(rng.pick(vocabulary), at, at + length))
            at += length + rng.int64(0...(rng.chance(0.1) ? 1500 : 300))
        }
    }

    /// Cuts `truth` into segments at `cuts`, each next segment reaching back 2 s, as a
    /// recogniser that hears every word whole would return them.
    private func segments(_ truth: [SpokenWord], cuts: [Int64]) -> (segments: [[SpokenWord]], windows: [(startMs: Int64, endMs: Int64)]) {
        let bounds = [Int64.min] + cuts + [Int64.max]
        var result: [[SpokenWord]] = []
        for index in 0..<(bounds.count - 1) {
            let from = index == 0 ? Int64.min : bounds[index] - 2000
            result.append(truth.filter { $0.midMs >= from && $0.midMs < bounds[index + 1] })
        }
        return (result, cuts.map { ($0 - 2000, $0) })
    }

    /// What a recogniser gets wrong near a segment's edge: a word cut short, a word missed,
    /// a word misheard, times a little off.
    private func roughen(_ words: [SpokenWord], _ rng: inout SeededGenerator, window: (startMs: Int64, endMs: Int64), leftSide: Bool) -> [SpokenWord] {
        var out: [SpokenWord] = []
        for var w in words {
            let inWindow = w.midMs >= window.startMs && w.midMs < window.endMs
            if inWindow {
                if rng.chance(0.15) { continue }
                if rng.chance(0.15) { w.text = String(w.text.prefix(max(1, w.text.count - 2))) + (leftSide ? "" : "s") }
                // A recogniser places a word only within its own segment's audio.
                var jitter = rng.int64(-100...100)
                if leftSide { jitter = min(jitter, window.endMs - 1 - w.midMs) } else { jitter = max(jitter, window.startMs - w.midMs) }
                w.startMs += jitter
                w.endMs += jitter
            }
            out.append(w)
        }
        return out
    }

    private func randomBoundary(_ rng: inout SeededGenerator) -> (left: [SpokenWord], right: [SpokenWord], window: (startMs: Int64, endMs: Int64)) {
        let truth = speech(&rng, from: 0, to: 40_000)
        let cut = rng.int64(22_000...30_000)
        let (parts, windows) = segments(truth, cuts: [cut])
        return (roughen(parts[0], &rng, window: windows[0], leftSide: true),
                roughen(parts[1], &rng, window: windows[0], leftSide: false), windows[0])
    }

    // MARK: Properties

    /// Whether `words` holds `w` or its twin: the same spelling within the tolerance.
    private func keeps(_ w: SpokenWord, in index: [String: [Int64]]) -> Bool {
        index[w.matchKey]?.contains { abs($0 - w.midMs) <= OverlapMerge.tolerance } == true
    }

    private func timesByKey(_ words: [SpokenWord]) -> [String: [Int64]] {
        Dictionary(grouping: words, by: \.matchKey).mapValues { $0.map(\.midMs) }
    }

    /// Marks each word with its side, in the language field the merge does not read, so a
    /// word can be traced to the side it came from.
    private func tagged(_ words: [SpokenWord], _ side: String) -> [SpokenWord] {
        words.enumerated().map { index, word in
            var word = word
            word.language = "\(side)\(index)"
            return word
        }
    }

    /// The promises of a merge, for any `left`, `right`, and `window`: each side's words keep
    /// that side's order; when each side is in time order, so is the output; no word lost
    /// (each input word or its twin, same spelling within the tolerance, is in the output);
    /// and nothing invented (each output word is an input word, used at most once).
    private func checkPromises(_ left: [SpokenWord], _ right: [SpokenWord], _ window: (startMs: Int64, endMs: Int64),
                               file: StaticString = #filePath, line: UInt = #line) -> OverlapMerge.Result {
        let left = tagged(left, "L"), right = tagged(right, "R")
        let result = OverlapMerge.merge(left, right, window: window)
        for (side, input) in [("L", left), ("R", right)] {
            let kept = result.words.filter { $0.language?.hasPrefix(side) == true }
            var position = input.startIndex
            for word in kept {
                guard let found = input[position...].firstIndex(of: word) else {
                    XCTFail("side \(side) reordered or invented \(word.text)", file: file, line: line)
                    break
                }
                position = found + 1
            }
        }
        let sorted = { (words: [SpokenWord]) in zip(words, words.dropFirst()).allSatisfy { $0.midMs <= $1.midMs } }
        // Sides in time order, each within its own audio, give a result in time order.
        if sorted(left), sorted(right), left.allSatisfy({ $0.midMs < window.endMs }), right.allSatisfy({ $0.midMs >= window.startMs }) {
            XCTAssertTrue(sorted(result.words), "out of time order", file: file, line: line)
        }
        XCTAssertEqual(result.words.count, left.count + right.count - result.paired, file: file, line: line)
        XCTAssertEqual(Set(result.words).count, result.words.count, "a word used twice", file: file, line: line)
        let index = timesByKey(result.words)
        for w in left + right {
            // The right's first word, timed past the window and after the next word, pairs by
            // spelling alone.
            let lateFirst = w == right.first && right.count >= 2 && w.midMs >= window.endMs && w.midMs > right[1].midMs
                && index[w.matchKey] != nil
            XCTAssertTrue(lateFirst || keeps(w, in: index), "lost \(w.text) at \(w.startMs)", file: file, line: line)
        }
        return result
    }

    func testNoWordOfEitherSideIsLost() {
        property("merge-no-loss") { rng in
            let (left, right, window) = randomBoundary(&rng)
            let result = checkPromises(left, right, window)
            if !result.confident {
                XCTAssertEqual(result.words.count, left.count + right.count, "weak alignment keeps both sides")
            }
        }
    }

    /// The same promises for inputs no recogniser would give: any words, any order, any
    /// window, repeated spellings, equal times, and times of zero.
    func testEachSideKeepsItsOwnOrderForAnyInput() {
        property("merge-side-order-any-input") { rng in
            func words(_ rng: inout SeededGenerator) -> [SpokenWord] {
                (0..<rng.int(0...12)).map { _ in
                    let start = rng.chance(0.1) ? 0 : rng.int64(25_000...33_000)
                    return word(rng.pick(["so", "we", "ship", "on", "tuesday", "then"]), start, start + rng.int64(0...600))
                }
            }
            let left = words(&rng), right = words(&rng)
            let start = rng.int64(25_000...32_000)
            _ = checkPromises(left, right, (start, start + rng.int64(0...4_000)))
        }
    }

    /// Two sides each in time order, each within its own audio (the left up to the window's
    /// end, the right from its start), merge in time order with each side's own order.
    func testSortedSidesMergeInTimeOrder() {
        property("merge-sorted-sides") { rng in
            func words(_ rng: inout SeededGenerator, from: Int64, to: Int64) -> [SpokenWord] {
                var at = from
                var out: [SpokenWord] = []
                for _ in 0..<rng.int(0...12) {
                    at += rng.int64(0...400)
                    let length = rng.int64(0...300)
                    guard at + length < to else { break }
                    out.append(word(rng.pick(["so", "we", "ship", "on", "the"]), at, at + length))
                }
                return out
            }
            _ = checkPromises(words(&rng, from: 25_000, to: 30_000), words(&rng, from: 28_000, to: 33_000), (28_000, 30_000))
        }
    }

    /// Words heard whole by every segment merge, left to right, back into the speech exactly
    /// (a small full case of the whole chain). With errors near the edges the result is still
    /// in time order and keeps every word some segment heard.
    func testMergingLeftToRightRebuildsTheSpeech() {
        property("merge-fold") { rng in
            let count = rng.int(2...5)
            var cuts: [Int64] = []
            var at: Int64 = 0
            for _ in 1..<count {
                at += rng.int64(20_000...30_000)
                cuts.append(at)
            }
            let truth = speech(&rng, from: 0, to: at + rng.int64(1_000...30_000))
            let (clean, windows) = segments(truth, cuts: cuts)
            XCTAssertEqual(OverlapMerge.mergeAll(clean, windows: windows), truth)

            var rough = clean
            for (index, window) in windows.enumerated() {
                rough[index] = roughen(rough[index], &rng, window: window, leftSide: true)
                rough[index + 1] = roughen(rough[index + 1], &rng, window: window, leftSide: false)
            }
            let merged = OverlapMerge.mergeAll(rough, windows: windows)
            let sorted = { (words: [SpokenWord]) in zip(words, words.dropFirst()).allSatisfy { $0.midMs <= $1.midMs } }
            if rough.allSatisfy(sorted) { XCTAssertTrue(sorted(merged)) }
            let index = timesByKey(merged)
            for w in rough.joined() {
                XCTAssertTrue(keeps(w, in: index), "lost \(w.text) at \(w.startMs)")
            }
        }
    }

    /// A word with a zero timestamp deep in a later segment stays where it was said in the
    /// whole recording's transcript.
    func testAZeroTimestampDeepInALaterSegmentStaysInPlace() {
        property("merge-zero-time", cases: 30) { rng in
            let cuts: [Int64] = [25_000, 50_000, 75_000]
            var truth = speech(&rng, from: 0, to: 100_000)
            let (clean, windows) = segments(truth, cuts: cuts)
            var segmentsWithGlitch = clean
            // A word of a later segment, clear of both its windows, so a later merge passes it.
            let k = rng.int(1...3)
            let low = cuts[k - 1] + 1_000, high = k < cuts.count ? cuts[k] - 3_000 : 100_000
            guard let inSegment = clean[k].firstIndex(where: { $0.midMs > low && $0.midMs < high }),
                  let inTruth = truth.firstIndex(of: clean[k][inSegment]) else { return }
            segmentsWithGlitch[k][inSegment].startMs = 0
            segmentsWithGlitch[k][inSegment].endMs = 0
            truth[inTruth] = segmentsWithGlitch[k][inSegment]
            XCTAssertEqual(OverlapMerge.mergeAll(segmentsWithGlitch, windows: windows), truth)
        }
    }
}
