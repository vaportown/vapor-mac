// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class MarkdownPreviewTests: XCTestCase {
    // spec[verify markdown.rich.shared] spec[verify markdown.remote.no-fetch]
    func testOneRowKeepsCodeListMarkersAndInertTargets() async throws {
        let raw = "## Summary\n\n- Run `swift test`\n- [Guide](https://example.invalid/docs)"
        let input = MarkdownPreview.Input(raw)
        let rendered = await MarkdownPreview.shared.render(input)
        let value = try XCTUnwrap(rendered?.cached(for: input))
        XCTAssertEqual(String(value.characters), "Summary • Run swift test • Guide (https://example.invalid/docs)")
        XCTAssertTrue(value.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        let code = try XCTUnwrap(value.range(of: "swift test"))
        XCTAssertTrue(value[code].inlinePresentationIntent?.contains(.code) == true)
        XCTAssertTrue(value.runs.allSatisfy { $0.link == nil })
        XCTAssertTrue(raw.utf8.elementsEqual(input.source.text.utf8))
    }

    // spec[verify markdown.source.utf8] spec[verify markdown.text.invisible-shown]
    func testRecycledRowRejectsAnOlderBodyEvenWithCanonicalUnicode() async throws {
        let first = MarkdownPreview.Input("é **Result**")
        let next = MarkdownPreview.Input("e\u{301} **Result**")
        let result = await MarkdownPreview.shared.render(first)
        XCTAssertNil(result?.cached(for: next))
        XCTAssertNotNil(result?.cached(for: MarkdownPreview.Input("é **Result**")))
        let replacement = MarkdownPreview.Input("## Host\u{202e}\n\n`a\u{1b}`")
        XCTAssertNil(result?.cached(for: replacement))
        let rendered = await MarkdownPreview.shared.render(replacement)
        let value = try XCTUnwrap(rendered?.cached(for: replacement))
        XCTAssertTrue(String(value.characters).contains("⟦U+202E⟧"))
        XCTAssertTrue(String(value.characters).contains("⟦U+001B⟧"))
        XCTAssertFalse(String(value.characters).contains("Result"))
    }

    // spec[verify markdown.budget.degrade]
    func testLargeInputsAndDenseStylesHaveBoundedCost() async throws {
        for text in [String(repeating: "🚀", count: 20_000),
                     "a" + String(repeating: "\u{301}", count: 90_000),
                     String(repeating: "**a** `b`\n", count: 1_000),
                     String(repeating: "\u{1b}", count: 8_000)] {
            let input = MarkdownPreview.Input(text)
            XCTAssertLessThanOrEqual(input.source.text.utf8.count, 1_024)
            let rendered = await MarkdownPreview.shared.render(input)
            let row = try XCTUnwrap(rendered?.cached(for: input))
            let shown = String(row.characters)
            XCTAssertLessThanOrEqual(shown.utf8.count, 1_540)
            XCTAssertLessThanOrEqual(row.runs.count, 33)
            XCTAssertFalse(shown.contains("\u{fffd}"))
            XCTAssertFalse(shown.contains("\n"))
            XCTAssertTrue(shown.hasSuffix("…"))
        }
    }
}
