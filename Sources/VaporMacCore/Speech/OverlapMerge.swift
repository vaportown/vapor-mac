// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Joins the words of two adjacent recognition segments that overlap in time.
//
// After a forced cut the next segment starts 2 s before the cut, so the window
// `[window.startMs, window.endMs)` was heard by both. The algorithm:
//
// 1. The left segment's words before its first word whose midpoint is in the window, and the
//    right segment's words from its second word on, starting at the first whose midpoint is
//    at or after the window's end, are kept exactly as they are, in their own order, whatever
//    their times say. The right segment's first word always joins the window's words: its
//    audio starts in the window.
// 2. The words between, from each side, are aligned by the longest common subsequence of
//    their spellings (lower case, letters and digits), where two words may pair only if
//    their midpoints are within `tolerance` (200 ms) of each other. One exception: when the
//    right segment's first word is timed past the window and after the word that follows
//    it, its time is the recogniser's mistake, so it pairs by spelling alone, and the left
//    side's copy of that pair is the one kept. A first word timed past the window but in
//    order is taken at its time: it may be a word the left side never heard.
// 3. If at least half of the shorter side pairs, the alignment is confident: each pair is
//    one word, taken from the side that holds it farther from that segment's edge, and every
//    unpaired word of either side is kept.
// 4. Otherwise every word in the window from both sides is kept.
//
// The window's words from the two sides are then merged like one step of a merge sort: by
// midpoint, ties to the left, each side's words staying in that side's own order. So the
// merge never reorders what one side heard, and when each side is in time order, and heard
// only its own audio (the left nothing after the window, the right nothing before it), so
// is the result. No word of either side is dropped except as the twin of a word that is kept; a
// duplicated phrase can be read past or fixed, a dropped one cannot be recovered.

/// A recognised word with its times in speech milliseconds from the recording's start.
public struct SpokenWord: Codable, Sendable, Equatable, Hashable {
    public var text: String
    public var startMs: Int64
    public var endMs: Int64
    /// The speaker's key (`s1`), if speakers were found.
    public var speaker: String?
    /// The word's language as a BCP 47 tag, if known.
    public var language: String?

    /// The recognizer's word probability, when the engine supplies one.
    public var confidence: Float?

    enum CodingKeys: String, CodingKey {
        case text, speaker, language, confidence
        case startMs = "start_ms"
        case endMs = "end_ms"
    }

    public init(_ text: String, startMs: Int64, endMs: Int64, speaker: String? = nil, language: String? = nil, confidence: Float? = nil) {
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
        self.speaker = speaker
        self.language = language
        self.confidence = confidence
    }

    var midMs: Int64 { startMs + (endMs - startMs) / 2 }

    /// The spelling words are matched by.
    var matchKey: String {
        let folded = String(text.lowercased().unicodeScalars.filter { $0.properties.isAlphabetic || ("0"..."9").contains($0) })
        return folded.isEmpty ? text.lowercased() : folded
    }
}

public enum OverlapMerge {
    /// How far apart two copies of one word may be, in milliseconds.
    public static let tolerance: Int64 = 200

    public struct Result: Sendable, Equatable {
        public var words: [SpokenWord]
        /// False when the window's words were kept from both sides because they did not align.
        public var confident: Bool
        /// Words that were paired and kept once.
        public var paired: Int
    }

    /// Merges `left` and `right`, which both heard `window`.
    public static func merge(_ left: [SpokenWord], _ right: [SpokenWord], window: (startMs: Int64, endMs: Int64)) -> Result {
        let leftSplit = left.firstIndex { $0.midMs >= window.startMs } ?? left.endIndex
        let rightSplit = right.indices.dropFirst().first { right[$0].midMs >= window.endMs } ?? right.endIndex
        let a = Array(left[leftSplit...]), b = Array(right[..<rightSplit])
        let lateFirst = right.count >= 2 && right[0].midMs >= window.endMs && right[0].midMs > right[1].midMs
        let pairs = align(a, b, lateFirst: lateFirst)
        let shorter = min(a.count, b.count)
        let confident = shorter == 0 || pairs.count * 2 >= shorter
        var dropLeft = Set<Int>(), dropRight = Set<Int>()
        if confident {
            for (pi, pj) in pairs {
                if lateFirst, pj == 0 {
                    dropRight.insert(pj)
                    continue
                }
                let fromLeftEdge = window.endMs - a[pi].midMs
                let fromRightEdge = b[pj].midMs - window.startMs
                if fromLeftEdge >= fromRightEdge { dropRight.insert(pj) } else { dropLeft.insert(pi) }
            }
        }
        let sideA = a.indices.filter { !dropLeft.contains($0) }.map { a[$0] }
        let sideB = b.indices.filter { !dropRight.contains($0) }.map { b[$0] }
        var middle: [SpokenWord] = []
        middle.reserveCapacity(sideA.count + sideB.count)
        var i = 0, j = 0
        while i < sideA.count || j < sideB.count {
            if j == sideB.count || (i < sideA.count && sideA[i].midMs <= sideB[j].midMs) {
                middle.append(sideA[i])
                i += 1
            } else {
                middle.append(sideB[j])
                j += 1
            }
        }
        let words = Array(left[..<leftSplit]) + middle + Array(right[rightSplit...])
        return Result(words: words, confident: confident, paired: confident ? pairs.count : 0)
    }

    /// Merges segments left to right, each boundary with its own window: the order in which
    /// segments are recognised.
    public static func mergeAll(_ segments: [[SpokenWord]], windows: [(startMs: Int64, endMs: Int64)]) -> [SpokenWord] {
        precondition(windows.count == max(0, segments.count - 1), "one window between each two segments")
        guard var words = segments.first else { return [] }
        for (index, window) in windows.enumerated() {
            words = merge(words, segments[index + 1], window: window).words
        }
        return words
    }

    /// Index pairs of the longest common subsequence of `a` and `b` under the pairing rule.
    /// With `lateFirst`, `b`'s first word pairs by spelling alone.
    static func align(_ a: [SpokenWord], _ b: [SpokenWord], lateFirst: Bool = false) -> [(Int, Int)] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        let ka = a.map(\.matchKey), kb = b.map(\.matchKey)
        func pairs(_ i: Int, _ j: Int) -> Bool {
            ka[i] == kb[j] && ((lateFirst && j == 0) || abs(a[i].midMs - b[j].midMs) <= tolerance)
        }
        let width = b.count + 1
        var table = [Int](repeating: 0, count: (a.count + 1) * width)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i * width + j] = pairs(i, j)
                    ? table[(i + 1) * width + j + 1] + 1
                    : max(table[(i + 1) * width + j], table[i * width + j + 1])
            }
        }
        var result: [(Int, Int)] = []
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if pairs(i, j), table[i * width + j] == table[(i + 1) * width + j + 1] + 1 {
                result.append((i, j))
                i += 1
                j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return result
    }
}
