// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class ComposerHistoryTests: XCTestCase {
    private func row(_ id: String, _ prompt: String, project: String = "studio", started: UInt64 = 5) -> TaskRecord {
        TaskRecord(id: id, prompt: prompt, title: id, provider: .codex, cwd: "", project: project,
                   rexSession: "", state: .working, headline: "", createdAtSecs: started, updatedAtSecs: 500)
    }

    func testRecentUsesSubmissionTimeAndRespectsCombinedFilters() {
        var filter = ComposerHistoryFilter()
        let records = [row("a","Mix the new track",started: 5), row("b","Tune the piano",started: 10),
                       row("c","Newest",project: "other",started: 20)]
        XCTAssertEqual(filter.available(on: records, limit: 2).items.map(\.id), ["c","b"])
        filter.project = "studio"; filter.after = 5; filter.before = 10
        XCTAssertEqual(filter.available(on: records, limit: 25).items.map(\.id), ["a"])
    }

    func testTypoAndLiteralFindContextFarIntoAUnicodePrompt() {
        let text = String(repeating: "🎸 musique ", count: 120) + "harmonizer preset with long decay"
        let rows = [row("a",text),row("b","Record another track")]
        var filter = ComposerHistoryFilter()
        for word in ["harmonizer", "harmnoizer", "harmonizr", "harmoniser"] {
            filter.query = word
            let items = filter.available(on: rows, limit: 25).items
            XCTAssertEqual(items.count, 1)
            XCTAssertTrue(items.first?.excerpt.contains("harmonizer preset") == true)
            XCTAssertTrue(items.first?.excerpt.hasPrefix("…") == true)
        }
    }

    func testDayWindowIncludesOnlyTheChosenLocalDayAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        var filter = ComposerHistoryFilter()
        filter.setDays(from: day, through: day, calendar: calendar)
        XCTAssertEqual(try XCTUnwrap(filter.before) - (try XCTUnwrap(filter.after)), 23 * 3600)
    }

    func testServerPageRejectsRepeatingCursorAndOverlongQuery() throws {
        var filter = ComposerHistoryFilter()
        let request = try ComposerHistoryRequest(filter: filter, cursor: "again")
        let untagged = Data(#"{"items":[{"id":"e1","kind":"prompt","session_id":"s1","project":null,"started_at_secs":4,"excerpt":"A previous prompt"}],"projects":[],"used_vectors":false}"#.utf8)
        XCTAssertNil(try request.decodePage(untagged).items.first?.project)
        XCTAssertThrowsError(try request.decodePage(Data(#"{"items":[],"projects":[],"used_vectors":false,"next_cursor":"again"}"#.utf8)))
        filter.query = String(repeating: "界", count: 86)
        XCTAssertThrowsError(try ComposerHistoryRequest(filter: filter, cursor: nil))
        let existing = row("a", filter.query)
        XCTAssertTrue(filter.available(on: [existing], limit: 25).items.isEmpty)
    }
}
