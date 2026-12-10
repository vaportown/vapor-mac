// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class ListContinuationTests: XCTestCase {
    private struct ListCase: Decodable {
        var name: String
        var text: String
        /// UTF-8 byte offset of the caret in `text`.
        var caret: Int
        var key: String
        /// The text after the key, or null when the key is not the list's.
        var after: String?
        /// UTF-8 byte offset of the caret in `after`.
        var caretAfter: Int?
    }

    private static func key(_ name: String) -> ListKey {
        switch name {
        case "return": .return
        case "tab": .tab
        default: .shiftTab
        }
    }

    func testListFixtures() throws {
        for item in try fixture("lists", as: ListCase.self) {
            let caret = utf16Offset(item.text, utf8: item.caret)
            let edit = ListContinuation.edit(text: item.text, selection: ComposeTextRange(location: caret),
                                             key: Self.key(item.key))
            guard let expected = item.after, let expectedCaret = item.caretAfter else {
                XCTAssertNil(edit, item.name)
                continue
            }
            guard let edit else {
                XCTFail("\(item.name): no edit")
                continue
            }
            let after = edit.apply(to: item.text)
            XCTAssertSameBytes(after, expected, item.name)
            XCTAssertEqual(utf8Offset(after, utf16: edit.selection.location), expectedCaret, item.name)
            // The same key on a document applies as one batch and gives the same body.
            var document = ComposerDocument(body: item.text)
            let fromDocument = ListContinuation.edit(document: document, selection: ComposeTextRange(location: caret),
                                                     key: Self.key(item.key))
            XCTAssertEqual(fromDocument, edit, item.name)
            let result = document.apply(edit)
            XCTAssertNil(result.followUp, item.name)
            XCTAssertSameBytes(document.body, expected, item.name)
        }
    }

    /// The UTF-16 offsets of `text` that are list markup: an item's quote markers, indentation,
    /// marker, spacing, and checkbox; a quote line's markers; and the blank rest of an empty
    /// item or quote line. Text that only looks like a marker is not markup.
    private static func markup(_ text: String) -> Set<Int> {
        var result = Set<Int>()
        let units = Array(text.utf16)
        let styles = MarkdownLineStyler.style(text: text)
        for (line, style) in zip(ComposeUnits.lines(units), styles) {
            let content = units[line.content]
            let prefix = MarkdownLinePrefix.parse(content)
            let start = line.content.lowerBound
            let isItem = [.bulletItem, .orderedItem, .checkboxItem].contains(style.block)
            let end = isItem ? prefix.contentStart : (style.quoteDepth > 0 ? prefix.quoteEnd : 0)
            for offset in 0..<end { result.insert(start + offset) }
            if isItem || style.quoteDepth > 0, content[(start + end)...].allSatisfy(ComposeUnits.isWhitespace) {
                for offset in (start + end)..<line.content.upperBound { result.insert(offset) }
            }
        }
        return result
    }

    /// Characters a list key may insert: markers, numbers, checkboxes, quote markers,
    /// indentation, and a new line's ending.
    private static let inserted = Set(" \t\r\n-*+.)>[]0123456789".utf16)

    // spec: compose.list.continues (not yet in the pinned spec)
    func testListKeysChangeOnlyMarkup() {
        let lines = ["- one", "- two", "1. first", "2. second", "3) third", "  - nested", "- [ ] box", "- [x] done",
                     "> quoted", "> - in quote", "- ", "1. ", "plain", "", "```", "    - deep", "\t* tab", "10. ten",
                     "I was born in", "1984.", "Title", "-", "  - ", "    - ", "x"]
        let endings = ["\n", "\n", "\r\n", "\r"]
        property("list edits keep the text") { generator in
            var text = ""
            for index in 0..<Int.random(in: 1...8, using: &generator) {
                if index > 0 { text += TextGenerator.element(endings, &generator) }
                text += TextGenerator.element(lines, &generator)
                if Bool.random(using: &generator) { text += TextGenerator.element(TextGenerator.words, &generator) }
            }
            let units = Array(text.utf16)
            let caret = ComposeUnits.boundary(units, atOrBefore: Int.random(in: 0...units.count, using: &generator))
            let key = TextGenerator.element([ListKey.return, .tab, .shiftTab], &generator)
            guard let edit = ListContinuation.edit(text: text, selection: ComposeTextRange(location: caret), key: key) else {
                return nil
            }
            let markup = Self.markup(text)
            for replacement in edit.replacements {
                let range = replacement.range.location..<replacement.range.end
                if range.upperBound > units.count { return "\(key) edit past the end of \(text.debugDescription)" }
                // A renumbered item may replace its own number's digits.
                if let offset = range.first(where: { !markup.contains($0) }) {
                    return "\(key) removed offset \(offset) of \(text.debugDescription)"
                }
                if !replacement.text.utf16.allSatisfy(Self.inserted.contains) {
                    return "\(key) inserted \(replacement.text.debugDescription) into \(text.debugDescription)"
                }
            }
            let after = edit.apply(to: text)
            if edit.selection.location > after.utf16.count { return "selection past the end" }
            // The characters that are not markup come through in order, CR included.
            let kept = units.indices.filter { !markup.contains($0) }.map { units[$0] }
            var afterUnits = Array(after.utf16)[...]
            for unit in kept {
                guard let found = afterUnits.firstIndex(of: unit) else {
                    return "\(key) lost \(String(decoding: [unit], as: UTF16.self).debugDescription) of \(text.debugDescription)"
                }
                afterUnits = afterUnits[(found + 1)...]
            }
            let crs = { (value: String) in value.utf16.filter { $0 == ComposeUnits.carriageReturn }.count }
            if crs(after) < crs(text) { return "\(key) removed a carriage return from \(text.debugDescription)" }
            return nil
        }
    }

    func testReturnNeverDeletesTextThatOnlyLooksLikeAMarker() {
        for text in ["I was born in\n1984.", "Title\n-", "Title\r\n-", "1. a\n\n1984."] {
            let caret = text.utf16.count
            XCTAssertNil(ListContinuation.edit(text: text, selection: ComposeTextRange(location: caret), key: .return), text)
        }
    }

    func testANonEmptySelectionIsLeftToTheEditor() {
        XCTAssertNil(ListContinuation.edit(text: "- a", selection: ComposeTextRange(location: 2, length: 1), key: .return))
    }

    /// Return in a long numbered list renumbers every item after it in one batch.
    func testRenumberingALongListIsOneBatch() {
        let count = 3_000
        let text = (1...count).map { "\($0). item" }.joined(separator: "\n")
        var document = ComposerDocument(body: text)
        let started = DispatchTime.now().uptimeNanoseconds
        guard let edit = ListContinuation.edit(document: document, selection: ComposeTextRange(location: 7), key: .return) else {
            return XCTFail("no edit")
        }
        XCTAssertEqual(edit.replacements.count, count)
        document.apply(edit)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        print("compose: return in a \(count)-item list, edit and apply: \(String(format: "%.1f", elapsed)) ms")
        XCTAssertSameBytes(document.body, edit.apply(to: text))
        XCTAssertTrue(document.body.hasSuffix("\n\(count + 1). item"))
        XCTAssertLessThan(elapsed, 1_000)
    }
}
