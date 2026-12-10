// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class ComposerDocumentTests: XCTestCase {
    private struct ProjectionCase: Decodable {
        var name: String
        var body: String?
        /// The body as UTF-8 bytes in hex, for bodies a JSON string cannot hold.
        var bodyHex: String?
        var refused: Bool?
        var editingText: String?
        var chips: [String]?
    }

    private static func hex(_ text: String) -> [UInt8] {
        let digits = Array(text.utf8)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(decoding: digits[$0..<($0 + 2)], as: UTF8.self), radix: 16)! }
    }

    func testProjectionFixtures() throws {
        for item in try fixture("projection", as: ProjectionCase.self) {
            let stored = item.bodyHex.map(Self.hex) ?? Array((item.body ?? "").utf8)
            guard let document = ComposerDocument(storedUTF8: stored) else {
                XCTAssertEqual(item.refused, true, item.name)
                continue
            }
            XCTAssertNotEqual(item.refused, true, item.name)
            let projection = document.projection
            XCTAssertSameBytes(projection.editingText, item.editingText ?? "", item.name)
            XCTAssertEqual(projection.chips.map { bytes($0.chip.source) }, (item.chips ?? []).map(bytes), item.name)
            XCTAssertEqual(bytes(ComposerDocument.serialize(projection)), stored, item.name)
            XCTAssertEqual(document.storedUTF8, stored, item.name)
        }
    }

    // spec: compose.editor.round-trip (not yet in the pinned spec)
    func testLoadProjectSaveIsByteForByteForAnyBody() {
        property("round trip") { generator in
            let body = TextGenerator.anyText(&generator)
            let bytes = Array(body.utf8)
            guard let document = ComposerDocument(storedUTF8: bytes) else { return "a UTF-8 body did not load" }
            let projection = document.projection
            let saved = ComposerDocument.serialize(projection)
            if Array(saved.utf8) != bytes { return "body \(body.debugDescription) came back as \(saved.debugDescription)" }
            if document.storedUTF8 != bytes { return "stored bytes changed" }
            let chipCount = projection.editingText.utf16.filter { $0 == 0xFFFC }.count
            if projection.chips.count > chipCount { return "more chips than placeholders" }
            for placed in projection.chips where Array(projection.editingText.utf16)[placed.offset] != 0xFFFC {
                return "chip at \(placed.offset) is not on a placeholder"
            }
            return nil
        }
    }

    func testRefusesBytesThatAreNotUTF8RatherThanReplacingThem() {
        XCTAssertNil(ComposerDocument(storedUTF8: [0x61, 0xFF, 0x62]))
        XCTAssertNil(ComposerDocument(storedUTF8: [0xED, 0xA0, 0x80]), "an encoded surrogate is not UTF-8")
        XCTAssertEqual(ComposerDocument(storedUTF8: Array("a\r\nb".utf8))?.storedUTF8, Array("a\r\nb".utf8))
    }

    /// Edits through the editing text change the body exactly as the same edits change the
    /// Markdown with each chip as one unit.
    func testEditsThroughTheEditorMatchEditsOfTheMarkdownWithChipsAsUnits() {
        property("edits with chips as units") { generator in
            var document = ComposerDocument(body: TextGenerator.plainWithChips(&generator))
            // The model: the body as units, each a UTF-16 code unit of text or one whole chip.
            var model: [[UInt16]] = []
            var copied = 0
            let editing = Array(document.projection.editingText.utf16)
            for placed in document.projection.chips {
                model += editing[copied..<placed.offset].map { [$0] }
                model.append(Array(placed.chip.source.utf16))
                copied = placed.offset + 1
            }
            model += editing[copied...].map { [$0] }
            for _ in 0..<Int.random(in: 1...8, using: &generator) {
                let units = Array(document.projection.editingText.utf16)
                var start = Int.random(in: 0...units.count, using: &generator)
                var end = min(units.count, start + Int.random(in: 0...4, using: &generator))
                start = ComposeUnits.boundary(units, atOrBefore: start)
                end = max(start, ComposeUnits.boundary(units, atOrAfter: end))
                var pieces: [ComposerPiece] = []
                var inserted: [[UInt16]] = []
                if Bool.random(using: &generator) {
                    let text = TextGenerator.safeInsert(&generator)
                    if !text.isEmpty { pieces.append(.text(text)) }
                    inserted += text.utf16.map { [$0] }
                } else {
                    let chip = ComposerChip.parse(TextGenerator.element(TextGenerator.chips, &generator))!
                    pieces.append(.chip(chip))
                    inserted.append(Array(chip.source.utf16))
                }
                let result = document.apply(ComposerEdit(range: ComposeTextRange(location: start, length: end - start),
                                                         replacement: pieces))
                model.replaceSubrange(start..<end, with: inserted)
                if result.followUp != nil { return "an edit of plain text changed the projection: \(String(describing: result.followUp))" }
                let expected = String(decoding: model.joined(), as: UTF16.self)
                if bytes(document.body) != bytes(expected) {
                    return "body \(document.body.debugDescription) != model \(expected.debugDescription)"
                }
                if bytes(ComposerDocument.serialize(document.projection)) != bytes(document.body) {
                    return "round trip broke after an edit"
                }
            }
            return nil
        }
    }

    /// Any edit the editor makes, at any UTF-16 range (cutting a character or not), applied by
    /// the editor as it asked and then followed by the follow-up, leaves the editor's text
    /// equal to the document's projection.
    func testArbitraryEditsKeepTheProjectionInStepWithTheBody() {
        property("arbitrary edits") { generator in
            var document = ComposerDocument(body: TextGenerator.anyText(&generator, maxPieces: 20))
            var editor = Array(document.projection.editingText.utf16)
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                let count = editor.count
                let start = Int.random(in: -2...(count + 2), using: &generator)
                let length = Int.random(in: 0...6, using: &generator)
                var text = TextGenerator.anyText(&generator, maxPieces: 3)
                if Int.random(in: 0..<4, using: &generator) == 0 { text = "" }
                let result = document.apply(ComposerEdit(range: ComposeTextRange(location: start, length: length), text: text))
                // The editor makes the edit as it asked, clamped to its text.
                let asked = ComposeTextRange(location: start, length: length)
                let low = min(asked.location, count)
                editor.replaceSubrange(low..<min(asked.end, count), with: Array(text.utf16))
                if let followUp = result.followUp {
                    editor.replaceSubrange(followUp.range.location..<followUp.range.end, with: Array(followUp.text.utf16))
                }
                let projection = document.projection
                if editor != Array(projection.editingText.utf16) {
                    return "the follow-up does not bring the editor in step: edit \(start) \(length) \(text.debugDescription), "
                        + "\(result), editor \(String(decoding: editor, as: UTF16.self).debugDescription), "
                        + "projection \(projection.editingText.debugDescription)"
                }
                if ComposerDocument.project(document.body) != projection { return "projection is stale" }
                // The kept lines and their states equal a rebuild from scratch.
                if document != ComposerDocument(body: document.body) {
                    return "kept state differs from a rebuild of \(document.body.debugDescription)"
                }
                if bytes(ComposerDocument.serialize(projection)) != bytes(document.body) { return "round trip broke" }
            }
            return nil
        }
    }

    /// Replacing the low half of a pair after a lone CR with a LF joins the CR and the LF.
    func testASplitPairAfterALoneCarriageReturnKeepsTheSameLinesAsARebuild() {
        var document = ComposerDocument(body: "# _1. ```\r😀")
        document.apply(ComposerEdit(range: ComposeTextRange(location: 11, length: 1), text: "\n"))
        XCTAssertSameBytes(document.body, "# _1. ```\r\n")
        XCTAssertEqual(document, ComposerDocument(body: document.body))
    }

    /// Batches of edits at any UTF-16 ranges keep the same state as a rebuild.
    func testBatchesKeepTheSameStateAsARebuild() {
        property("batches against a rebuild") { generator in
            var document = ComposerDocument(body: TextGenerator.anyText(&generator, maxPieces: 30))
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                let count = document.projection.editingText.utf16.count
                let edits = (0..<Int.random(in: 1...4, using: &generator)).map { _ in
                    ComposerEdit(range: ComposeTextRange(location: Int.random(in: 0...count, using: &generator),
                                                         length: Int.random(in: 0...3, using: &generator)),
                                 text: TextGenerator.element(["", "\n", "\r", "\r\n", "a", "```", "- ", "😀", "\u{301}"], &generator))
                }
                document.apply(edits)
                if document != ComposerDocument(body: document.body) {
                    return "kept state differs from a rebuild of \(document.body.debugDescription)"
                }
            }
            return nil
        }
    }

    func testDeletingHalfOfASurrogatePairKeepsTheEditorInStep() {
        var document = ComposerDocument(body: "a😀b")
        let result = document.apply(ComposerEdit(range: ComposeTextRange(location: 2, length: 1), text: ""))
        XCTAssertSameBytes(document.body, "ab")
        XCTAssertEqual(result.applied, [ComposeTextRange(location: 1, length: 2)])
        var editor = Array("a😀b".utf16)
        editor.removeSubrange(2..<3)
        let followUp = try? XCTUnwrap(result.followUp)
        editor.replaceSubrange(followUp!.range.location..<followUp!.range.end, with: Array(followUp!.text.utf16))
        XCTAssertEqual(editor, Array("ab".utf16))
    }

    func testLineEndingsAreKeptByteForByteAndEndLines() {
        let body = "```\r\n[a](att:a1)\r\n```\r\n[b](att:a2)\rtail\r"
        var document = ComposerDocument(body: body)
        XCTAssertSameBytes(document.projection.editingText, "```\r\n[a](att:a1)\r\n```\r\n\u{FFFC}\rtail\r")
        // Removing the LF of the fence's closing line leaves a lone CR, which still ends the line.
        let lf = "```\r\n[a](att:a1)\r\n```\r".utf16.count
        let result = document.apply(ComposerEdit(range: ComposeTextRange(location: lf, length: 1), text: ""))
        XCTAssertNil(result.followUp)
        XCTAssertSameBytes(document.body, "```\r\n[a](att:a1)\r\n```\r[b](att:a2)\rtail\r")
        // Typing a LF after a lone CR makes one CRLF line ending.
        let insert = "```\r\n[a](att:a1)\r\n```\r".utf16.count
        document.apply(ComposerEdit(range: ComposeTextRange(location: insert), text: "\n"))
        XCTAssertSameBytes(document.body, body)
        XCTAssertEqual(document, ComposerDocument(body: body))
    }

    func testAFollowUpWaitsForAnInputMethodComposition() {
        var document = ComposerDocument(body: "see [report.pdf](att:a2")
        let result = document.apply(ComposerEdit(range: ComposeTextRange(location: 23), text: ")"), hasMarkedText: true)
        XCTAssertNotNil(result.followUp)
        XCTAssertEqual(result.followUpTiming, .afterComposition)
        var plain = ComposerDocument(body: "abc")
        XCTAssertEqual(plain.apply(ComposerEdit(range: ComposeTextRange(location: 1), text: "x"), hasMarkedText: true).followUpTiming, .run)
    }

    func testTypingTheLastCharacterOfALinkMakesAChipThroughTheFollowUp() {
        var document = ComposerDocument(body: "see [report.pdf](att:a2")
        let result = document.apply(ComposerEdit(range: ComposeTextRange(location: 23), text: ")"))
        XCTAssertEqual(document.body, "see [report.pdf](att:a2)")
        XCTAssertEqual(document.projection.editingText, "see \u{FFFC}")
        XCTAssertEqual(result.followUp, ComposeReplacement(range: ComposeTextRange(location: 4, length: 20), text: "\u{FFFC}"))
    }

    func testDeletingAChipRemovesItsWholeLink() {
        var document = ComposerDocument(body: "a ![Pasted image](att:a1) b")
        XCTAssertEqual(document.projection.editingText, "a \u{FFFC} b")
        document.apply(ComposerEdit(range: ComposeTextRange(location: 2, length: 1), text: ""))
        XCTAssertEqual(document.body, "a  b")
    }

    func testOpeningAFenceTurnsTheChipsAfterItIntoText() {
        var document = ComposerDocument(body: "x\n[a](att:a1)")
        let result = document.apply(ComposerEdit(range: ComposeTextRange(location: 0, length: 1), text: "```"))
        XCTAssertEqual(document.body, "```\n[a](att:a1)")
        XCTAssertEqual(document.projection.editingText, "```\n[a](att:a1)")
        XCTAssertEqual(result.followUp?.text, "[a](att:a1)")
    }

    func testAnEditInsideASurrogatePairIsWidenedToTheWholeScalar() {
        var document = ComposerDocument(body: "a😀b")
        let result = document.apply(ComposerEdit(range: ComposeTextRange(location: 2, length: 0), text: "x"))
        XCTAssertEqual(result.applied, [ComposeTextRange(location: 1, length: 0)])
        XCTAssertEqual(document.body, "ax😀b")
    }

}
