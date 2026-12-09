import Foundation
import XCTest
@testable import VaporMacCore

final class ComposerChipTests: XCTestCase {
    private struct ChipCase: Decodable {
        var source: String
        /// Null when the source is not a chip and stays text.
        var chip: Expected?

        struct Expected: Decodable {
            var kind: String
            var name: String
            var attachment: String?
            var reference: Reference?
        }
    }

    private struct Reference: Decodable, Equatable {
        var kind: String
        var id: String
        var fragment: String?
        var host: String?
    }

    private struct ReferenceCase: Decodable {
        var text: String
        var reference: Reference?
    }

    func testChipFixtures() throws {
        for item in try fixture("chips", as: [ChipCase].self) {
            let chip = ComposerChip.parse(item.source)
            guard let expected = item.chip else {
                XCTAssertNil(chip, item.source)
                XCTAssertFalse(ComposerDocument.project(item.source).chips.contains { $0.chip.source == item.source }, item.source)
                continue
            }
            guard let chip else {
                XCTFail("\(item.source) is a chip")
                continue
            }
            XCTAssertEqual(chip.kind.rawValue, expected.kind, item.source)
            XCTAssertEqual(chip.name, expected.name, item.source)
            XCTAssertEqual(chip.source, item.source, item.source)
            switch chip.target {
            case .attachment(let id):
                XCTAssertEqual(id, expected.attachment, item.source)
            case .reference(let reference):
                XCTAssertEqual(Reference(kind: reference.kind, id: reference.id, fragment: reference.fragment,
                                         host: reference.host), expected.reference, item.source)
            }
            XCTAssertEqual(ComposerDocument.project(item.source).editingText, "\u{FFFC}", item.source)
        }
    }

    func testReferenceFixtures() throws {
        for item in try fixture("references", as: [ReferenceCase].self) {
            let parsed = ComposeReference.parse(item.text)
            XCTAssertEqual(parsed.map { Reference(kind: $0.kind, id: $0.id, fragment: $0.fragment, host: $0.host) },
                           item.reference, item.text)
            if let parsed { XCTAssertEqual(parsed.text, item.text, item.text) }
        }
    }

    // spec[verify markdown.link.vapor-reference]
    func testPrintThenParseGivesTheSameChip() {
        property("chip print-parse identity") { generator in
            let name = TextGenerator.anyText(&generator, maxPieces: 4)
            let target: ComposerChipTarget
            if Bool.random(using: &generator) {
                let id = String((0..<Int.random(in: 1...12, using: &generator)).map { _ in
                    TextGenerator.element(Array("abcXYZ019._-"), &generator)
                })
                target = .attachment(id)
            } else {
                let kind = TextGenerator.element(["trail", "writing", "recording", "library", "post", "a-1"], &generator)
                let id = TextGenerator.element(["tr_01JEK4", "wr_1", "x/y", "é", "😀z", "rec_7"], &generator)
                let fragment = Bool.random(using: &generator) ? TextGenerator.element(["r2.c3", "c1", "e42"], &generator) : nil
                let host = Bool.random(using: &generator) ? TextGenerator.element(["mac-mini", "host.local", "h_1"], &generator) : nil
                guard let reference = ComposeReference(kind: kind, id: id, fragment: fragment, host: host) else {
                    return "valid reference refused"
                }
                if ComposeReference.parse(reference.text) != reference { return "reference \(reference.text) did not parse back" }
                target = .reference(reference)
            }
            let image = Bool.random(using: &generator)
            guard let chip = ComposerChip.make(name: name, target: target, image: image) else {
                if image, case .reference = target { return nil }
                return "could not make a chip for \(name.debugDescription)"
            }
            if ComposerChip.parse(chip.source) != chip { return "\(chip.source.debugDescription) did not parse back" }
            let expectedName = name.replacingOccurrences(of: "\r\n", with: "  ")
                .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            if chip.name != expectedName { return "name \(chip.name.debugDescription) != \(expectedName.debugDescription)" }
            // In a body, the chip projects to one placeholder and back.
            let body = "before " + chip.source + " after"
            let projection = ComposerDocument.project(body)
            if projection.chips.map(\.chip) != [chip] { return "\(body.debugDescription) did not project one chip" }
            return nil
        }
    }

    func testParsingIsTotalOnAnyText() {
        property("parse is total") { generator in
            let text = TextGenerator.anyText(&generator, maxPieces: 8)
            if let chip = ComposerChip.parse(text), chip.source != text { return "parsed chip prints differently" }
            if let reference = ComposeReference.parse(text), reference.text != text { return "parsed reference prints differently" }
            return nil
        }
    }
}
