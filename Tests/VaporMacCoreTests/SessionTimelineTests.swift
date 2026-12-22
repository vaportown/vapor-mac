// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SessionTimelineTests: XCTestCase {
    private typealias Object = [String: Any]
    private let current = "codex:be091036101ef54cb90cfb22"
    private let previous = "claude:82ad9c90e8efc1122ff0194a"
    private var fixtures: [String: Object] = [:]

    private func request(supported: Bool = true, wrapper: String? = "wrapper") throws -> SessionChapterRequest {
        var task = TaskRecord(id: "task", prompt: "Check the sample", title: "", provider: .codex, cwd: "",
                              project: "", rexSession: "", sessionId: wrapper, state: .working, headline: "",
                              createdAtSecs: 1, updatedAtSecs: 2, hostId: "desk")
        task.facets["vapor.native_session"] = .object([
            "provider": .string("codex"), "id": .string("22222222-2222-2222-2222-222222222222")
        ])
        var features = ["history-chapters-v1", "history-turn-original-v1"]
        if supported { features.append("history-session-timeline-v1") }
        return try XCTUnwrap(SessionChapterRequest(task: task,
            features: DaemonFeatures(version: nil, features: features, host: "desk"), local: true))
    }

    /// Shared with vapor-proto. The two sources both start at turn one.
    private func entry(_ name: String, in sample: String = "session-timeline-v1") throws -> Object {
        // Read each document once per test. Mutations work on dictionary copies.
        if fixtures[sample] == nil {
            let file = try XCTUnwrap(Bundle.module.url(forResource: sample, withExtension: "json",
                                                       subdirectory: "Fixtures/SessionChapters"))
            fixtures[sample] = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
        }
        return try XCTUnwrap(fixtures[sample]?[name] as? Object)
    }

    private func data(_ object: Object, sorted: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: sorted ? [.sortedKeys] : [])
    }

    private func assertWire(_ query: SessionChapterRequest, _ name: String) throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(query)) as? Object)
        XCTAssertEqual(try data(object, sorted: true), try data(entry(name), sorted: true))
    }

    // spec[verify session.live.revocation] spec[verify session.timeline.one-across-harnesses]
    func testLocalVisitIncludesInstructionAndWorkflowButExcludesRenamesAndProgress() throws {
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-timeline-v1",
            "history-session-summaries-v2"], host: "desk")
        func selection(_ prompt: String = "Check café", cwd: String = "/example", origin: TaskOrigin? = nil,
                       title: String = "First", updated: UInt64 = 1,
                       extra: [String: JSONValue] = [:]) throws -> (SessionChapterRequest, SessionSummaryRequest.Selection) {
            var task = TaskRecord(id: "task", prompt: prompt, title: title, provider: .codex, cwd: cwd, project: "project",
                                  rexSession: "", sessionId: "wrapper", state: .working, headline: "Step \(updated)",
                                  createdAtSecs: 1, updatedAtSecs: updated, hostId: "desk", origin: origin)
            task.facets = extra
            task.facets["vapor.native_session"] = .object([
                "provider": .string("codex"), "id": .string("22222222-2222-2222-2222-222222222222")
            ])
            let detail = try XCTUnwrap(SessionChapterRequest(task: task, features: features, local: true))
            return (detail, try XCTUnwrap(SessionSummaryRequest.Selection(task, host: "desk")))
        }
        let base = try selection()
        let wire = JSONEncoder()
        wire.outputFormatting = .sortedKeys
        for changed in [try selection("Check cafe\u{301}"), try selection(cwd: "/new"), try selection(origin: .terminal),
                        try selection(extra: ["vapor.mission": .string("m1")]),
                        try selection(extra: ["vapor.workflow": .object(["pass": .int(2)])]),
                        try selection(extra: ["vapor.resume": .object(["route": .string("another")])])] {
            XCTAssertNotEqual(changed.0, base.0)
            XCTAssertNotEqual(changed.1, base.1)
            try assertWire(changed.0.localHistory(expanding: nil), "query")
            XCTAssertEqual(try wire.encode(changed.1), try wire.encode(base.1))
        }
        XCTAssertEqual(try selection(title: "Renamed", updated: 2).0, base.0)
        XCTAssertEqual(try selection(origin: .dispatch, extra: ["progress": .int(90)]).1, base.1)
        let old = try selection(extra: ["vapor.resume": .object(["id": .string("first"), "step": .int(1)])])
        let new = try selection(extra: ["vapor.resume": .object([
            "step": .int(1), "id": .string("second"), "account_id": .string("local")])])
        XCTAssertEqual(old.0, new.0)
        XCTAssertNotEqual(old.0, try selection(extra: ["vapor.resume": .object(["step": .int(2)])]).0)
    }

    // The packaged host switched between two synthetic Claude accounts inside
    // one terminal wrapper. Both sides have one turn and identical counters.
    // spec[verify session.timeline.one-across-harnesses]
    func testAccountSwitchWithinOneProviderPreservesTwoDistinctFirstTurns() throws {
        func payload(_ name: String) throws -> Data { try data(entry(name, in: "same-provider-switch"), sorted: true) }
        let task = try JSONDecoder().decode(TaskRecord.self, from: payload("task"))
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-timeline-v1"],
                                      host: "fixture-host")
        let base = try XCTUnwrap(SessionChapterRequest(task: task, features: features, local: true))
        let overview = try base.localHistory(expanding: nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(try encoder.encode(overview), try payload("query"))
        let history = try XCTUnwrap(overview.read(payload("reply")))
        let prior = try XCTUnwrap(history.earlier?.first)
        XCTAssertEqual(history.currentProvider, .claude)
        XCTAssertEqual(history.source, .activity)
        XCTAssertEqual(prior.source, .activity)
        XCTAssertEqual(SessionChapters.Earlier.provider(prior.trail), history.currentProvider)
        XCTAssertNotEqual(prior.trail, history.trailSessionID)
        let request = try base.localHistory(expanding: .init(1, earlier: prior.trail))
        XCTAssertEqual(try encoder.encode(request), try payload("expand_query"))
        let expanded = try XCTUnwrap(request.read(payload("expanded")))
        let turn = try XCTUnwrap(expanded.earlier?.first?.chapters.first?.turns?.first)
        let active = try XCTUnwrap(expanded.latestTurn)
        XCTAssertEqual(turn.turn, active.turn)
        XCTAssertEqual(turn.summary, active.summary)
        XCTAssertNotEqual(turn.exchangeID, active.exchangeID)
        XCTAssertNil(expanded.chapters.first?.turns)
    }

    // spec[verify session.timeline.one-across-harnesses]
    func testLocalTimelineAndExpansionMatchTheHostFixture() throws {
        let base = try request()
        let overview = try base.localHistory(expanding: nil)
        try assertWire(overview, "query")
        let page = try XCTUnwrap(overview.read(data(entry("reply"))))
        let earlier = try XCTUnwrap(page.earlier?.first)
        XCTAssertEqual(earlier.trail, previous)
        XCTAssertEqual(earlier.name, "Claude")
        XCTAssertEqual(page.trailSessionID, current)
        XCTAssertEqual(page.current?.first, 1)
        XCTAssertEqual(earlier.chapters.first?.first, 1)
        XCTAssertEqual(page.latestTurn?.summary, "Restored both lines.")
        let query = try base.localHistory(expanding: .init(1, earlier: earlier.trail))
        try assertWire(query, "expand_query")
        let expanded = try XCTUnwrap(query.read(data(entry("expanded"))))
        let turns = try XCTUnwrap(expanded.earlier?.first?.chapters.first?.turns)
        XCTAssertEqual(turns.map(\.summary), ["Checked the sample.", "Found two missing lines."])
        XCTAssertNil(expanded.chapters.first?.turns)
        XCTAssertNotNil(base.original(try XCTUnwrap(expanded.latestTurn), trail: current))
        XCTAssertNil(base.original(turns[0], trail: previous))
        XCTAssertNil(query.original(turns[0]))
        let shared = try SharedChapterHistory(expanded, prompt: "Check the sample")
        let phone = String(decoding: try JSONEncoder().encode(shared), as: UTF8.self)
        XCTAssertFalse(phone.contains("two missing lines"))
        XCTAssertFalse(phone.contains("Two lines were missing"))
        XCTAssertTrue(phone.contains("Restored both lines."))
    }

    // spec[verify session.timeline.one-across-harnesses]
    func testAnOlderHostOrASeparateReaderCannotAcquireAnEarlierSource() throws {
        var legacy = try entry("reply")
        legacy["earlier"] = nil
        for query in [try request(), try request(supported: false).localHistory(expanding: nil),
                      try request(wrapper: nil).localHistory(expanding: nil)] {
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(query)) as? Object)
            XCTAssertNil(encoded["timeline"])
            XCTAssertNil(encoded["earlier"])
            legacy["session_id"] = query.sessionID
            XCTAssertNotNil(try query.read(data(legacy)))
            legacy["earlier"] = try entry("reply")["earlier"]
            XCTAssertThrowsError(try query.read(data(legacy)))
            legacy["earlier"] = nil
        }
        XCTAssertThrowsError(try request(supported: false).localHistory(expanding: .init(1, earlier: previous)))
        XCTAssertThrowsError(try request(wrapper: nil).localHistory(expanding: .init(1, earlier: previous)))
        XCTAssertThrowsError(try request().localHistory(expanding: .init(1, earlier: current)))
        XCTAssertThrowsError(try request().localHistory(expanding: .init(8193, earlier: previous)))
    }

    func testAnExpansionCannotJumpToAnotherSourceOrReuseAWithdrawnSelection() throws {
        let base = try request()
        for reason in ["reader_busy", "host_unavailable"] {
            let slow = try data(["state": "unavailable", "reason": reason])
            XCTAssertNil(try base.localHistory(expanding: nil).read(slow))
            XCTAssertNil(try base.localHistory(expanding: .init(1)).read(slow))
            XCTAssertThrowsError(try base.localHistory(expanding: .init(1, earlier: previous)).read(slow)) { error in
                guard case SessionChapterRequest.ReadFailure.earlierBusy = error else { return XCTFail("\(error)") }
            }
        }
        let opened = try data(entry("expanded"))
        for choice: SessionChapterPosition? in [nil, .init(1), .init(2, earlier: previous),
                                                 .init(1, earlier: "claude:000000000000000000000000")] {
            let query = try base.localHistory(expanding: choice)
            XCTAssertThrowsError(try query.read(opened))
        }
        let query = try base.localHistory(expanding: .init(1, earlier: previous))
        XCTAssertThrowsError(try query.read(data(entry("reply"))))
        XCTAssertThrowsError(try query.read(data(entry("withdrawn")))) { error in
            guard case SessionChapterRequest.ReadFailure.conversationChanged = error else { return XCTFail("\(error)") }
        }
        var changed = try entry("expanded")
        changed["trail_session_id"] = previous
        XCTAssertThrowsError(try query.read(data(changed)))
    }

    func testTheWholePageRejectsDuplicateMalformedAndOversizeHistory() throws {
        let query = try request().localHistory(expanding: nil)
        var overview = try entry("reply")
        let row = try XCTUnwrap((overview["earlier"] as? [Object])?.first)
        func check(_ rows: [Object]?, file: StaticString = #filePath, line: UInt = #line) throws {
            overview["earlier"] = rows
            XCTAssertThrowsError(try query.read(data(overview)), file: file, line: line)
        }
        try check(nil)
        try check([row, row])
        for id in [current, previous.uppercased(), "other:000000000000000000000000", "codex:bad"] {
            try check([row.merging(["trail_session_id": id]) { _, value in value }])
        }
        try check([row.merging(["pending_turn": ["response": "private"]]) { _, value in value }])
        try check([row.merging(["latest_turn": NSNull()]) { _, value in value }])
        try check([row.merging(["chapters": []]) { _, value in value }])
        let rows = (0..<5).map { index in
            row.merging(["trail_session_id": "claude:" + String(repeating: "\(index)", count: 24)]) { _, new in new }
        }
        try check(rows)
        // Build the large wire fixtures from one encoded string. Repeatedly
        // bridging 128 copies through Foundation costs more than reading them.
        func long(_ count: Int, summary: String) throws -> Data {
            let latest: Object = ["turn": count, "exchange_id": "e", "summary": "End"]
            let token = "__earlier_chapters__"
            overview["earlier"] = [row.merging(["chapters": token, "latest_turn": latest]) { _, new in new }]
            var wire = try data(overview)
            let range = try XCTUnwrap(wire.range(of: JSONEncoder().encode(token)))
            let value = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
            let chapters = (1...count).map { #"{"first_turn":\#($0),"last_turn":\#($0),"summary":\#(value)}"# }
            wire.replaceSubrange(range, with: ("[" + chapters.joined(separator: ",") + "]").utf8)
            return wire
        }
        let tooMany = try long(129, summary: "short")
        XCTAssertThrowsError(try query.read(tooMany))
        let tooLarge = try long(128, summary: String(repeating: "a", count: 2048))
        XCTAssertThrowsError(try query.read(tooLarge))
        // The UTF-8 text fits by itself. JSON escaping and keys do not.
        let escaped = try long(128, summary: String(repeating: "\u{1}", count: 360))
        XCTAssertGreaterThan(escaped.count, 256 * 1024)
        XCTAssertThrowsError(try query.read(escaped))
        let valid = try query.read(long(128, summary: "short"))
        XCTAssertEqual(valid?.earlier?.first?.chapters.count, 128)
        overview["earlier"] = []
        XCTAssertNotNil(try query.read(data(overview)))
    }
}
