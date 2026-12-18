// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

extension NearbyReading {
    /// Search only the approved body. Neither the query nor the passages are
    /// sent to the Mac, stored in an index, or used to request a language model.
    // spec[impl library.reader.search]
    public struct Query: Equatable, Sendable {
        public enum Filter: Sendable { case all, text, blank }
        public var text = ""
        public var filter = Filter.all
        public var meaning = false
        public init() {}
    }

    public struct Matches: Sendable {
        public enum Mode: Sendable { case pages, text, meaning, fallback }
        public struct Hit: Sendable, Identifiable {
            public let id: Int
            public let excerpt: String
        }
        public let mode: Mode
        public let hits: [Hit]
    }

    /// Keep one result per page, with the most relevant passage in the row.
    /// If the model cannot cover every candidate, use text for the whole search.
    typealias Distance = (String) -> Double?

    #if compiler(>=6.2)
    @concurrent
    #endif
    func search(_ query: Query) async throws -> Matches {
        try matches(query, distance: Self.distance)
    }

    func matches(_ query: Query, distance: (String, String) -> Distance?) throws -> Matches {
        try Task.checkCancellation()
        let phrase = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pages = markdown.components(separatedBy: "\u{c}")
        let candidates = pages.enumerated().compactMap { offset, page -> (Int, String)? in
            let prose = page.trimmingCharacters(in: .whitespacesAndNewlines)
            if query.filter == .text && prose.isEmpty || query.filter == .blank && !prose.isEmpty { return nil }
            return (offset, prose)
        }
        let semantic = query.meaning && !phrase.isEmpty
        if semantic, phrase.utf8.count <= 512, markdown.utf8.count <= 32 * 1024, candidates.count <= 64,
           !candidates.isEmpty, let score = distance(phrase, String(markdown.prefix(2048))),
           let ranked = try ranked(candidates, score: score) {
            return Matches(mode: .meaning, hits: ranked)
        }
        var hits: [Matches.Hit] = []
        for (page, source) in candidates {
            try Task.checkCancellation()
            var start = source.startIndex
            if !phrase.isEmpty {
                guard let match = source.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
                start = source.index(match.lowerBound, offsetBy: -48, limitedBy: start) ?? start
            }
            hits.append(.init(id: page, excerpt: String(source[start...].prefix(200))))
        }
        return Matches(mode: phrase.isEmpty ? .pages : semantic ? .fallback : .text, hits: hits)
    }

    private func ranked(_ pages: [(Int, String)], score: Distance) throws -> [Matches.Hit]? {
        var ranking: [(Double, Matches.Hit)] = []
        for (page, source) in pages where !source.isEmpty {
            var remainder = source[...]
            var best = Double.infinity
            var excerpt = ""
            while !remainder.isEmpty {
                try Task.checkCancellation()
                let passage = remainder.prefix(320)
                guard let value = score(String(passage)), value.isFinite else { return nil }
                if value < best {
                    best = value
                    excerpt = String(passage)
                }
                remainder = remainder[passage.endIndex...]
            }
            ranking.append((best, .init(id: page, excerpt: excerpt)))
        }
        return ranking.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static func distance(_ query: String, sample: String) -> Distance? {
        #if canImport(NaturalLanguage)
        guard let language = NLLanguageRecognizer.dominantLanguage(for: sample),
              let model = NLEmbedding.sentenceEmbedding(for: language),
              let target = model.vector(for: query) else { return nil }
        let norm = target.reduce(0) { $0 + $1 * $1 }
        return { passage in
            guard let vector = model.vector(for: passage), vector.count == target.count else { return nil }
            let scale = sqrt(norm * vector.reduce(0) { $0 + $1 * $1 })
            guard scale > 0 else { return nil }
            return 1 - zip(target, vector).reduce(0) { $0 + $1.0 * $1.1 } / scale
        }
        #else
        return nil
        #endif
    }
}
