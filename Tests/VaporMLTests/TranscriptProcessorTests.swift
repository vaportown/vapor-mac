// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporML
import VaporMacCore

final class TranscriptProcessorTests: XCTestCase, @unchecked Sendable {
    func testOfflineCleanupPreservesNamesAndProgrammingWords() {
        XCTAssertEqual(TranscriptProcessor.fallback("Um, test   the enum\n  And uh ünicode.", .cleanUp),
                       "test the enum\nAnd ünicode.")
        XCTAssertEqual(TranscriptProcessor.fallback("um", .cleanUp), "um")
    }

    func testOfflineSummarySelectsOnlySourceWordsAcrossAWholeMeeting() {
        let text = (0..<90).map { "Meeting number \($0) saved a build." }.joined(separator: " ")
        let summary = TranscriptProcessor.fallback(text, .summarize)
        XCTAssertTrue(summary.hasPrefix("Meeting number 0 "))
        XCTAssertTrue(summary.contains("Meeting number 72 "))
        XCTAssertLessThan(summary.count, text.count / 4)
        XCTAssertEqual(TranscriptProcessor.fallback("一つ。", .summarize), "一つ。")
    }

    func testCleanupPreservesLaterSectionsWhenGenerationFailsInTheMiddle() async {
        let text = String(repeating: "東京 🪴 row. ", count: 130) + "Tail."
        let parts = TranscriptProcessor.chunks(text)
        XCTAssertTrue(parts.allSatisfy { $0.utf8.count <= 1_600 })
        let cleaned = await TranscriptProcessor.process(text, .cleanUp) { part, _ in
            if !part.hasSuffix("Tail.") { throw CocoaError(.userCancelled) }
            return part + " End."
        }
        XCTAssertEqual(cleaned.replacingOccurrences(of: "\n\n", with: " "), text + " End.")
    }

    func testRejectsEmptyRunawayOrTruncatedAnswers() async {
        let input = "Preserve the team decision to ship on Tuesday."
        for result in ["", "No.", String(repeating: "extra", count: 150)] {
            let cleaned = await TranscriptProcessor.process(input, .cleanUp) { _, _ in result }
            XCTAssertEqual(cleaned, input)
        }
    }
}
