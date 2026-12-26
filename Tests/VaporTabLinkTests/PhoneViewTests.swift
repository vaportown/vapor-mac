// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporTabLink
import XCTest

final class PhoneViewTests: XCTestCase {
    typealias Session = PhoneSessions

    // Rendered by the paired host test in vapord from the comparison sample.
    private let example = #"{"version":1,"session":"a","started":7,"panels":[{"scope":"session","revision":3,"title":"Page weight","result":"Build 42","pinned":true,"at":42,"finding":"1 >200 KiB · 1 missing","unit":"KiB","above":200,"filtered":false,"bars":true,"kept":[],"rows":[{"id":"search","label":"Search","note":"Waiting for the build","previous":92,"current":null},{"id":"docs","label":"Guide","note":"Includes the index","previous":190,"current":232},{"id":"home","label":"Home","note":"","previous":114,"current":102}]}]}"#
    private let choices = #"{"scope":"mission","revision":3,"title":"Release notes","result":"Draft 2","pinned":false,"at":2,"finding":"1 kept of 2","unit":null,"above":null,"filtered":true,"bars":false,"kept":["short"],"rows":[{"id":"short","label":"Short version","note":"Lead with the reply","previous":null,"current":null},{"id":"long","label":"Long version","note":"Include the example","previous":null,"current":null}]}"#

    private func read(_ views: String?, list: Bool = false) throws -> Session.Board {
        let attachment = views.map { ",\"views\":\($0)" } ?? ""
        let body = """
        {"host":"mac","sessions":[{"id":"a","title":"Write notes","client":"Codex","status":"working",
          "summary":"Writing notes","started":7,"updated":12,"review":false}],"chapters":[],
          "moments":\(list ? "[]" : #"[{"at":13,"kind":"said","text":"Hello"}]"#)\(attachment)}
        """
        let request = Session.Request.snapshot(session: list ? nil : "a")
        let result = try request.response(Data(body.utf8), host: "mac")
        guard case let .board(board) = result else { throw Session.Failure.invalid }
        // The Mac encodes this board again before sending it to the phone.
        return try JSONDecoder().decode(Session.Board.self, from: JSONEncoder().encode(board))
    }

    // spec[verify session.live.phone]
    func testComparisonUsesHostOrderAndFilterKeepsMissingAndDropsZero() throws {
        let board = try read(example.replacingOccurrences(of: "102", with: "0"))
        let panel = try XCTUnwrap(board.panels.first)
        XCTAssertTrue(panel.pinned)
        XCTAssertEqual(panel.rows.map(\.id), ["search", "docs", "home"])
        XCTAssertEqual(panel.display(filtered: true, byName: true).map(\.id), ["docs", "search"])
        XCTAssertNil(panel.rows.first?.current)
        XCTAssertEqual(panel.rows.last?.current, 0)
        XCTAssertEqual(panel.rows.first?.note, "Waiting for the build")
        XCTAssertEqual(board.moments.first?.text, "Hello")
    }

    func testMissionAndSessionHaveSeparateFiltersAndSelection() throws {
        let packet = String(example.dropLast(2)) + "," + choices + "]}"
        let board = try read(packet)
        XCTAssertEqual(board.panels.map(\.scope), [.session, .mission])
        let mission = try XCTUnwrap(board.panels.last)
        XCTAssertEqual(mission.display(filtered: mission.filtered, byName: false).map(\.id), ["short"])
        XCTAssertEqual(mission.display(filtered: false, byName: true).map(\.id), ["long", "short"])
        XCTAssertThrowsError(try read(packet, list: true))
    }

    func testUnusableViewsCannotHideTheReplyOrCrossSessions() throws {
        for packet in [
            nil, "{}", example.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
            example.replacingOccurrences(of: #""started":7"#, with: #""started":8"#),
            example.replacingOccurrences(of: #""session":"a""#, with: #""session":"b""#),
            example.replacingOccurrences(of: "docs", with: "home"),
            example.replacingOccurrences(of: "232", with: "1000000000"),
            example.replacingOccurrences(of: "Guide", with: #"Gu\u202eide"#),
        ] {
            let board = try read(packet)
            XCTAssertTrue(board.panels.isEmpty)
            XCTAssertEqual(board.moments.first?.text, "Hello")
        }
    }
}
