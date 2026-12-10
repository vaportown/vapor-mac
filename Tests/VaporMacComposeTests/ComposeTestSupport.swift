// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// A small seeded generator (SplitMix64), so a failing case can be replayed from its seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The number of cases each property runs.
let propertyCases = 200

/// The first seed of this run's properties: fresh each run, or `COMPOSE_SEED` to replay one.
/// The seed is printed once, so any run, passing or failing, can be repeated exactly.
let propertyBaseSeed: UInt64 = {
    let seed = ProcessInfo.processInfo.environment["COMPOSE_SEED"].flatMap { UInt64($0) }
        ?? UInt64.random(in: 0...UInt64.max)
    print("compose: property seed \(seed) (replay with COMPOSE_SEED=\(seed))")
    return seed
}()

/// Runs `check` for `cases` seeds. A failing case reports its seed; run it alone with
/// `COMPOSE_SEED=<seed>`.
func property(_ name: String, cases: Int = propertyCases, file: StaticString = #filePath, line: UInt = #line,
              _ check: (inout SeededGenerator) -> String?) {
    for index in 0..<cases {
        let seed = propertyBaseSeed &+ UInt64(index)
        var generator = SeededGenerator(seed: seed)
        if let failure = check(&generator) {
            XCTFail("\(name) failed for seed \(seed) (replay with COMPOSE_SEED=\(seed)): \(failure)", file: file, line: line)
            return
        }
    }
}

/// Text compared as its UTF-8 bytes: Swift's `==` on strings treats canonically equivalent
/// text as equal, and the composer must keep every byte.
func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

func XCTAssertSameBytes(_ actual: String, _ expected: String, _ message: @autoclosure () -> String = "",
                        file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(bytes(actual), bytes(expected), "\(message()): \(actual.debugDescription) != \(expected.debugDescription)",
                   file: file, line: line)
}

/// A fixture file shared with other implementations: `format` 1, a statement of what its
/// offsets count, and its cases.
struct FixtureFile<Case: Decodable>: Decodable {
    var format: Int
    var offsets: String
    var cases: [Case]
}

/// Reads the cases of a fixture file shared with other implementations.
func fixture<T: Decodable>(_ name: String, as type: T.Type) throws -> [T] {
    let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    let file = try JSONDecoder().decode(FixtureFile<T>.self, from: Data(contentsOf: url))
    XCTAssertEqual(file.format, 1, name)
    XCTAssertFalse(file.offsets.isEmpty, name)
    return file.cases
}

/// The UTF-16 offset of a UTF-8 byte offset in `text`.
func utf16Offset(_ text: String, utf8 offset: Int) -> Int {
    String(decoding: Array(text.utf8)[..<offset], as: UTF8.self).utf16.count
}

/// The UTF-8 byte offset of a UTF-16 offset in `text`.
func utf8Offset(_ text: String, utf16 offset: Int) -> Int {
    String(decoding: Array(text.utf16)[..<offset], as: UTF16.self).utf8.count
}

/// Random composer text: words in several scripts, Markdown markup, chips, line endings,
/// surrogate pairs, and combining marks.
enum TextGenerator {
    static let words = ["fix", "the", "release", "hash", "can't", "3.14", "1,000", "e.g.", "naïve", "über",
                        "日本語", "かな", "カタカナ", "한국어", "中文", "ไทย", "שלום", "مرحبا", "😀", "👩‍💻",
                        "e\u{301}", "a_b", "x", "ok"]
    static let markup = ["**", "*", "_", "__", "`", "``", "[", "]", "(", ")", "![", "](", "\\", "#", "# ", "## ",
                         "- ", "* ", "+ ", "1. ", "2) ", "- [ ] ", "- [x] ", "> ", ">", "```", "~~~", "    ",
                         "\t", " ", " ", "\n", "\n", "\r\n", "\r", "\u{FFFC}", "att:", "vapor://", "@", "#c1", "!"]
    static let chips: [String] = [
        "![Pasted image](att:a1)", "[report.pdf](att:a2)", "[Fix the release hash](vapor://trail/tr_01JEK4)",
        "[Kickoff notes](vapor://writing/wr_01JF2)", "[Recording, 38 min](vapor://recording/rec_7)",
        "[item](vapor://library/li_9#r2.c3)", "[turn](vapor://trail/tr_1#e42@mac-mini)", "[a\\]b](att:z.9)",
        "[a b](vapor://trail/a%20b~c)",
        "[](att:empty)",
    ]

    static func element<T>(_ items: [T], _ generator: inout SeededGenerator) -> T {
        items[Int.random(in: 0..<items.count, using: &generator)]
    }

    /// Any text the composer can hold.
    static func anyText(_ generator: inout SeededGenerator, maxPieces: Int = 40) -> String {
        var text = ""
        for _ in 0..<Int.random(in: 0...maxPieces, using: &generator) {
            switch Int.random(in: 0..<10, using: &generator) {
            case 0...3: text += element(words, &generator)
            case 4...7: text += element(markup, &generator)
            case 8: text += element(chips, &generator)
            default: text.unicodeScalars.append(randomScalar(&generator))
            }
        }
        return text
    }

    static func randomScalar(_ generator: inout SeededGenerator) -> Unicode.Scalar {
        while true {
            let value: UInt32
            switch Int.random(in: 0..<4, using: &generator) {
            case 0: value = UInt32.random(in: 0x20...0x7E, using: &generator)
            case 1: value = UInt32.random(in: 0x00...0x2FF, using: &generator)
            case 2: value = UInt32.random(in: 0x300...0xFFFF, using: &generator)
            default: value = UInt32.random(in: 0x10000...0x10FFFF, using: &generator)
            }
            if let scalar = Unicode.Scalar(value) { return scalar }
        }
    }

    /// Text with chips whose other characters cannot form a link, a code span, or a fence, so
    /// an edit cannot turn text into a chip or a chip into text.
    static func plainWithChips(_ generator: inout SeededGenerator) -> String {
        var text = ""
        for _ in 0..<Int.random(in: 0...20, using: &generator) {
            switch Int.random(in: 0..<6, using: &generator) {
            case 0...2: text += element(words, &generator)
            case 3: text += element([" ", "\n", "\r\n", "- ", "> ", "\u{301}", "😀"], &generator)
            default: text += element(chips, &generator)
            }
        }
        return text
    }

    static func safeInsert(_ generator: inout SeededGenerator) -> String {
        element(["", "a", " ", "\n", "é", "😀", "\u{301}", "word ", "- ", "日"], &generator)
    }
}
