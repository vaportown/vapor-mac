// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class WordCountTests: XCTestCase {
    private struct CountCase: Decodable {
        var body: String
        var words: Int
        var note: String?
    }

    // spec: writing.words (not yet in the pinned spec)
    func testWordCountFixtures() throws {
        let cases = try fixture("word-count", as: CountCase.self)
        XCTAssertGreaterThanOrEqual(cases.count, 60)
        for item in cases {
            XCTAssertEqual(WordCount.count(item.body), item.words, "\(item.body.debugDescription) \(item.note ?? "")")
        }
    }

    func testTheEditingTextCountsAsItsBody() {
        property("editing text and body agree") { generator in
            let body = TextGenerator.plainWithChips(&generator)
            let projection = ComposerDocument.project(body)
            let (a, b) = (WordCount.count(body), WordCount.count(projection.editingText))
            let decomposed = WordCount.count(body.decomposedStringWithCanonicalMapping)
            if decomposed != a { return "decomposed text counts \(decomposed), composed \(a): \(body.debugDescription)" }
            return a == b ? nil : "body counts \(a), editing text counts \(b): \(body.debugDescription)"
        }
    }

    /// Lines that are whole blocks: joined at a line break, their counts add.
    func testCountsAddOverTextJoinedAtWordBoundaries() {
        let blocks = ["Fix the release hash", "- compare the two zips", "1. check [release.yml](att:a2)",
                      "```swift\nlet x = 1\n```", "# Heading words", "> quoted text here", "日本語のテキスト",
                      "naïve café can't 3.14", "", "![Pasted image](att:a1)", "see [the docs](https://example.com/a)",
                      "`inline code` and **strong**", "ไทยภาษา และ", "a_b c-d e.g.", "한국어 문장", "foo\u{200B}bar", "1984. a year", "- [x] done", "😀 👩‍💻 🇫🇷"]
        property("additive") { generator in
            var a: [String] = []
            var b: [String] = []
            for _ in 0..<Int.random(in: 0...5, using: &generator) { a.append(TextGenerator.element(blocks, &generator)) }
            for _ in 0..<Int.random(in: 0...5, using: &generator) { b.append(TextGenerator.element(blocks, &generator)) }
            let left = a.joined(separator: "\n")
            let right = b.joined(separator: "\n")
            let joined = left + "\n\n" + right
            let sum = WordCount.count(left) + WordCount.count(right)
            if WordCount.count(joined) != sum { return "\(joined.debugDescription) counts \(WordCount.count(joined)), parts \(sum)" }
            // Inline text joined by a space adds too.
            let words = (0..<Int.random(in: 0...6, using: &generator)).map { _ in TextGenerator.element(TextGenerator.words, &generator) }
            let more = (0..<Int.random(in: 0...6, using: &generator)).map { _ in TextGenerator.element(TextGenerator.words, &generator) }
            let x = words.joined(separator: " ")
            let y = more.joined(separator: " ")
            if WordCount.count(x + " " + y) != WordCount.count(x) + WordCount.count(y) {
                return "\((x + " " + y).debugDescription) is not additive"
            }
            return nil
        }
    }
}
