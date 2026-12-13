// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import VaporMacCore

/// Styling, projecting, and editing are linear in the text's length: four times the text takes
/// about four times as long, where a quadratic scan takes sixteen. Each shape is one that
/// makes naive Markdown scanners quadratic; the larger text is 20,000 characters.
final class ComposeGrowthTests: XCTestCase {
    private static let shapes = [
        "Some prose with **strong**, _emphasis_, `code`, and [a link](https://example.com). ",
        "[", "*a ", "`` ` ", "![x](att:a1)", "- item\n  - nested\n", "_*", "[a](", "a\r\n",
    ]

    /// These operations are synchronous. Measure the work this thread does as
    /// input grows. ComposePerformanceTests measures elapsed keystroke latency.
    private func threadMilliseconds() -> Double {
        var time = timespec()
        let status = clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        XCTAssertEqual(status, 0)
        return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1_000_000
    }

    private func time<T>(_ text: String, _ prepare: (String) -> T, _ work: (inout T) -> Void) -> Double {
        var value = prepare(text)
        let start = threadMilliseconds()
        work(&value)
        return threadMilliseconds() - start
    }

    /// Interleave two samples per size and compare the fastest. A fourfold
    /// increase in text takes four times the work for a linear scan and sixteen
    /// for a quadratic one. Keep the eightfold limit, a 5 ms floor for short
    /// samples, and up to four attempts for noisy shapes.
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
            let shown = readings.map { String(format: "%.1f and %.1f ms of CPU time (%.1f times)", $0.small, $0.large, $0.large / $0.small) }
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
