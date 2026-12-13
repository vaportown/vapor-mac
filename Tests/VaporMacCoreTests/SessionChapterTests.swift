// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SessionChapterTests: XCTestCase {
    private let features = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "fixture-host")

    private func task(host: String? = nil, wrapper: String = "fixture-wrapper") -> TaskRecord {
        var record = TaskRecord(id: "fixture-task", prompt: "", title: "", provider: .claude, cwd: "",
            project: "", rexSession: "", sessionId: wrapper, state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
        record.hostId = host
        return record
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/SessionChapters"))
        return try Data(contentsOf: url)
    }

    func testNegotiatesTheLocalHostAndEchoesScope() throws {
        XCTAssertNil(SessionChapterRequest(task: task(), features: features, local: false))
        XCTAssertNil(SessionChapterRequest(task: task(host: "other"), features: features, local: true))
        XCTAssertNil(SessionChapterRequest(task: task(), features: .init(version: "99", features: [], host: "fixture-host"), local: true))
        var request = try XCTUnwrap(SessionChapterRequest(task: task(), features: features, local: true))
        request.expand = 1
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(payload["session_id"] as? String, "fixture-wrapper")
        XCTAssertEqual(payload["expand"] as? Int, 1)
        let supplied = try fixture("supplied_digests")
        let wrong = try XCTUnwrap(SessionChapterRequest(task: task(wrapper: "new-wrapper"), features: features, local: true))
        XCTAssertThrowsError(try wrong.read(supplied))
        XCTAssertNil(try request.read(Data(#"{"state":"unavailable","reason":"withheld"}"#.utf8)))
    }

    /// Both public fixtures come from six synthetic completed turns replayed by Trail 0.6.0.
    func testRealProjectionKeepsActivityDistinctAndPendingTurnsVisible() throws {
        var request = try XCTUnwrap(SessionChapterRequest(task: task(), features: features, local: true))
        request.expand = 1
        let supplied = try XCTUnwrap(request.read(fixture("supplied_digests")))
        XCTAssertEqual(supplied.source, .summaries)
        XCTAssertEqual(supplied.chapters.map(\.first), [1, 3])
        XCTAssertEqual(supplied.chapters.first?.turns?.map(\.turn), [1, 2])
        XCTAssertEqual(supplied.latest?.turn, 3)
        XCTAssertEqual(supplied.pendingFrom, 4)
        let recorded = try XCTUnwrap(request.read(fixture("indexed_activity")))
        XCTAssertEqual(recorded.source, .activity)
        XCTAssertEqual(recorded.chapters.first?.turns?.count, 6)
        XCTAssertNil(recorded.latest)
    }

    func testMalformedRangesOrWrongHostNeverRender() throws {
        let request = try XCTUnwrap(SessionChapterRequest(task: task(), features: features, local: true))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("supplied_digests")) as? [String: Any])
        object["host_id"] = "other"
        XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: object)))
        object["host_id"] = "fixture-host"
        object["chapters"] = [["first_turn": 4, "last_turn": 1, "summary": "invalid"]]
        XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: object)))
    }

    // spec[verify session.timeline.chapter-reader] spec[verify session.summary.generated+2]
    func testExpandingCurrentChapterKeepsTheLatestTurnSeparateAndShowsItOnce() throws {
        var request = try XCTUnwrap(SessionChapterRequest(task: task(), features: features, local: true))
        request.expand = 3
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("supplied_digests")) as? [String: Any])
        var chapters = try XCTUnwrap(body["chapters"] as? [[String: Any]])
        chapters[0]["turns"] = nil
        chapters[1]["title"] = "Release checks"
        chapters[1]["last_turn"] = 4
        chapters[1]["turns"] = [["turn": 3, "exchange_id": "e3", "summary": "Checked the archive."],
                                ["turn": 4, "exchange_id": "e4", "summary": "Updated the release notes."]]
        body["chapters"] = chapters
        body["latest_turn"] = nil
        body["pending_from"] = 5
        body["pending_turn"] = ["turn": 5, "exchange_id": "e5", "request": "Check the signature.", "response": "It matches."]
        let page = try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: body)))
        let current = try XCTUnwrap(page.current)
        XCTAssertEqual(current.title, "Release checks")
        XCTAssertEqual(page.expandedTurns(for: current).map(\.turn), [3])
        XCTAssertEqual(page.latestTurn?.summary, "Updated the release notes.")
        XCTAssertEqual(page.pendingTurn?.request, "Check the signature.")
        body["pending_from"] = 6
        XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: body)))
    }

    func testOnlyTheRequestedChapterExpandsAndEveryTurnAppearsOnce() throws {
        var request = try XCTUnwrap(SessionChapterRequest(task: task(), features: features, local: true))
        let valid = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("supplied_digests")) as? [String: Any])
        request.expand = 3
        XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: valid)))
        request.expand = 1
        func rejects(_ mutate: (inout [String: Any], inout [[String: Any]]) -> Void) throws {
            var body = valid
            var chapters = try XCTUnwrap(body["chapters"] as? [[String: Any]])
            mutate(&body, &chapters)
            body["chapters"] = chapters
            XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: body)))
        }
        try rejects { _, chapters in chapters[0]["turns"] = [] }
        try rejects { _, chapters in chapters[1]["first_turn"] = 4; chapters[1]["last_turn"] = 4 }
        try rejects { body, _ in body["pending_from"] = 5 }
        try rejects { body, _ in body["latest_turn"] = NSNull() }
        var duplicate = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("indexed_activity")) as? [String: Any])
        duplicate["latest_turn"] = ["turn": 6, "exchange_id": "e6", "summary": "duplicate"]
        XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: duplicate)))
    }
}
