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

    func testEveryTruncationOfANestedObjectFails() {
        let doc = #"{"a":[1,2,{"b":"é\\[]{}\u0041"}],"c":{"a":true}}"#
        let bytes = Data(doc.utf8)
        XCTAssertTrue(PortableViewJSON.accepts(bytes))
        for end in bytes.indices {
            XCTAssertFalse(PortableViewJSON.accepts(Data(bytes.prefix(end))))
        }
    }
}
