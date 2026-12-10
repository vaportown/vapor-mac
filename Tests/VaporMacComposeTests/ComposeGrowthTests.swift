// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// Styling, projecting, and editing are linear in the text's length: four times the text takes
/// about four times as long, where a quadratic scan takes sixteen. Each shape is one that
/// makes naive Markdown scanners quadratic; the larger text is 20,000 characters.
final class ComposeGrowthTests: XCTestCase {
    private static let shapes = [
        "Some prose with **strong**, _emphasis_, `code`, and [a link](https://example.com). ",
        "[", "*a ", "`` ` ", "![x](att:a1)", "- item\n  - nested\n", "_*", "[a](", "a\r\n",
    ]

    /// Times `work` on `prepare()` of `text`; only `work` is timed.
    private func time<T>(_ text: String, _ prepare: (String) -> T, _ work: (inout T) -> Void) -> Double {
        var value = prepare(text)
        let start = DispatchTime.now().uptimeNanoseconds
        work(&value)
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    /// Times `work` on each shape at 5,000 and 20,000 characters, each the fastest of two runs,
    /// taken in turn (small, large, small, large) so a busy stretch of the runner slows both.
    ///
    /// Linear growth is 4 times and quadratic 16; a shape passes below 8 times. Below 5 ms the
    /// larger run passes: a quadratic scan of 20,000 characters cannot finish in that time.
    ///
    /// A loaded runner can stall one run by more than the small run takes (a macOS runner once
    /// read 2.8 and 25.6 ms for a shape that reads 4.0 times on Linux). So a shape over the
    /// limit is measured again, up to four attempts, and fails only when every attempt is over
    /// it. A stall is rare and lands in a different run each time; a quadratic path is over the
    /// limit on every attempt. Retries cost time only when a shape is over the limit.
    private func checkGrowth(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                             _ work: @escaping (String) -> Void) {
        checkGrowth(what, file: file, line: line, prepare: { $0 }, work: { work($0) })
    }

    private func checkGrowth<T>(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                                prepare: (String) -> T, work: (inout T) -> Void) {
        for shape in Self.shapes {
            let count = 5_000 / shape.count + 1
            let small = String(repeating: shape, count: count)
            let large = String(repeating: shape, count: count * 4)
            var readings: [(small: Double, large: Double)] = []
            for _ in 0..<4 {
                var smallTime = Double.infinity
                var largeTime = Double.infinity
                for _ in 0..<2 {
                    smallTime = min(smallTime, time(small, prepare, work))
                    largeTime = min(largeTime, time(large, prepare, work))
                }
                readings.append((smallTime, largeTime))
                if largeTime < max(smallTime * 8, 5) { break }
            }
            let shown = readings.map { String(format: "%.1f and %.1f ms (%.1f times)", $0.small, $0.large, $0.large / $0.small) }
            print("compose: \(what) \(shape.prefix(8).debugDescription), 5,000 and 20,000 characters: "
                  + shown.joined(separator: "; then "))
            let passed = readings.contains { $0.large < max($0.small * 8, 5) }
            XCTAssertTrue(passed, "\(what) \(shape.prefix(12).debugDescription)… grew faster than its length on every attempt: "
                          + shown.joined(separator: "; "), file: file, line: line)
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
