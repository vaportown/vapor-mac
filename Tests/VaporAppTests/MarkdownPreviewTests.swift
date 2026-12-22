// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class MarkdownPreviewTests: XCTestCase {
    // spec[verify library.reader.chip] spec[verify markdown.link.target-shown]
    func testSavedAddressKeepsTerminalPunctuationThatHasMeaningInItsPath() throws {
        for value in ["example.invalid/a_(b)?id=4#read.", "example.invalid/path//v1!"] {
            let url = "https://" + value
            let span = try XCTUnwrap(MarkdownParagraph.Span.address(url))
            XCTAssertEqual(span.link?.url.absoluteString, url)
            XCTAssertEqual(span.run.text, value)
            XCTAssertEqual(span.role(title: false), .ui)
        }
        for invalid in ["javascript:ignored", "https://user@example.invalid/", "https://example.invalid/trailing space"] {
            XCTAssertNil(MarkdownParagraph.Span.address(invalid))
        }
    }

    // spec[verify markdown.rich.shared] spec[verify markdown.remote.no-fetch]
    func testOneRowKeepsCodeListMarkersAndLinkTargets() async throws {
        let raw = "## Summary\n\n- Run `swift test`\n- [Guide](https://example.invalid/docs)"
        let input = MarkdownPreview.Input(raw)
        let rendered = await MarkdownPreview.shared.render(input)
        let value = try XCTUnwrap(rendered?.cached(for: input))
        XCTAssertEqual(value.map(\.run.text).joined(), "Summary • Run swift test • Guide")
        XCTAssertTrue(value.first?.run.strong == true)
        XCTAssertTrue(value.first?.label == true)
        XCTAssertTrue(value.first { $0.run.text == "swift test" }?.run.code == true)
        XCTAssertEqual(value.compactMap(\.link?.url.absoluteString), ["https://example.invalid/docs"])
        XCTAssertTrue(raw.utf8.elementsEqual(input.source.text.utf8))
    }

    // spec[verify markdown.rich.shared] spec[verify markdown.text.invisible-shown]
    func testPlainRowsAgreeWithTheSharedRenderer() async {
        let boundary = String(repeating: "x", count: 512)
        for text in ["Question: Don't skip  step 2 (a/b)?", boundary] {
            let input = MarkdownPreview.Input(text)
            XCTAssertEqual(input.plainText, text)
            let rendered = await MarkdownPreview.shared.render(input)
            XCTAssertEqual(rendered?.cached(for: input), [.text(text)])
        }
        for text in ["See https://example.invalid/path", "1. List", "A **word**", "A &amp; B", "A [link](url)", "A\u{202e}B",
                     "A\nB", "A ", boundary + "x", boundary + boundary + "x"] {
            XCTAssertNil(MarkdownPreview.Input(text).plainText)
        }
    }

    // spec[verify markdown.rich.shared] spec[verify markdown.remote.no-fetch]
    func testCardLabelsUseTheVisibleRunsOfTheBoundedNativePreview() async throws {
        let plain = "The new cover clears the trim."
        let bold = "The new **cover** clears the trim."
        let link = "Read [the proof](https://press.invalid/guide). Ready?"
        let fence = "```swift\nlet stars = \"**literal**\""
        let prefix = String(repeating: "word ", count: 203) + "https://press.invalid/hidden"
        for source in [plain, bold, link, "A: (one), two! 42.", fence, prefix] {
            let preview = await MarkdownPreview.shared.render(.init(source))
            let expected = try XCTUnwrap(preview).spans.map(\.run.text).joined()
            XCTAssertTrue(VaporMarkdownPreview.cardText(source).utf8.elementsEqual(expected.utf8))
        }
        XCTAssertEqual(VaporMarkdownPreview.cardText(bold), plain)
        XCTAssertEqual(VaporMarkdownPreview.cardText(link), "Read the proof. Ready?")
        XCTAssertTrue(VaporMarkdownPreview.cardText(fence).contains("**literal**"))
        XCTAssertTrue(VaporMarkdownPreview.cardText(prefix).hasSuffix("…"))
        XCTAssertFalse(VaporMarkdownPreview.cardText(prefix).contains("hidden"))
    }

    // spec[verify markdown.source.utf8] spec[verify markdown.text.invisible-shown]
    func testRecycledRowRejectsAnOlderBodyEvenWithCanonicalUnicode() async throws {
        let first = MarkdownPreview.Input("é **Result**")
        let next = MarkdownPreview.Input("e\u{301} **Result**")
        let result = await MarkdownPreview.shared.render(first)
        XCTAssertNil(result?.cached(for: next))
        XCTAssertNil(result?.cached(for: MarkdownPreview.Input("A plain replacement")))
        XCTAssertNotNil(result?.cached(for: MarkdownPreview.Input("é **Result**")))
        let replacement = MarkdownPreview.Input("## Host\u{202e}\n\n`a\u{1b}`")
        XCTAssertNil(result?.cached(for: replacement))
        let rendered = await MarkdownPreview.shared.render(replacement)
        let value = try XCTUnwrap(rendered?.cached(for: replacement))
        XCTAssertTrue(value.map(\.run.text).joined().contains("⟦U+202E⟧"))
        XCTAssertTrue(value.map(\.run.text).joined().contains("⟦U+001B⟧"))
        XCTAssertFalse(value.map(\.run.text).joined().contains("Result"))
    }

    // spec[verify forum.page.search] spec[verify markdown.link.target-shown]
    func testSearchSnippetDoesNotGuessAnEndingOrAppendDotsToACompleteSentence() async {
        let sentence = "Follow the **creek**."
        let full = await MarkdownPreview.shared.render(.init(sentence, end: .unverified))
        XCTAssertEqual(full?.spans.map(\.run.text).joined(), "Follow the creek.")
        let url = "https://example.invalid/guide"
        for end: VaporMarkdownPreview.SourceEnd in [.unverified, .truncated] {
            let row = await MarkdownPreview.shared.render(.init("\(url) then \(url)/pa", end: end))
            XCTAssertEqual(row?.spans.compactMap(\.link?.url.absoluteString), [url])
            XCTAssertEqual(row?.spans.last?.run.text.hasSuffix("…"), end == .truncated)
        }
    }

    // spec[verify markdown.link.target-shown] spec[verify markdown.budget.degrade]
    func testAClippedAddressStaysReadableButCannotOpenAPartialDestination() async throws {
        let good = "https://example.invalid/guide"
        let partial = "https://example.invalid/" + String(repeating: "path/", count: 280)
        let host = MarkdownPreview.Input("Read \(good) then https://example.invalid/pa", end: .truncated)
        let abbreviated = await MarkdownPreview.shared.render(host)
        XCTAssertEqual(abbreviated?.spans.compactMap(\.link?.url.absoluteString), [good])
        for prefix in ["", "Read \(good) then "] {
            let input = MarkdownPreview.Input(prefix + partial)
            let row = await MarkdownPreview.shared.render(input)
            let spans = try XCTUnwrap(row?.cached(for: input))
            let shown = spans.map(\.run.text).joined()
            XCTAssertTrue(shown.contains("example.invalid/path/"))
            XCTAssertTrue(shown.hasSuffix("…"))
            XCTAssertEqual(spans.compactMap(\.link?.url.absoluteString), prefix.isEmpty ? [] : [good])
        }
    }

    // spec[verify markdown.rich.shared] spec[verify markdown.unformatted.not-parsed]
    func testHeadingTableAndProseLinksDoNotActivateCodeSamples() async throws {
        let url = "https://example.invalid/guide"
        let input = MarkdownPreview.Input("""
        # Read \(url)

        | Place | URL |
        | --- | --- |
        | Docs | \(url) |

        \u{60}\(url)\u{60}

        ~~~sh
        \(url)
        ~~~
        """)
        let row = await MarkdownPreview.shared.render(input)
        let spans = try XCTUnwrap(row?.cached(for: input))
        XCTAssertEqual(spans.compactMap(\.link?.url.absoluteString), [url, url])
        XCTAssertTrue(spans.filter(\.run.code).allSatisfy { $0.link == nil })
        XCTAssertEqual(spans.filter { $0.run.code && $0.run.text.contains(url) }.count, 2)
    }

    // spec[verify ui.design.site-and-app] spec[verify markdown.rich.shared]
    func testMixedContentKeepsItsRolesAcrossTitlesAndLinkedParagraphs() async throws {
        let input = MarkdownPreview.Input("""
        ## Release

        **Review** this [change](https://github.com/team/app/pull/73) with `swift test`.
        """)
        let row = await MarkdownPreview.shared.render(input)
        let spans = try XCTUnwrap(row?.cached(for: input))
        let head = try XCTUnwrap(spans.first { $0.run.text == "Release" })
        let emphasis = try XCTUnwrap(spans.first { $0.run.text == "Review" })
        let link = try XCTUnwrap(spans.first { $0.link != nil })
        let command = try XCTUnwrap(spans.first { $0.run.code })
        for title in [false, true] {
            let roles: [(MarkdownParagraph.Span, VaporTextRole)] = [
                (head, .ui), (.text("Question · ", label: true), .ui), (emphasis, title ? .ui : .reading),
                (link, .ui), (command, .code),
            ]
            var style = MarkdownTextStyle(size: 14, title: title)
            // Distinct test faces let us catch a mix-up even when two defaults match.
            style.ui = "Menlo-Regular"
            style.reading = "Helvetica"
            style.code = "Courier"
            for (span, expected) in roles {
                XCTAssertEqual(span.role(title: title), expected, span.run.text)
                let font = try XCTUnwrap(style.attributes(for: style.traits(for: span))[.font] as? NSFont)
                let face: String? = switch expected {
                case .ui: style.ui
                case .reading: style.reading
                case .code: style.code
                }
                XCTAssertEqual(font.fontName, face, span.run.text)
            }
        }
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
            let shown = row.map(\.run.text).joined()
            XCTAssertLessThanOrEqual(shown.utf8.count, 1_540)
            XCTAssertLessThanOrEqual(row.count, 33)
            XCTAssertFalse(shown.contains("\u{fffd}"))
            XCTAssertFalse(shown.contains("\n"))
            XCTAssertTrue(shown.hasSuffix("…"))
        }
    }
}
