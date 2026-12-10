// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import FluidAudio
import Foundation
import NaturalLanguage
import VaporMacCore

/// Locally known names. The app supplies registered projects and names a person gave a speaker.
public struct SpeechKeywordVocabulary: Sendable, Equatable {
    let terms: [String]

    public init(projectNames: [String], speakerNames: [String]) {
        var names: [String] = []
        var seen: Set<String> = []
        // Prefer names a person supplied explicitly, then the registered projects in catalogue order.
        for value in (speakerNames.prefix(300) + projectNames.prefix(300)).prefix(300) {
            guard value.utf8.count <= 64 else { continue }
            let parts = value.split(separator: " ")
            let name = parts.joined(separator: " ")
            guard (1...3).contains(parts.count), name.count >= 3, name.contains(where: \.isLetter),
                  name.allSatisfy({ $0.isLetter || $0.isNumber || " -_'’".contains($0) }),
                  seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
            if names.count == 300 { break }
        }
        self.terms = names
    }
}

actor SpeechKeywordScorer {
    static let modelID = "parakeet-keywords"
    static let manifest: Result<ModelManifest, Error> = Result {
        guard let url = Bundle.module.url(forResource: modelID, withExtension: "json") else { throw CocoaError(.fileNoSuchFile) }
        return try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url))
    }

    struct Hit: Sendable {
        let term: String
        let score: Float
        let start: Double
        let end: Double
    }

    private struct Components: Sendable {
        let tokenizer: CtcTokenizer
        let spotter: CtcKeywordSpotter
    }
    private let root: URL
    private let idleSeconds: TimeInterval
    private var loading: Task<Components?, Error>?
    private var active = 0
    private var eviction: Task<Void, Never>?

    init(root: URL, idleSeconds: TimeInterval) {
        self.root = root
        self.idleSeconds = idleSeconds
    }

    private func components() async throws -> Components? {
        if let loading { return try await loading.value }
        let load = Task<Components?, Error> { [root] in
            guard let directory = try ModelStore(root: root).verifiedEntry(for: Self.manifest.get()) else { return nil }
            // FluidAudio debug logs include sample values. Drop those messages at their source.
            AppLogger.minimumLevel = max(.warning, AppLogger.minimumLevel)
            let models = try await CtcModels.loadDirect(from: directory)
            let tokenizer = try await CtcTokenizer.load(from: directory)
            return Components(tokenizer: tokenizer, spotter: CtcKeywordSpotter(models: models))
        }
        loading = load
        do {
            let result = try await load.value
            if result == nil { loading = nil }
            return result
        } catch {
            loading = nil
            throw error
        }
    }

    func refine(_ transcript: SpeechSegmentTranscript, audio: [Float], vocabulary: SpeechKeywordVocabulary) async throws -> SpeechSegmentTranscript {
        guard let words = transcript.words, (3...512).contains(words.count), !vocabulary.terms.isEmpty,
              audio.count <= 32 * 16_000, transcript.text.utf8.count <= 8192 else { return transcript }
        let language = NLLanguageRecognizer()
        language.processString(transcript.text)
        guard language.languageHypotheses(withMaximum: 1)[.english, default: 0] >= 0.8 else { return transcript }
        let candidates = Self.candidates(words, vocabulary.terms)
        guard !candidates.isEmpty else { return transcript }
        active += 1
        eviction?.cancel()
        defer {
            active -= 1
            if active == 0, loading != nil {
                eviction = Task { [weak self, idleSeconds] in
                    do { try await Task.sleep(for: .seconds(idleSeconds)) } catch { return }
                    await self?.unload()
                }
            }
        }
        do {
            guard let models = try await components() else { return transcript }
            try Task.checkCancellation()
            let entries = candidates.keys.sorted().map { CustomVocabularyTerm(text: $0, ctcTokenIds: models.tokenizer.encode($0.lowercased())) }
            let result = try await models.spotter.spotKeywordsWithLogProbs(audioSamples: audio, customVocabulary: .init(terms: entries), minScore: -4)
            try Task.checkCancellation()
            let hits = result.detections.map { Hit(term: $0.term.text, score: $0.score, start: $0.startTime, end: $0.endTime) }
            return Self.apply(hits, candidates: candidates, transcript: transcript)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return transcript
        }
    }

    private func unload() {
        if active == 0 { loading = nil }
    }

    private static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func candidates(_ words: [SpokenWord], _ terms: [String]) -> [String: [Range<Int>]] {
        var found: [String: [Range<Int>]] = [:]
        let keys = words.map { key($0.text) }
        for term in terms.prefix(300) {
            if found.count == 40 { break }
            let count = term.split(separator: " ").count
            let wanted = key(term)
            guard !wanted.isEmpty, (1...3).contains(count), count <= words.count else { continue }
            for start in 0...(words.count - count) {
                let range = start..<(start + count)
                let heard = keys[range].joined()
                guard !heard.isEmpty, abs(wanted.count - heard.count) <= wanted.count / 3,
                      StringUtils.levenshteinDistance(heard, wanted) <= wanted.count / 3 else { continue }
                found[term, default: []].append(range)
            }
        }
        return found
    }

    static func apply(_ hits: [Hit], candidates: [String: [Range<Int>]], transcript: SpeechSegmentTranscript) -> SpeechSegmentTranscript {
        guard var words = transcript.words else { return transcript }
        let tokens = transcript.text.split(whereSeparator: \.isWhitespace)
        guard tokens.count == words.count else { return transcript }
        var choices: [Range<Int>: Set<String>] = [:]
        for hit in hits where hit.score.isFinite && hit.score >= -4 && hit.start.isFinite && hit.end.isFinite && hit.start >= 0 && hit.end > hit.start {
            let start = hit.start * 1000
            let end = hit.end * 1000
            let matches = candidates[hit.term, default: []].filter { range in
                let wordStart = Double(words[range.lowerBound].startMs)
                let wordEnd = Double(words[range.upperBound - 1].endMs)
                let overlap = min(end, wordEnd) - max(start, wordStart)
                // A CTC frame spans about 80 ms. Support minor recognizer timing drift
                // while requiring the detection itself to fall chiefly in these words.
                return wordEnd > wordStart && overlap > 0
                    && overlap >= (end - start) * 0.5 && overlap >= (wordEnd - wordStart) * 0.25
                    && start >= wordStart - 160 && end <= wordEnd + 160
            }
            if matches.count == 1, let range = matches.first { choices[range, default: []].insert(hit.term) }
        }
        var replacements: [(Range<String.Index>, String)] = []
        for (range, names) in choices {
            // Ambiguity, including overlapping candidates of different lengths, leaves the words as heard.
            guard names.count == 1, let name = names.first,
                  !choices.keys.contains(where: { $0 != range && $0.overlaps(range) }) else { continue }
            for (index, target) in zip(range, name.split(separator: " ")) {
                let token = tokens[index]
                guard let first = token.firstIndex(where: { $0.isLetter || $0.isNumber }),
                      let last = token.lastIndex(where: { $0.isLetter || $0.isNumber }) else { continue }
                let letters = first..<token.index(after: last)
                guard token[letters] != target else { continue }
                replacements.append((letters, String(target)))
                words[index].text = String(token[..<first]) + String(target) + String(token[letters.upperBound...])
                words[index].confidence = nil
            }
        }
        guard !replacements.isEmpty else { return transcript }
        var text = ""
        var start = transcript.text.startIndex
        for (span, replacement) in replacements.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            text += transcript.text[start..<span.lowerBound] + replacement
            start = span.upperBound
        }
        text += transcript.text[start...]
        return SpeechSegmentTranscript(text: text, words: words)
    }
}
