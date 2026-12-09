import Foundation
import XCTest
@testable import VaporMacCore

final class MarkdownLineStylerTests: XCTestCase {
    private struct StyleCase: Decodable {
        struct Line: Decodable {
            var block: String
            var level: Int?
            var quoteDepth: Int?
            /// Each span as `[kind, start, end]`, offsets in UTF-8 bytes from the line's start.
            var spans: [[Span]]?
        }

        enum Span: Decodable {
            case kind(String)
            case offset(Int)

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let value = try? container.decode(Int.self) { self = .offset(value) } else {
                    self = .kind(try container.decode(String.self))
                }
            }
        }

        var name: String
        var text: String
        var lines: [Line]
    }

    /// `[kind, start, end]` in UTF-8 bytes for each span of a line.
    private func utf8Spans(_ style: MarkdownLineStyle, line: String) -> [[String]] {
        let units = Array(line.utf16)
        func bytes(_ offset: Int) -> Int { String(decoding: units[..<offset], as: UTF16.self).utf8.count }
        return style.spans.map { [$0.kind.rawValue, String(bytes($0.range.lowerBound)), String(bytes($0.range.upperBound))] }
    }

    func testStyleFixtures() throws {
        for item in try fixture("styles", as: StyleCase.self) {
            let styles = MarkdownLineStyler.style(text: item.text)
            let units = Array(item.text.utf16)
            let lines = ComposeUnits.lines(units).map { String(decoding: units[$0.content], as: UTF16.self) }
            XCTAssertEqual(styles.count, item.lines.count, item.name)
            for (index, (style, expected)) in zip(styles, item.lines).enumerated() {
                let label = "\(item.name), line \(index + 1)"
                XCTAssertEqual(style.block.rawValue, expected.block, label)
                XCTAssertEqual(style.level, expected.level ?? 0, label)
                XCTAssertEqual(style.quoteDepth, expected.quoteDepth ?? 0, label)
                if let spans = expected.spans {
                    let want = spans.map { $0.map { span -> String in
                        switch span {
                        case .kind(let kind): kind
                        case .offset(let offset): String(offset)
                        }
                    } }
                    XCTAssertEqual(utf8Spans(style, line: lines[index]), want, label)
                }
            }
        }
    }

    // spec: compose.editor.markup-visible (not yet in the pinned spec)
    func testSpansStayInTheLineAndNestWithoutCrossing() {
        property("spans in bounds and nested") { generator in
            let text = TextGenerator.anyText(&generator, maxPieces: 60)
            let lines = ComposeUnits.lines(Array(text.utf16))
            for (style, line) in zip(MarkdownLineStyler.style(text: text), lines) {
                for span in style.spans {
                    if span.range.lowerBound < 0 || span.range.upperBound > line.content.count || span.range.isEmpty {
                        return "span \(span) outside line of \(line.content.count) in \(text.debugDescription)"
                    }
                }
                for (first, a) in style.spans.enumerated() {
                    for b in style.spans[(first + 1)...] {
                        let disjoint = a.range.upperBound <= b.range.lowerBound || b.range.upperBound <= a.range.lowerBound
                        let nested = (a.range.lowerBound <= b.range.lowerBound && b.range.upperBound <= a.range.upperBound)
                            || (b.range.lowerBound <= a.range.lowerBound && a.range.upperBound <= b.range.upperBound)
                        if !disjoint && !nested { return "\(a) crosses \(b) in \(text.debugDescription)" }
                    }
                }
            }
            return nil
        }
    }

    func testStylesDoNotDependOnHowTheTextWasTypedOrEdited() {
        property("chunking independence") { generator in
            let target = TextGenerator.anyText(&generator, maxPieces: 40)
            let units = Array(target.utf16)
            // Typed in random pieces at the end.
            var typed = MarkdownStyledText("")
            var position = 0
            while position < units.count {
                var end = min(units.count, position + Int.random(in: 1...8, using: &generator))
                end = ComposeUnits.boundary(units, atOrAfter: end)
                typed.replace(ComposeTextRange(location: position),
                              with: String(decoding: units[position..<end], as: UTF16.self))
                position = end
            }
            if bytes(typed.text) != bytes(target) { return "typed text differs" }
            let fresh = MarkdownStyledText(target)
            if typed != fresh { return "styles typed in pieces differ from a fresh styling of \(target.debugDescription)" }
            // Then random edits anywhere.
            var edited = fresh
            var plain = target
            for _ in 0..<Int.random(in: 1...10, using: &generator) {
                let current = Array(plain.utf16)
                let start = ComposeUnits.boundary(current, atOrBefore: Int.random(in: 0...current.count, using: &generator))
                let end = max(start, ComposeUnits.boundary(current, atOrAfter: start + Int.random(in: 0...12, using: &generator)))
                let insert = TextGenerator.anyText(&generator, maxPieces: 3)
                let restyled = edited.replace(ComposeTextRange(location: start, length: end - start), with: insert)
                plain = ComposeReplacement.apply([ComposeReplacement(range: ComposeTextRange(location: start, length: end - start),
                                                                     text: insert)], to: plain)
                let reference = MarkdownStyledText(plain)
                if edited != reference { return "incremental styles differ after an edit of \(plain.debugDescription)" }
                if restyled.upperBound > edited.lines.count { return "restyled range out of bounds" }
            }
            return nil
        }
    }

    func testAnEditInsideAParagraphRestylesOneLine() {
        var styled = MarkdownStyledText("# Title\n\nSome words here.\n- item\n")
        XCTAssertEqual(styled.replace(ComposeTextRange(location: 14), with: "more "), 2..<3)
        var crlf = MarkdownStyledText("a\r\nb\r\nc")
        XCTAssertEqual(crlf.replace(ComposeTextRange(location: 3), with: "x"), 1..<2)
        var lone = MarkdownStyledText("a\rb")
        XCTAssertEqual(lone.replace(ComposeTextRange(location: 2), with: "\n"), 0..<2)
        XCTAssertEqual(lone.lines.map(\.terminator), [[0x0D, 0x0A], []])
        XCTAssertEqual(styled.text, "# Title\n\nSome more words here.\n- item\n")
    }

    func testOpeningAFenceRestylesToTheEnd() {
        var styled = MarkdownStyledText("a\nb\nc\nd")
        let restyled = styled.replace(ComposeTextRange(location: 0, length: 1), with: "```")
        XCTAssertEqual(restyled, 0..<4)
        XCTAssertEqual(styled.styles.map(\.block), [.fenceOpen, .code, .code, .code])
    }

    /// The styler is linear in the text's length: styling four times the text takes about four
    /// times as long, where a quadratic scanner takes sixteen. Each shape is one that makes naive
    /// Markdown scanners quadratic; the larger is 20,000 characters.
    func testNeverThrowsAndStaysLinearOnLargeAndHostileDocuments() {
        let shapes = [
            "Some prose with **strong**, _emphasis_, `code`, and [a link](https://example.com). ",
            "[", "*a ", "`` ` ", "![x](att:a1)", "- item\n  - nested\n", "_*", "[a](", "a\r\n",
        ]
        func time(_ text: String) -> Double {
            (0..<3).map { _ -> Double in
                let start = DispatchTime.now().uptimeNanoseconds
                XCTAssertFalse(MarkdownLineStyler.style(text: text).isEmpty)
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            }.min()!
        }
        for shape in shapes {
            let count = 5_000 / shape.count + 1
            let small = time(String(repeating: shape, count: count))
            let large = time(String(repeating: shape, count: count * 4))
            print("compose: styling \(shape.prefix(8).debugDescription), 5,000 and 20,000 characters: "
                  + String(format: "%.1f and %.1f ms", small, large))
            // Quadratic growth would be 16 times; 8 leaves room for a stalled runner, and below
            // 25 ms a quadratic scan of 20,000 characters cannot finish.
            XCTAssertLessThan(large, max(small * 8, 25), "styling \(shape.prefix(12).debugDescription)… grew faster than its length")
        }
    }
}
