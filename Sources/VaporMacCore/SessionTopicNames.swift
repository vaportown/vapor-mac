// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// spec[impl session.grid.topics]
/// One vote per session and phrase. Keep the candidates local to one map pass.
package enum SessionTopicNames {
    package struct Document: Sendable {
        fileprivate var phrases: [String: Int] = [:]

        package init(title: String, project: String, inputs: [String]) {
            for input in inputs.prefix(2) {
                for term in Self.terms(in: input) { phrases[term] = 3 }
            }
            // Prefer a title phrase confirmed by the generated text. Ten
            // repetitions in one summary still count as one vote.
            for term in Self.terms(in: title) { phrases[term] = phrases[term] == nil ? 5 : 6 }
            if project.allSatisfy({ $0.isLetter || $0 == "-" || $0 == " " }) {
                // A second group from Field Guide shouldn't become "Field".
                let name = project.replacingOccurrences(of: "-", with: " ")
                for term in Self.terms(in: name) where term.lowercased() == name.lowercased() {
                    if phrases[term] == nil { phrases[term] = 2 }
                }
            }
        }

        private static func terms(in text: String) -> Set<String> {
            var result: Set<String> = []
            var previous: String?
            for token in text.split(maxSplits: 48, whereSeparator: \.isWhitespace).prefix(48) {
                // Reject an entire address, path or identifier. Splitting on
                // punctuation would turn private host and path parts into words.
                // Strip a sentence ending, never a leading dot inside quotes.
                var word = String(token).trimmingCharacters(in: punctuation)
                if word.last == "." { word.removeLast() }
                guard (2...20).contains(word.count), word.allSatisfy(\.isLetter),
                      !(word.count >= 8 && word.allSatisfy(\.isHexDigit)), !ignored.contains(word.lowercased()) else {
                    previous = nil
                    continue
                }
                let term = word.dropFirst().contains(where: \.isUppercase) ? word : word.lowercased()
                result.insert(term)
                if let previous, token.first == word.first, previous.count + term.count < 23 {
                    result.insert(previous + " " + term)
                }
                previous = token.last == word.last ? term : nil
            }
            return result
        }
    }

    private static let punctuation = CharacterSet(charactersIn: ",:;!?()[]\"“”")
    private static let ignored: Set<String> = Set("""
        a an and are as at be by can do for from has how if in into is it its of on or our so than that the their
        them then these this to was we when where which while will with you your
        add after also before between change changes check compare create did find fix get have improve keep make new
        not now one other remove run same session show some test try two update use work
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private struct Votes {
        var count = 0
        var weight = 0
    }

    package static func names(for topics: [String: Int], documents: [String: Document]) -> [Int: String] {
        let sizes = Dictionary(grouping: topics.values, by: { $0 }).mapValues(\.count)
        var totals: [String: Int] = [:]
        var votes: [Int: [String: Votes]] = [:]
        for (id, group) in topics {
            guard let document = documents[id] else { continue }
            for (term, weight) in document.phrases {
                totals[term, default: 0] += 1
                votes[group, default: [:]][term, default: Votes()].count += 1
                votes[group, default: [:]][term, default: Votes()].weight += weight
            }
        }

        var choices: [(group: Int, term: String, score: Double)] = []
        for (group, size) in sizes {
            for (term, vote) in votes[group] ?? [:] {
                // A coincidental pair in a large, mixed cluster is a poor label.
                guard size == 1 || (vote.count >= 2 && vote.count * 5 >= size) else { continue }
                let outside = (totals[term] ?? 0) - vote.count
                let contrast = Double(vote.count) / Double(size) - Double(outside) / Double(max(1, topics.count - size))
                guard contrast > 0 else { continue }
                let score = contrast * Double(vote.weight) / Double(vote.count)
                choices.append((group, term, term.contains(" ") ? 1.25 * score : score))
            }
        }

        // Give a shared name to the strongest match. Resolve ties independently
        // of dictionary iteration, the selected session and the window size.
        choices.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.term != $1.term { return $0.term < $1.term }
            return $0.group < $1.group
        }
        var names: [Int: String] = [:]
        var used: Set<String> = []
        for (group, term, _) in choices where names[group] == nil && used.insert(term.lowercased()).inserted {
            let first = term.prefix(while: { $0 != " " })
            names[group] = first.contains(where: \.isUppercase) ? term : term.prefix(1).uppercased() + term.dropFirst()
        }
        let unknown = sizes.keys.filter { names[$0] == nil }.sorted()
        for (index, group) in unknown.enumerated() {
            names[group] = unknown.count == 1 ? "Other" : "Other \(index + 1)"
        }
        return names
    }
}
