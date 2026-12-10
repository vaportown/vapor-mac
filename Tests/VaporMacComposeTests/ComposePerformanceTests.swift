// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// The composer's two speed targets, printed as `PERF_METRIC` lines that CI judges against
/// `budgets.json`: restyle after one keystroke in a 50,000-word body (the median of five
/// batches' p99), and project plus
/// serialize of a 1 MiB body with 200 chips.
final class ComposePerformanceTests: XCTestCase {
    private func milliseconds(_ work: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        work()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    private func p99(_ samples: [Double]) -> Double {
        let sorted = samples.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.99).rounded(.up)) - 1)]
    }

    /// A 50,000-word body of paragraphs, lists, and chips.
    private static let longBody: String = {
        var lines: [String] = []
        var words = 0
        var index = 0
        while words < 50_000 {
            switch index % 5 {
            case 0: lines.append("Some words of a long prompt, with **markup**, `code`, and [file \(index).pdf](att:a\(index)) here.")
            case 1: lines.append("- an item with a few words in it")
            case 2: lines.append("1. a numbered item with words")
            case 3: lines.append("")
            default: lines.append("A plain sentence of ordinary words that runs on for a while.")
            }
            words = lines.count * 9
            index += 1
        }
        return lines.joined(separator: "\n")
    }()

    func testRestyleAfterOneKeystrokeInALongBody() {
        var document = ComposerDocument(body: Self.longBody)
        var editor = Array(document.projection.editingText.utf16)
        var generator = SeededGenerator(seed: propertyBaseSeed)
        // The median of five batches' p99, so one stalled batch does not move the figure.
        var batches: [Double] = []
        for _ in 0..<5 {
            var samples: [Double] = []
            for _ in 0..<200 {
                let at = ComposeUnits.boundary(editor, atOrBefore: Int.random(in: 0..<editor.count, using: &generator))
                var result: ComposerDocument.EditResult?
                samples.append(milliseconds {
                    result = document.apply(ComposerEdit(range: ComposeTextRange(location: at), text: "a"))
                })
                editor.insert(0x61, at: at)
                if let followUp = result?.followUp {
                    editor.replaceSubrange(followUp.range.location..<followUp.range.end, with: Array(followUp.text.utf16))
                }
            }
            batches.append(p99(samples))
        }
        let value = batches.sorted()[2]
        XCTAssertEqual(editor, Array(document.projection.editingText.utf16))
        print(String(format: "PERF_METRIC compose_keystroke_ms_p99=%.3f", value))
        XCTAssertEqual(ComposerDocument.project(document.body), document.projection)
    }

    func testProjectAndSerializeALargeBodyWithManyChips() {
        var body = ""
        for index in 0..<200 {
            body += String(repeating: "Some words of a long prompt, with **markup** and `code`. ", count: 90)
            body += "[file \(index).pdf](att:a\(index))\n"
        }
        XCTAssertGreaterThan(body.utf8.count, 1_000_000)
        var saved = ""
        var chips = 0
        let elapsed = (0..<2).map { _ in
            milliseconds {
                let projection = ComposerDocument.project(body)
                chips = projection.chips.count
                saved = ComposerDocument.serialize(projection)
            }
        }.min()!
        print(String(format: "PERF_METRIC compose_project_ms=%.3f", elapsed))
        XCTAssertEqual(chips, 200)
        XCTAssertEqual(bytes(saved), bytes(body))
    }
}
