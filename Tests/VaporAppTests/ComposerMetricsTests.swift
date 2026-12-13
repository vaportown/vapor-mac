// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
@testable import VaporApp

final class ComposerMetricsTests: XCTestCase {
    @MainActor
    func testComposerGrowsThroughNaturalWrapsAndTrailingBreaks() {
        for width: CGFloat in [126.5, 315.5, 610] {
            for count in 1...11 {
                let line = "Review this draft"
                check(Array(repeating: line, count: count).joined(separator: "\n"), width: width)
                check(String(repeating: line + " ", count: count) + "\n", width: width)
            }
        }
    }

    @MainActor
    func testFullHeightAfterCappedMeasurementsAndEdits() {
        let report = String(repeating: "Read the build log for warnings.\n", count: 128)
        let paragraph = String(repeating: "Discuss the café and 🧪. ", count: 64)
        for width: CGFloat in [260.25, 610.5] {
            check(report, width: width)
            check(report + "One more line.", width: width)
            check(paragraph, width: width)
            for count in 1_023...1_025 {
                check(String(repeating: "x", count: count), width: width)
            }
            check(String(repeating: "\u{200B}", count: 1_025) + "a\u{000C}b\u{000B}", width: width)
            check("Done", width: width)
        }
        let full = VaporComposerMetrics.contentHeight(for: report, width: 380)
        XCTAssertGreaterThan(full, VaporComposerMetrics.maxTextHeight)
        check(report, width: 380)
        check(report, width: 200)
    }

    @MainActor
    private func check(_ text: String, width: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let storage = NSTextStorage(string: text, attributes: [.font: VaporComposerMetrics.font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = VaporComposerMetrics.lineFragmentPadding
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let full = max(VaporComposerMetrics.lineHeight, ceil(layout.usedRect(for: container).height))
        let capped = min(full, VaporComposerMetrics.maxTextHeight)
        XCTAssertEqual(VaporComposerMetrics.height(for: text, width: width), capped, file: file, line: line)
        XCTAssertEqual(VaporComposerMetrics.height(for: text, width: width), capped, file: file, line: line)
        XCTAssertEqual(VaporComposerMetrics.contentHeight(for: text, width: width), full, file: file, line: line)
        XCTAssertEqual(VaporComposerMetrics.height(for: text, width: width), capped, file: file, line: line)
    }
}
