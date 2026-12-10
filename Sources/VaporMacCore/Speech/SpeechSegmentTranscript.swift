// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

/// A final decode of one 16 kHz segment. Times are relative to the first sample.
/// An absent word list means this decoder supplied only text.
public struct SpeechSegmentTranscript: Equatable, Sendable {
    public let text: String
    public let words: [SpokenWord]?

    public init(text: String, words: [SpokenWord]? = nil) {
        self.text = text
        self.words = words.flatMap { Self.align($0, with: text) }
    }

    /// Keep timing evidence only when every recognized word has one matching range.
    /// The transcript supplies case and punctuation when time-aligned chunks are joined.
    private static func align(_ words: [SpokenWord], with text: String) -> [SpokenWord]? {
        let spellings = text.split(whereSeparator: \.isWhitespace)
        guard spellings.count == words.count else { return nil }
        var aligned: [SpokenWord] = []
        aligned.reserveCapacity(words.count)
        for (word, spelling) in zip(words, spellings) {
            guard matchKey(word.text) == matchKey(String(spelling)) else { return nil }
            var copy = word
            copy.text = String(spelling)
            aligned.append(copy)
        }
        return aligned
    }

    private static func matchKey(_ text: String) -> String {
        let folded = text.lowercased().filter { !$0.isPunctuation }
        return folded.isEmpty ? text : folded
    }
}

extension SpokenWord {
    /// Converts engine seconds to milliseconds within the original (unpadded) audio.
    public init?(recognized text: String, startSeconds: Double, endSeconds: Double,
                 frames: Int, language: String? = nil, confidence: Float? = nil) {
        let duration = Double(frames) / 16_000
        guard !text.isEmpty, startSeconds.isFinite, endSeconds.isFinite,
              startSeconds >= 0, startSeconds < duration, endSeconds >= startSeconds else { return nil }
        let endMs = min(Int64(frames / 16), Int64((min(duration, endSeconds) * 1_000).rounded()))
        self.init(text, startMs: min(endMs, Int64((startSeconds * 1_000).rounded())), endMs: endMs,
                  language: language, confidence: confidence.flatMap { (0...1).contains($0) ? $0 : nil })
    }
}
