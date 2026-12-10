// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
        for item in try fixture("chips", as: ChipCase.self) {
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
            XCTAssertSameBytes(chip.source, item.source, item.source)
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
        for item in try fixture("references", as: ReferenceCase.self) {
            let parsed = VaporReference.parse(item.text)
            XCTAssertEqual(parsed.map { Reference(kind: $0.kind, id: $0.id, fragment: $0.fragment, host: $0.host) },
                           item.reference, item.text)
            if let parsed {
                XCTAssertSameBytes(parsed.text, item.text, item.text)
                XCTAssertNotNil(VaporReference(kind: parsed.kind, id: parsed.id, fragment: parsed.fragment, host: parsed.host))
            }
        }
    }

    // spec[verify markdown.link.vapor-reference]
    func testPrintThenParseGivesTheSameChip() {
        property("chip print-parse identity") { generator in
            var name = TextGenerator.anyText(&generator, maxPieces: 4)
            if Bool.random(using: &generator) {
                name += TextGenerator.element(["👩\u{200D}💻", "a\u{200D}b", "\u{3164}", "x\u{00AD}y", "\u{202E}", "👍🏽\u{200D}👍"],
                                              &generator)
            }
            let target: ComposerChipTarget
            if Bool.random(using: &generator) {
                let id = String((0..<Int.random(in: 1...12, using: &generator)).map { _ in
                    TextGenerator.element(Array("abcXYZ019._-"), &generator)
                })
                if !ComposerChipTarget.validAttachment(id) {
                    return ComposerChip.make(name: name, target: .attachment(id)) == nil ? nil : "invalid attachment \(id) made"
                }
                target = .attachment(id)
            } else {
                let kind = TextGenerator.element(["trail", "writing", "recording", "library", "post", "a-1"], &generator)
                let id = TextGenerator.element(["tr_01JEK4", "wr_1", "x/y", "é", "😀z", "rec_7", "fix)x", "\u{301}x",
                                                "a\\_b", "a&#x62;", "a`b", ".", "..", "a%2F", "a%2", "%2E%2E", "a%2F..",
                                                "%41", "a%20b"], &generator)
                let fragment = Bool.random(using: &generator)
                    ? TextGenerator.element(["r2.c3", "c1", "e42", "\u{301}y", "a b"], &generator) : nil
                let host = Bool.random(using: &generator)
                    ? TextGenerator.element(["mac-mini", "host.local", "h_1", ".", "-", "h\u{200B}", "Mac-Mini"], &generator) : nil
                guard let reference = VaporReference(kind: kind, id: id, fragment: fragment, host: host) else {
                    let valid = VaporReference.validKind(kind) && VaporReference.validPart(id)
                        && (fragment.map(VaporReference.validPart) ?? true)
                        && (host.map { VaporReference.validHost($0.lowercased()) } ?? true)
                    return valid ? "valid reference \(kind)/\(id) refused" : nil
                }
                if VaporReference.parse(reference.text) != reference { return "reference \(reference.text) did not parse back" }
                if let host, reference.host != host.lowercased() { return "host \(host) not compared without case" }
                target = .reference(reference)
            }
            let image = Bool.random(using: &generator)
            // A name is never altered: one with a line break or a hidden character makes no chip.
            let units = Array(name.utf16)[...]
            let refused = units.indices.contains { index in
                let unit = units[index]
                return unit == 0x0A || unit == 0x0D
                    || (MarkdownInline.isHiddenFormat(UInt32(unit)) && !(unit == 0x200D && MarkdownInline.joinsEmoji(units, at: index)))
            }
            guard let chip = ComposerChip.make(name: name, target: target, image: image) else {
                if image, case .reference = target { return nil }
                return refused ? nil : "could not make a chip for \(name.debugDescription)"
            }
            if refused { return "made a chip for \(name.debugDescription)" }
            if ComposerChip.parse(chip.source) != chip || bytes(ComposerChip.parse(chip.source)?.source ?? "") != bytes(chip.source) { return "\(chip.source.debugDescription) did not parse back" }
            if bytes(chip.name) != bytes(name) { return "name \(chip.name.debugDescription) != \(name.debugDescription)" }
            if !followsSameTarget(chip.source, chip) { return "\(chip.source.debugDescription) reads differently" }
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
            if let chip = ComposerChip.parse(text), bytes(chip.source) != bytes(text) { return "parsed chip prints differently" }
            if let reference = VaporReference.parse(text), bytes(reference.text) != bytes(text) {
                return "parsed reference prints differently"
            }
            return nil
        }
    }

    // spec[verify markdown.link.vapor-reference]
    /// For every string, either it is not a chip, or the chip's name and target are what a
    /// CommonMark reader shows and follows.
    func testAChipReadsAsCommonMarkReadsIt() {
        let pieces = [")", "(", "\\", "\\_", "\\)", "&#x62;", "&amp;", "&", "\u{301}", "\u{200B}", "\u{202E}", "`",
                      " ", "<", ">", "\"t\"", "[", "]", "\\]", "%", "%2F", "#", "@", "/", ".", "..", "x", "é"]
        property("chip reads as CommonMark reads it") { generator in
            var units = Array(TextGenerator.element(TextGenerator.chips, &generator).unicodeScalars)
            for _ in 0..<Int.random(in: 0...3, using: &generator) {
                let at = Int.random(in: 0...units.count, using: &generator)
                units.insert(contentsOf: TextGenerator.element(pieces, &generator).unicodeScalars, at: at)
            }
            var source = ""
            source.unicodeScalars.append(contentsOf: units)
            for candidate in [source, TextGenerator.element(["mission/fix)x", "[F](vapor://mission/fix)x)"], &generator)] {
                guard let chip = ComposerChip.parse(candidate) else { continue }
                if !followsSameTarget(candidate, chip) { return "\(candidate.debugDescription) reads differently" }
            }
            for placed in ComposerDocument.project(source).chips where !followsSameTarget(placed.chip.source, placed.chip) {
                return "\(placed.chip.source.debugDescription) in \(source.debugDescription) reads differently"
            }
            return nil
        }
    }

    func testTheReviewedChipsAreText() {
        XCTAssertNil(ComposerChip.make(name: "Fix", target: .attachment("fix)x")))
        XCTAssertNil(VaporReference(kind: "mission", id: "fix)x"))
        XCTAssertNil(VaporReference(kind: "trail", id: "\u{301}x"))
        XCTAssertNil(VaporReference(kind: "trail", id: "x", fragment: "\u{301}y"))
        XCTAssertNil(VaporReference(kind: "trail", id: "tr_a\\_b"))
        XCTAssertNil(VaporReference(kind: "trail", id: "tr_a&#x62;"))
        XCTAssertNil(VaporReference(kind: "trail", id: "x", host: ".."))
        XCTAssertNil(VaporReference(kind: "0", id: "x"))
        XCTAssertNil(ComposerChip.make(name: "Fix \u{202E}fdp.exe", target: .attachment("a1")))
        XCTAssertNil(ComposerChip.make(name: "a\nb", target: .attachment("a1")))
        XCTAssertSameBytes(ComposerChip.make(name: "👩\u{200D}💻 notes", target: .attachment("a1"))?.name ?? "", "👩\u{200D}💻 notes")
        XCTAssertNil(VaporReference(kind: "trail", id: "%2E%2E"))
        XCTAssertNil(VaporReference(kind: "trail", id: "a%2F.."))
        XCTAssertNil(ComposerChip.make(name: "x", target: .attachment("%2E%2E")))
        XCTAssertEqual(VaporReference(kind: "trail", id: "x", host: "Mac.Local")?.text, "trail/x@mac.local")
        XCTAssertNil(VaporReference.parse("trail/x@Mac"))
        let projection = ComposerDocument.project("[Fix the build](vapor://mission/fix)x)")
        XCTAssertSameBytes(projection.editingText, "\u{FFFC}x)")
        XCTAssertEqual(projection.chips.first?.chip.target.destination, "vapor://mission/fix")
    }

    /// `&name;`, `&#digits;`, or `&#xhex;`: what CommonMark decodes.
    private func isCharacterReference(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        var rest = scalars.dropFirst()
        guard let first = rest.first else { return false }
        let isDigit = { (s: Unicode.Scalar) in ("0"..."9").contains(s) }
        let isHex = { (s: Unicode.Scalar) in isDigit(s) || ("a"..."f").contains(s) || ("A"..."F").contains(s) }
        let isAlnum = { (s: Unicode.Scalar) in s.isASCII && s.properties.isAlphabetic || isDigit(s) }
        var test = isAlnum
        if first == "#" {
            rest = rest.dropFirst()
            test = isDigit
            if rest.first == "x" || rest.first == "X" { rest = rest.dropFirst(); test = isHex }
        } else if !(first.isASCII && first.properties.isAlphabetic) {
            return false
        }
        let body = rest.prefix { test($0) }
        return !body.isEmpty && rest.dropFirst(body.count).first == ";"
    }

    /// Reads `source` as a CommonMark inline link with no title: the link text up to its
    /// matching bracket, then the destination up to an unbalanced `)`, with backslash escapes
    /// and character references decoded. True when that reading is exactly the chip's.
    private func followsSameTarget(_ source: String, _ chip: ComposerChip) -> Bool {
        let scalars = Array(source.unicodeScalars)
        var index = chip.isImage ? 2 : 1
        var depth = 0
        var label: [Unicode.Scalar] = []
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\", index + 1 < scalars.count, scalars[index + 1].isASCII,
               scalars[index + 1].properties.generalCategory.isPunctuationOrSymbol {
                label.append(scalars[index + 1])
                index += 2
                continue
            }
            if scalar == "[" { depth += 1 }
            if scalar == "]" { if depth == 0 { break }; depth -= 1 }
            if scalar == "&", isCharacterReference(scalars[index...]) { return false } // a reader would decode it
            label.append(scalar)
            index += 1
        }
        guard index + 1 < scalars.count, scalars[index + 1] == "(" else { return false }
        index += 2
        var destination: [Unicode.Scalar] = []
        var parens = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\", index + 1 < scalars.count, scalars[index + 1].isASCII,
               scalars[index + 1].properties.generalCategory.isPunctuationOrSymbol {
                destination.append(scalars[index + 1])
                index += 2
                continue
            }
            if scalar == "&", isCharacterReference(scalars[index...]) { return false }
            if scalar == "(" { parens += 1 }
            if scalar == ")" { if parens == 0 { break }; parens -= 1 }
            if scalar.properties.isWhitespace || scalar.value < 0x20 { return false }
            destination.append(scalar)
            index += 1
        }
        guard index == scalars.count - 1 else { return false }
        var name = ""
        name.unicodeScalars.append(contentsOf: label)
        var target = ""
        target.unicodeScalars.append(contentsOf: destination)
        // A zero-width joiner reads the same everywhere; the chip rule allows it only inside emoji.
        let hidden = name.unicodeScalars.contains { MarkdownInline.isHiddenFormat($0.value) && $0.value != 0x200D }
        return !hidden && bytes(name) == bytes(chip.name) && bytes(target) == bytes(chip.target.destination)
    }
}

private extension Unicode.GeneralCategory {
    var isPunctuationOrSymbol: Bool {
        switch self {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol: true
        default: false
        }
    }
}
