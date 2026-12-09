import XCTest
@testable import VaporMacCore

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
        XCTAssertEqual(texts(result.words), ["so", "fluid", "audio", "flu", "a", "dio", "works"])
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
                let jitter = rng.int64(-100...100)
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

    /// No word of either side is lost: every input word is in the output, or its twin is (same
    /// spelling, within the tolerance). Nothing is invented, and only pairs are counted once.
    func testNoWordOfEitherSideIsLost() {
        property("merge-no-loss") { rng in
            let (left, right, window) = randomBoundary(&rng)
            let result = OverlapMerge.merge(left, right, window: window)
            XCTAssertEqual(result.words.count, left.count + right.count - result.paired)
            for w in left + right {
                XCTAssertTrue(result.words.contains { $0 == w || ($0.matchKey == w.matchKey && abs($0.midMs - w.midMs) <= OverlapMerge.tolerance) },
                              "lost \(w.text) at \(w.startMs)")
            }
            let inputs = Set(left + right)
            XCTAssertTrue(result.words.allSatisfy(inputs.contains), "a word was invented")
            if !result.confident { XCTAssertEqual(result.words, left + right) }
            // What lies outside the window stays as it was, at the start and at the end.
            let before = left.prefix { $0.midMs < window.startMs }
            let after = right.drop { $0.midMs < window.endMs }
            XCTAssertEqual(Array(result.words.prefix(before.count)), Array(before))
            XCTAssertEqual(Array(result.words.suffix(after.count)), Array(after))
        }
    }

    /// When both sides heard the window the same, the window is kept once, and merging a
    /// segment with itself gives the segment back.
    func testIdenticalOverlapsMergeToOneCopy() {
        property("merge-identical") { rng in
            let words = speech(&rng, from: 0, to: 30_000)
            let window = (startMs: rng.int64(0...20_000), endMs: Int64(30_000))
            let overlap = words.filter { $0.midMs >= window.startMs }
            let after = speech(&rng, from: 30_000, to: 35_000)
            let merged = OverlapMerge.merge(words, overlap + after, window: window)
            XCTAssertTrue(merged.confident)
            XCTAssertEqual(merged.words, words + after)
            XCTAssertEqual(OverlapMerge.merge(words, overlap, window: window).words, words)
        }
    }

    /// Words heard whole by every segment merge, left to right, back into the speech exactly;
    /// with errors near the edges, merging left to right equals merging right to left.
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
            var fromRight = rough.last!
            for index in stride(from: rough.count - 2, through: 0, by: -1) {
                fromRight = OverlapMerge.merge(rough[index], fromRight, window: windows[index]).words
            }
            XCTAssertEqual(OverlapMerge.mergeAll(rough, windows: windows), fromRight)
        }
    }
}
