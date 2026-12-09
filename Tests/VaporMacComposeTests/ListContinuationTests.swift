import Foundation
import XCTest
@testable import VaporMacCore

final class ListContinuationTests: XCTestCase {
    private struct ListCase: Decodable {
        var name: String
        /// The text with `|` marking the caret.
        var before: String
        var key: String
        /// The text after the key with `|` marking the caret, or null when the key is not the list's.
        var after: String?
    }

    private func split(_ marked: String) -> (String, Int) {
        let units = Array(marked.utf16)
        let caret = units.firstIndex(of: 0x7C)!
        return (String(decoding: units[..<caret] + units[(caret + 1)...], as: UTF16.self), caret)
    }

    func testListFixtures() throws {
        for item in try fixture("lists", as: [ListCase].self) {
            let (text, caret) = split(item.before)
            let key: ListKey = switch item.key {
            case "return": .return
            case "tab": .tab
            default: .shiftTab
            }
            let edit = ListContinuation.edit(text: text, selection: ComposeTextRange(location: caret), key: key)
            guard let expected = item.after else {
                XCTAssertNil(edit, item.name)
                continue
            }
            guard let edit else {
                XCTFail("\(item.name): no edit")
                continue
            }
            let result = Array(edit.apply(to: text).utf16)
            let marked = String(decoding: result[..<edit.selection.location] + [0x7C] + result[edit.selection.location...],
                                as: UTF16.self)
            XCTAssertEqual(marked, expected, item.name)
        }
    }

    /// Characters a list key may add or remove: markers, numbers, checkboxes, quote markers,
    /// indentation, and the line feed of a new item.
    private static let markup = Set(" \t\n-*+.)>[]xX0123456789".utf16)

    // spec: compose.list.continues (not yet in the pinned spec)
    func testListKeysChangeOnlyMarkup() {
        let lines = ["- one", "- two", "1. first", "2. second", "3) third", "  - nested", "- [ ] box", "- [x] done",
                     "> quoted", "> - in quote", "- ", "1. ", "plain", "", "```", "    - deep", "\t* tab", "10. ten"]
        property("list edits keep the text") { generator in
            var text = ""
            for index in 0..<Int.random(in: 1...8, using: &generator) {
                if index > 0 { text += "\n" }
                text += TextGenerator.element(lines, &generator)
                if Bool.random(using: &generator) { text += TextGenerator.element(TextGenerator.words, &generator) }
            }
            let units = Array(text.utf16)
            let caret = ComposeUnits.boundary(units, atOrBefore: Int.random(in: 0...units.count, using: &generator))
            let key = TextGenerator.element([ListKey.return, .tab, .shiftTab], &generator)
            guard let edit = ListContinuation.edit(text: text, selection: ComposeTextRange(location: caret), key: key) else {
                return nil
            }
            for replacement in edit.replacements {
                let removed = units[min(replacement.range.location, units.count)..<min(replacement.range.end, units.count)]
                if !removed.allSatisfy(Self.markup.contains) {
                    return "\(key) removed \(String(decoding: removed, as: UTF16.self).debugDescription) from \(text.debugDescription)"
                }
                if !replacement.text.utf16.allSatisfy(Self.markup.contains) {
                    return "\(key) inserted \(replacement.text.debugDescription) into \(text.debugDescription)"
                }
            }
            let after = edit.apply(to: text)
            let strip = { (value: String) in value.utf16.filter { !Self.markup.contains($0) } }
            if strip(after) != strip(text) { return "\(key) changed the text of \(text.debugDescription)" }
            if edit.selection.location > after.utf16.count { return "selection past the end" }
            return nil
        }
    }

    func testANonEmptySelectionIsLeftToTheEditor() {
        XCTAssertNil(ListContinuation.edit(text: "- a", selection: ComposeTextRange(location: 2, length: 1), key: .return))
    }
}
