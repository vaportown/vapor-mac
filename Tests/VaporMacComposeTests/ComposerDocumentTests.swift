import Foundation
import XCTest
@testable import VaporMacCore

final class ComposerDocumentTests: XCTestCase {
    private struct ProjectionCase: Decodable {
        var name: String
        var body: String
        var editingText: String
        var chips: [String]
    }

    func testProjectionFixtures() throws {
        for item in try fixture("projection", as: [ProjectionCase].self) {
            let projection = ComposerDocument.project(item.body)
            XCTAssertEqual(projection.editingText, item.editingText, item.name)
            XCTAssertEqual(projection.chips.map(\.chip.source), item.chips, item.name)
            XCTAssertEqual(ComposerDocument.serialize(projection), item.body, item.name)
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
                if document.body != expected {
                    return "body \(document.body.debugDescription) != model \(expected.debugDescription)"
                }
                if ComposerDocument.serialize(document.projection) != document.body { return "round trip broke after an edit" }
            }
            return nil
        }
    }

    func testArbitraryEditsKeepTheProjectionInStepWithTheBody() {
        property("arbitrary edits") { generator in
            var document = ComposerDocument(body: TextGenerator.anyText(&generator, maxPieces: 20))
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                let count = document.projection.editingText.utf16.count
                let start = Int.random(in: -2...(count + 2), using: &generator)
                let length = Int.random(in: 0...6, using: &generator)
                let text = TextGenerator.anyText(&generator, maxPieces: 3)
                var naive = Array(document.projection.editingText.utf16)
                let result = document.apply(ComposerEdit(range: ComposeTextRange(location: start, length: length), text: text))
                naive.replaceSubrange(result.applied.location..<result.applied.end, with: Array(text.utf16))
                let edited = String(decoding: naive, as: UTF16.self)
                let followed = result.followUp.map { ComposeReplacement.apply([$0], to: edited) } ?? edited
                if followed != document.projection.editingText { return "the follow-up does not bring the editor in step" }
                if ComposerDocument.project(document.body) != document.projection { return "projection is stale" }
                if ComposerDocument.serialize(document.projection) != document.body { return "round trip broke" }
            }
            return nil
        }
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
        XCTAssertEqual(result.applied, ComposeTextRange(location: 1, length: 0))
        XCTAssertEqual(document.body, "ax😀b")
    }

    func testProjectingAndSavingALargeBodyWithManyChipsIsQuick() {
        var body = ""
        for index in 0..<200 {
            body += String(repeating: "Some words of a long prompt, with **markup** and `code`. ", count: 90)
            body += "[file \(index).pdf](att:a\(index))\n"
        }
        XCTAssertGreaterThan(body.utf8.count, 1_000_000)
        let start = Date()
        let projection = ComposerDocument.project(body)
        let saved = ComposerDocument.serialize(projection)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(projection.chips.count, 200)
        XCTAssertEqual(saved, body)
        print("compose: project and serialize of a 1 MiB body with 200 chips: \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 10, "project and serialize of a 1 MiB body took \(elapsed) s")
    }
}
