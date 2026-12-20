// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class PortableViewJSONTests: XCTestCase {
    private func accepts(_ text: String) -> Bool { PortableViewJSON.accepts(Data(text.utf8)) }

    func testJSONGrammarAndBudgets() {
        for text in ["-0.1E+2", "1e-2", " [ null, true, false ,{},[] ] ", #"{"a":"\"\\\uD83D\uDCD6\n/"}"#,
                     #"[{"a":1},{"a":2}]"#, String(repeating: "[", count: 16) + "1" + String(repeating: "]", count: 16)] {
            XCTAssertTrue(accepts(text), text)
        }
        for text in ["", "01", "1.", "+1", "1e", "-.1", "0x0", "[false,]", "{\"a\":0,}", "{\"a\": 1 \"b\":0}",
                     "[tr ue]", "null true", "\u{00A0}null", #"{"a":0,"\u0061":1}"#, #""\uD800""#, #""\x41""#,
                     "\"a\nb\"", String(repeating: "[", count: 17) + "0" + String(repeating: "]", count: 17)] {
            XCTAssertFalse(accepts(text), text)
        }
        XCTAssertFalse(PortableViewJSON.accepts(Data([34, 0xff, 34])))
        XCTAssertFalse(accepts(String(repeating: " ", count: 8192) + "0"))
    }

    func testPlainAndEscapedStringsShareOneKeySetAndRequireStrictUTF8() {
        XCTAssertTrue(accepts(#"{"":"","é":"雨","🧭":"\uD83E\uDDED","�":"\uFEFF"}"#))
        // A leading U+FEFF belongs to the key, even if the next key lacks it.
        let marked = "\u{FEFF}x"
        XCTAssertTrue(accepts(#"{"\#(marked)":0,"x":1}"#))
        XCTAssertFalse(accepts(#"{"\#(marked)":0,"\uFEFFx":1}"#))
        for text in [#"{"":0,"":1}"#, #"{"é":0,"e\u0301":1}"#, #"{"\u00e9":0,"é":1}"#,
                     #"{"🧭":0,"\uD83E\uDDED":1}"#, #"{"\uD83E":0}"#] {
            XCTAssertFalse(accepts(text), text)
        }
        for invalid: [UInt8] in [[0x80], [0xc0, 0xaf], [0xe2, 0x82], [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80]] {
            let value = [UInt8(34)] + invalid + [34]
            XCTAssertFalse(PortableViewJSON.accepts(Data(value)))
            XCTAssertFalse(PortableViewJSON.accepts(Data([123] + value + [58, 48, 125])))
        }
    }

    func testEveryTruncationOfANestedObjectFails() {
        let doc = #"{"a":[1,2,{"b":"é\\[]{}\u0041"}],"c":{"a":true}}"#
        let bytes = Data(doc.utf8)
        XCTAssertTrue(PortableViewJSON.accepts(bytes))
        for end in bytes.indices {
            XCTAssertFalse(PortableViewJSON.accepts(Data(bytes.prefix(end))))
        }
    }
}
