// Joins the words of two adjacent recognition segments that overlap in time.
//
// After a forced cut the next segment starts 2 s before the cut, so the window
// `[window.startMs, window.endMs)` was heard by both. The algorithm:
//
// 1. Words of the left segment whose midpoint is before the window, and words of the right
//    segment whose midpoint is at or after its end, are kept as they are.
// 2. The words in the window from each side are aligned by the longest common subsequence
//    of their spellings (lower case, letters and digits), where two words may pair only if
//    their midpoints are within `tolerance` (200 ms) of each other.
// 3. If at least half of the shorter side pairs, the alignment is confident: each pair is
//    one word, taken from the side that holds it farther from that segment's edge, and every
//    unpaired word of either side is kept.
// 4. Otherwise every word in the window from both sides is kept.
//
// Either way the result is ordered by word time (midpoint), stable on ties, left side before
// right: the merge never reorders what was said. No word of either side is dropped except
// as the twin of a word that is kept; a duplicated phrase can be read past or fixed, a
// dropped one cannot be recovered.

/// A recognised word with its times in speech milliseconds from the recording's start.
public struct SpokenWord: Sendable, Equatable, Hashable {
    public var text: String
    public var startMs: Int64
    public var endMs: Int64
    /// The speaker's key (`s1`), if speakers were found.
    public var speaker: String?
    /// The word's language as a BCP 47 tag, if known.
    public var language: String?

    public init(_ text: String, startMs: Int64, endMs: Int64, speaker: String? = nil, language: String? = nil) {
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
        self.speaker = speaker
        self.language = language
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

    /// Merges `left` and `right`, which both heard `window`. The result is in time order
    /// whatever order the inputs are in.
    public static func merge(_ left: [SpokenWord], _ right: [SpokenWord], window: (startMs: Int64, endMs: Int64)) -> Result {
        let keptLeft = left.filter { $0.midMs < window.startMs }
        let a = left.filter { $0.midMs >= window.startMs }
        let b = right.filter { $0.midMs < window.endMs }
        let keptRight = right.filter { $0.midMs >= window.endMs }
        let pairs = align(a, b)
        let shorter = min(a.count, b.count)
        let confident = shorter == 0 || pairs.count * 2 >= shorter
        var middle: [SpokenWord] = []
        if confident {
            let pairedLeft = Set(pairs.map(\.0)), pairedRight = Set(pairs.map(\.1))
            for (pi, pj) in pairs {
                let fromLeftEdge = window.endMs - a[pi].midMs
                let fromRightEdge = b[pj].midMs - window.startMs
                middle.append(fromLeftEdge >= fromRightEdge ? a[pi] : b[pj])
            }
            middle += a.indices.filter { !pairedLeft.contains($0) }.map { a[$0] }
            middle += b.indices.filter { !pairedRight.contains($0) }.map { b[$0] }
        } else {
            middle = a + b
        }
        // Stable by time; ties keep the order above, which puts the left side first.
        let words = (keptLeft + middle + keptRight).enumerated()
            .sorted { ($0.element.midMs, $0.offset) < ($1.element.midMs, $1.offset) }
            .map(\.element)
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
    static func align(_ a: [SpokenWord], _ b: [SpokenWord]) -> [(Int, Int)] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        let ka = a.map(\.matchKey), kb = b.map(\.matchKey)
        func pairs(_ i: Int, _ j: Int) -> Bool {
            ka[i] == kb[j] && abs(a[i].midMs - b[j].midMs) <= tolerance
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
