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

    func testPromptCursorResetsForByteDistinctQueriesAndProjects() {
        var first = ComposerHistoryFilter()
        first.query = "café"
        first.project = "café"
        var edited = first
        XCTAssertEqual(first, edited)
        edited.query = "cafe\u{301}"
        XCTAssertNotEqual(first, edited)
        edited.query = first.query
        edited.project = "cafe\u{301}"
        XCTAssertNotEqual(first, edited)
    }

    func testMeaningSearchRequiresAnExplicitNonemptyRequestAndMatchingHostReceipt() throws {
        var filter = ComposerHistoryFilter()
        filter.query = "similar words"
        func payload(_ request: ComposerHistoryRequest) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        }
        let lexical = try ComposerHistoryRequest(filter: filter, cursor: nil)
        XCTAssertNil(try payload(lexical)["hybrid"])
        let semantic = Data(#"{"items":[],"projects":[],"used_vectors":true}"#.utf8)
        XCTAssertThrowsError(try lexical.decodePage(semantic))
        filter.similarMeaning = true
        let requested = try ComposerHistoryRequest(filter: filter, cursor: nil)
        XCTAssertEqual(try payload(requested)["hybrid"] as? Bool, true)
        XCTAssertTrue(try requested.decodePage(semantic).usedVectors)
        XCTAssertFalse(try requested.decodePage(Data(#"{"items":[],"projects":[],"used_vectors":false}"#.utf8)).usedVectors)
        filter.query = "   "
        XCTAssertNil(try payload(ComposerHistoryRequest(filter: filter, cursor: nil))["hybrid"])
    }

    func testPreparationUsesBoundedReceiptsAndStopsWithoutProgress() throws {
        func decode(_ json: String) throws -> ComposerSearchPreparation {
            try ComposerSearchPreparation(response: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#"{"status":"ready","examined":8,"embedded":6}"#), .embedded(6))
        XCTAssertEqual(try decode(#"{"status":"ready","examined":8,"embedded":0}"#), .changed)
        XCTAssertEqual(try decode(#"{"status":"current","examined":0,"embedded":0}"#), .current)
        XCTAssertEqual(try decode(#"{"status":"deferred_power","embedded":0}"#), .deferredPower)
        XCTAssertThrowsError(try decode(#"{"status":"ready","examined":8,"embedded":9}"#))
        XCTAssertThrowsError(try decode(#"{"status":"ready","examined":9,"embedded":9}"#))
        XCTAssertThrowsError(try decode(#"{"status":"future","embedded":0}"#))
    }

    func testLocalHistoryHasStableRowKeysWhenTwoHostsReturnTheSameSessionID() {
        var a = row("same", "First")
        var b = row("same", "Second")
        a.hostId = "caf\u{e9}"
        b.hostId = "cafe\u{301}"
        let filter = ComposerHistoryFilter()
        let first = filter.available(on: [a, b], limit: 25).items
        let moved = filter.available(on: [b, a], limit: 25).items
        XCTAssertEqual(first, moved)
        XCTAssertEqual(Set(first.map(\.id)), [a.hostIdentity, b.hostIdentity])
        XCTAssertEqual(first.map(\.sessionID), ["same", "same"])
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
