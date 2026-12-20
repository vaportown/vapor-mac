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
        record.facets["vapor.native_session"] = .object([
            "provider": .string("claude"), "id": .string("11111111-1111-1111-1111-111111111111")
        ])
        return record
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/SessionChapters"))
        return try Data(contentsOf: url)
    }

    func testOnlyHostLabelledFallbacksLoseTheSummaryMark() {
        XCTAssertTrue(SessionChapters.isExcerpt("Excerpt · The build is green."))
        XCTAssertFalse(SessionChapters.isExcerpt("Excerpt reviewed in the guide."))
        XCTAssertFalse(SessionChapters.isExcerpt("Read Excerpt · Chapter 2."))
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

    func testChapterStateIsCheckedBeforeThePage() throws {
        var query = try XCTUnwrap(SessionChapterRequest(task: task(), features: features, local: true))
        query.expand = 1
        var page = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("supplied_digests")) as? [String: Any])
        func read() throws -> SessionChapters? { try query.read(JSONSerialization.data(withJSONObject: page)) }
        page["reason"] = 42
        XCTAssertThrowsError(try read())
        page["reason"] = NSNull()
        XCTAssertNotNil(try read())
        page["state"] = "unknown"
        XCTAssertThrowsError(try read())
        page["state"] = "unavailable"
        page["chapters"] = false
        XCTAssertNil(try read())
        page["state"] = "ready"
        XCTAssertThrowsError(try read())
    }

    /// Both public fixtures come from six synthetic completed turns replayed by Trail 0.6.0.
    /// The Trail ID matches the native conversation on the synthetic task above.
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

    // spec[verify session.timeline.from-trail] spec[verify session.timeline.chapter-reader]
    func testFirstChapterReplyBindsTheObservedConversationBeforeTheTaskFeedCatchesUp() throws {
        var page = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("supplied_digests")) as? [String: Any])
        // Trail hashes the provider and the original UUID bytes. Only the native UUID changes here.
        let first = "claude:82ad9c90e8efc1122ff0194a"
        let other = "claude:d53c150b4c80e41b6f342400"
        let modern = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v1"], host: "fixture-host")
        for host in [features, modern] {
            var request = try XCTUnwrap(SessionChapterRequest(task: task(), features: host, local: true))
            let chapters = try XCTUnwrap(page["chapters"] as? [[String: Any]])
            var collapsed = chapters
            collapsed[0]["turns"] = nil
            page["chapters"] = collapsed
            page["trail_session_id"] = other
            XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: page)))
            page["trail_session_id"] = first
            XCTAssertNotNil(try request.read(JSONSerialization.data(withJSONObject: page)))

            request.expand = 1
            page["chapters"] = chapters
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            XCTAssertEqual(Set(input.keys), ["host_id", "task_id", "session_id", "expand"])
            for trail in [other, "codex:22635b11502532f4bbc60355", "claude:invalid"] {
                page["trail_session_id"] = trail
                XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: page)))
            }
            page["trail_session_id"] = first
            XCTAssertEqual(try request.read(JSONSerialization.data(withJSONObject: page))?.trailSessionID, first)
        }

        var uppercase = task()
        uppercase.facets["vapor.native_session"] = .object([
            "provider": .string("claude"), "id": .string("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
        ])
        var request = try XCTUnwrap(SessionChapterRequest(task: uppercase, features: features, local: true))
        request.expand = 1
        page["trail_session_id"] = "claude:35e6903c627d7354bae52f98" // Lowercase UUID
        XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: page)))
        page["trail_session_id"] = "claude:9a6647e29a943dba158300dd"
        XCTAssertNotNil(try request.read(JSONSerialization.data(withJSONObject: page)))
    }

    // spec[verify session.timeline.from-trail]
    func testOnlyAValidMissionWrapperCanSupplyAMissingNativeConversation() throws {
        var source = task()
        source.facets.removeValue(forKey: "vapor.native_session")
        XCTAssertNil(SessionChapterRequest(task: source, features: features, local: true))
        source.facets["vapor.native_session"] = .object(["provider": .string("claude"), "id": .string("bad")])
        XCTAssertNil(SessionChapterRequest(task: source, features: features, local: true))
        source.facets["vapor.native_session"] = .object(["provider": .string("codex"), "id": .string("11111111-1111-1111-1111-111111111111")])
        XCTAssertNil(SessionChapterRequest(task: source, features: features, local: true))
        let wrapper = "mission-" + String(repeating: "a", count: 32)
        var mission = task(wrapper: wrapper + "x")
        mission.facets.removeValue(forKey: "vapor.native_session")
        XCTAssertNil(SessionChapterRequest(task: mission, features: features, local: true))
        mission = task(wrapper: wrapper)
        mission.facets.removeValue(forKey: "vapor.native_session")
        var request = try XCTUnwrap(SessionChapterRequest(task: mission, features: features, local: true))
        request.expand = 1
        var page = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("indexed_activity")) as? [String: Any])
        page["session_id"] = wrapper
        XCTAssertNotNil(try request.read(JSONSerialization.data(withJSONObject: page)))
        for trail in ["codex:22635b11502532f4bbc60355", "claude:invalid", "claude:" + String(repeating: "A", count: 24)] {
            page["trail_session_id"] = trail
            XCTAssertThrowsError(try request.read(JSONSerialization.data(withJSONObject: page)))
        }
        mission.facets["vapor.native_session"] = .object(["provider": .string("claude"), "id": .string("bad")])
        XCTAssertNil(SessionChapterRequest(task: mission, features: features, local: true))
    }

    // spec[verify summary.reader.recovery] spec[verify summary.reader.disclosure]
    func testAnOpenOriginalRequiresTheSameCertifiedBytesAndMediaInOrder() throws {
        let revision = String(repeating: "1", count: 64)
        let first = ["id": String(repeating: "2", count: 64), "kind": "diagram", "label": "Café"]
        let second = ["id": String(repeating: "3", count: 64), "kind": "image", "label": "Plan"]
        func payload(_ response: String = "Café", exchange: String = "x",
                     version: String? = nil, media: [[String: String]]? = nil) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "host_id": "demo", "task_id": "a", "session_id": "s", "trail_session_id": "t",
                "turn": 1, "exchange_id": exchange, "state": "ready", "response": response,
                "source_revision": version ?? revision, "attachments": media ?? [first, second]
            ] as [String: Any])
        }
        let bytes = try payload()
        let request = try JSONDecoder().decode(OriginalTurnRequest.self, from: bytes)
        let opened = try request.read(bytes)
        XCTAssertTrue(try request.read(payload()).confirms(opened))
        let uncertified = try JSONDecoder().decode(OriginalTurnRequest.Reply.self, from: bytes)
        XCTAssertFalse(uncertified.confirms(opened))
        XCTAssertFalse(opened.confirms(uncertified))
        XCTAssertFalse(uncertified.confirms(uncertified))
        let other = try payload(exchange: "other")
        let otherRequest = try JSONDecoder().decode(OriginalTurnRequest.self, from: other)
        XCTAssertFalse(try otherRequest.read(other).confirms(opened))
        XCTAssertFalse(try request.read(payload("Cafe\u{301}")).confirms(opened))
        XCTAssertFalse(try request.read(payload(version: String(repeating: "4", count: 64))).confirms(opened))
        XCTAssertFalse(try request.read(payload(media: [second, first])).confirms(opened))
        XCTAssertFalse(try request.read(payload(media: [first])).confirms(opened))
        for (field, replacement) in [("label", "Cafe\u{301}"), ("kind", "document"), ("id", revision)] {
            var changed = first
            changed[field] = replacement
            let edited = try request.read(payload(media: [changed, second]))
            XCTAssertFalse(edited.confirms(opened), field)
            XCTAssertFalse(opened.confirms(edited), field)
        }
    }

    func testWrongTurnFailsBeforeDecodingTheReplyOrAttachment() throws {
        var fields: [String: Any] = [
            "host_id": "h", "task_id": "r", "session_id": "s", "trail_session_id": "t", "turn": 1,
            "exchange_id": "Café", "state": "ready", "source_revision": String(repeating: "a", count: 64),
            "response": "See the graph.",
            "attachments": [["id": String(repeating: "b", count: 64), "label": "Graph", "kind": "image"]]
        ]
        func bytes() throws -> Data { try JSONSerialization.data(withJSONObject: fields) }
        let query = try JSONDecoder().decode(OriginalTurnRequest.self, from: bytes())
        let reply = try query.read(bytes())
        let image = try XCTUnwrap(reply.attachments.first)
        fields["response"] = 7
        fields["exchange_id"] = "Cafe\u{301}"
        XCTAssertThrowsError(try query.read(bytes())) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile)
        }
        XCTAssertThrowsError(try query.content(bytes(), for: image, in: reply)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile)
        }
        fields["exchange_id"] = "Café"
        XCTAssertThrowsError(try query.read(bytes())) { XCTAssertTrue($0 is DecodingError) }
        XCTAssertThrowsError(try query.content(bytes(), for: image, in: reply)) { XCTAssertTrue($0 is DecodingError) }
    }

    func testOriginalAndImageRequirePermissionAndTheExactTurnAndRevision() throws {
        let legacy = try XCTUnwrap(SessionChapterRequest(task: task(), features: features, local: true))
        let enabled = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-turn-original-v1"], host: "fixture-host")
        var scope = try XCTUnwrap(SessionChapterRequest(task: task(), features: enabled, local: true))
        scope.expand = 1
        let page = try XCTUnwrap(scope.read(fixture("supplied_digests")))
        let turn = try XCTUnwrap(page.latestTurn)
        XCTAssertNil(legacy.original(turn))
        for status in ["Summary unavailable. Turn failed.", "Summary unavailable. Turn interrupted.",
                       "Summary unavailable. Turn exceeds the size limit."] {
            let failed = SessionChapters.Turn(turn: turn.turn, exchangeID: turn.exchangeID, summary: status)
            XCTAssertTrue(SessionChapters.isStatus(status))
            XCTAssertFalse(SessionChapters.isGenerated(status))
            XCTAssertNil(scope.original(failed, trail: page.trailSessionID))
            XCTAssertTrue(SessionChapters.isGenerated(status + " Details below."))
        }
        XCTAssertFalse(SessionChapters.isGenerated("Excerpt · Build succeeded."))
        XCTAssertFalse(SessionChapters.isGenerated("The first turn has no generated summary."))
        for missing in ["Summary unavailable. Open the original reply.",
                        "Summary unavailable. This turn exceeds the helper fuel limit."] {
            XCTAssertTrue(SessionChapters.isStatus(missing))
            XCTAssertFalse(SessionChapters.isGenerated(missing))
            XCTAssertTrue(SessionChapters.isGenerated(missing + " Details below."))
            let completed = SessionChapters.Turn(turn: turn.turn, exchangeID: turn.exchangeID, summary: missing)
            XCTAssertNotNil(scope.original(completed, trail: page.trailSessionID))
            XCTAssertNil(legacy.original(completed))
            XCTAssertNil(scope.original(completed, trail: "unrelated"))
        }
        XCTAssertNil(scope.original(turn, trail: "unrelated"))
        let query = try XCTUnwrap(scope.original(turn, trail: page.trailSessionID))
        var output = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(query)) as? [String: Any])
        XCTAssertEqual(Set(output.keys), ["host_id", "task_id", "session_id", "trail_session_id", "turn", "exchange_id"])
        output["response"] = "See the architecture."
        let revision = String(repeating: "a", count: 64)
        let imageID = String(repeating: "b", count: 64)
        output["attachments"] = [["id": imageID, "kind": "diagram", "label": "Event flow"]]
        output["source_revision"] = revision
        output["state"] = "ready"
        func data(_ fields: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: fields) }
        var excess = output
        excess["attachments"] = (0..<33).map { ["id": String($0), "kind": "image", "label": "Caption"] }
        XCTAssertThrowsError(try query.read(data(excess)))
        let reply = try query.read(data(output))
        XCTAssertEqual(reply.response, "See the architecture.")
        let item = try XCTUnwrap(reply.attachments.first)
        let input = try query.input(for: item, in: reply)
        let image = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
        XCTAssertEqual(image.count, 8)
        XCTAssertEqual(image["expected_revision"] as? String, revision)
        XCTAssertEqual(image["attachment_id"] as? String, imageID)
        output["kind"] = item.kind
        output["id"] = item.id
        output["media_type"] = "text/vnd.mermaid"
        let graph = "graph LR\n A-->B"
        output["base64"] = Data(graph.utf8).base64EncodedString()
        XCTAssertEqual(try query.content(data(output), for: item, in: reply), .diagramSource(graph))
        for (kind, mediaType, payload, content) in [
            ("image", "image/avif", "item", OriginalTurnRequest.Content.image(Data("item".utf8))),
            ("document", "application/pdf", "%PDF-item", .pdf(Data("%PDF-item".utf8))),
            ("audio", "audio/wav", "RIFF0000WAVE", .media(Data("RIFF0000WAVE".utf8), mime: "audio/wav")),
            ("video", "video/mp4", "0000ftypisom", .media(Data("0000ftypisom".utf8), mime: "video/mp4")),
        ] {
            var record = output
            record["attachments"] = [["id": imageID, "kind": kind, "label": "Preview"]]
            let original = try query.read(data(record))
            let attachment = try XCTUnwrap(original.attachments.first)
            record["kind"] = kind
            record["media_type"] = mediaType
            record["base64"] = Data(payload.utf8).base64EncodedString()
            XCTAssertEqual(try query.content(data(record), for: attachment, in: original), content)
            record["media_type"] = kind == "audio" ? "video/mp4" : "audio/wav"
            XCTAssertThrowsError(try query.content(data(record), for: attachment, in: original))
            record["media_type"] = "text/html"
            XCTAssertThrowsError(try query.content(data(record), for: attachment, in: original))
        }
        for key in ["host_id", "task_id", "session_id", "trail_session_id", "turn", "exchange_id", "state",
                    "source_revision", "id", "kind", "media_type"] {
            var stale = output
            if key == "turn" { stale[key] = 1000 } else { stale[key] = "other" }
            if !["source_revision", "id", "kind", "media_type"].contains(key) {
                XCTAssertThrowsError(try query.read(data(stale)), key)
            }
            XCTAssertThrowsError(try query.content(data(stale), for: item, in: reply), key)
        }
    }
}
