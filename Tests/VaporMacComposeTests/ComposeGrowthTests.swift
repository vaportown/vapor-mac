import Foundation
import XCTest
@testable import VaporMacCore

/// Styling, projecting, and editing are linear in the text's length: four times the text takes
/// about four times as long, where a quadratic scan takes sixteen. Each shape is one that
/// makes naive Markdown scanners quadratic; the larger text is 40,000 characters.
final class ComposeGrowthTests: XCTestCase {
    private static let shapes = [
        "Some prose with **strong**, _emphasis_, `code`, and [a link](https://example.com). ",
        "[", "*a ", "`` ` ", "![x](att:a1)", "- item\n  - nested\n", "_*", "[a](", "a\r\n",
    ]

    /// The fastest of two runs of `work` on a fresh `prepare()`; only `work` is timed.
    private func fastest<T>(_ prepare: () -> T, _ work: (inout T) -> Void) -> Double {
        (0..<2).map { _ -> Double in
            var value = prepare()
            let start = DispatchTime.now().uptimeNanoseconds
            work(&value)
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }.min()!
    }

    /// Times `work` on each shape at 10,000 and 40,000 characters. Quadratic growth would be
    /// 16 times; 8 leaves room for a stalled runner. Below 10 ms the larger run passes: a
    /// quadratic scan of 40,000 characters cannot finish in that time.
    private func checkGrowth(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                             _ work: @escaping (String) -> Void) {
        checkGrowth(what, file: file, line: line, prepare: { $0 }, work: { work($0) })
    }

    private func checkGrowth<T>(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                                prepare: (String) -> T, work: (inout T) -> Void) {
        for shape in Self.shapes {
            let count = 10_000 / shape.count + 1
            let small = String(repeating: shape, count: count)
            let large = String(repeating: shape, count: count * 4)
            let smallTime = fastest({ prepare(small) }, work)
            let largeTime = fastest({ prepare(large) }, work)
            print("compose: \(what) \(shape.prefix(8).debugDescription), 10,000 and 40,000 characters: "
                  + String(format: "%.1f and %.1f ms", smallTime, largeTime))
            XCTAssertLessThan(largeTime, max(smallTime * 8, 10),
                              "\(what) \(shape.prefix(12).debugDescription)… grew faster than its length", file: file, line: line)
        }
    }

    func testStylingIsLinear() {
        checkGrowth("styling") { XCTAssertFalse(MarkdownLineStyler.style(text: $0).isEmpty) }
    }

    func testProjectingIsLinear() {
        checkGrowth("projecting") { text in
            XCTAssertEqual(bytes(ComposerDocument.serialize(ComposerDocument.project(text))), bytes(text))
        }
    }

    /// Four single-character edits spread over the text.
    func testEditingIsLinear() {
        checkGrowth("editing", prepare: { ComposerDocument(body: $0) }, work: { document in
            let length = document.projection.editingText.utf16.count
            for step in 0..<4 {
                document.apply(ComposerEdit(range: ComposeTextRange(location: length * (2 * step + 1) / 8), text: "a"))
            }
        })
    }
}
