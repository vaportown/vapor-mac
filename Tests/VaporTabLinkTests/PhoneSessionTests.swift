// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import Foundation
import VaporTabLink
import XCTest

final class PhoneSessionTests: XCTestCase {
    typealias Session = PhoneSessions

    private func fixture(idle: Bool, steer: Bool = false, answer: String = "Hello") throws -> Session.Board {
        let value = """
        {"host":"mac","sessions":[{"id":"a","title":"Write notes","client":"Codex","status":"working",
          "summary":"Writing notes","started":7,"updated":12,"review":false}],"chapters":[],
          "moments":[{"at":13,"kind":"said","text":"\(answer)"}],
          "offer":{"prompt_revision":12,"idle":\(idle),"steer_turn":\(steer ? "\"turn\"" : "null"),
            "target":{"subject":{"host_id":"mac","task_id":"a","session_id":"live","created_at_secs":7},
              "instance":"wrapper","generation":"original"}}}
        """
        return try JSONDecoder().decode(Session.Board.self, from: Data(value.utf8))
    }

    // spec[verify session.live.phone]
    func testAReplyBelongsToTheDestinationShownWhenItWasReviewed() throws {
        let board = try fixture(idle: false, steer: true)
        let start = try XCTUnwrap(board.sessions.first)
        let bytes = try JSONEncoder().encode(start)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        func row(_ edits: [String: Any]) throws -> Session.Row {
            let changed = fields.merging(edits) { _, value in value }
            return try JSONDecoder().decode(Session.Row.self, from: JSONSerialization.data(withJSONObject: changed))
        }
        func target(_ edits: [String: Any]) throws -> Session.ReplyTarget? {
            Session.ReplyTarget(row: try row(edits), offer: board.offer)
        }
        let a = try XCTUnwrap(target(["branch": "café"]))
        let b = try XCTUnwrap(target(["branch": "b"]))
        XCTAssertFalse(a.matches(b))
        XCTAssertFalse(a.matches(try target(["branch": "cafe\u{301}"])))
        XCTAssertFalse(b.matches(nil))
        XCTAssertFalse(b.matches(try target([:])))
        for field in ["id", "title", "client", "effort", "model"] {
            XCTAssertFalse(b.matches(try target([field: "changed", "branch": "b"])), field)
        }
        XCTAssertNil(try target(["started": 8]))
        XCTAssertNil(try target(["review": true]))
        XCTAssertTrue(b.matches(try target(["branch": "b", "updated": 13, "status": "needs_you",
                                            "summary": "More output"])))
        let next = try fixture(idle: true)
        XCTAssertFalse(b.matches(Session.ReplyTarget(row: b.row, offer: next.offer)))
    }

    // spec[verify session.live.phone] spec[verify session.live.retry]
    @MainActor func testQueuedReviewBelongsToOneDraftAndReceipt() throws {
        let offer = try XCTUnwrap(fixture(idle: false, steer: true).offer)
        let first = try XCTUnwrap(Session.Input(offer: offer, timing: .queue, text: "Same words"))
        let next = try XCTUnwrap(Session.Input(offer: offer, timing: .queue, text: first.text))
        let editor = Session.Editor()
        func receive(_ input: Session.Input, _ phase: String) throws {
            let value = #"{"request_id":"\#(input.request_id)","phase":"\#(phase)"}"#
            editor.receive(try JSONDecoder().decode(Session.Receipt.self, from: Data(value.utf8)), for: input.key)
        }

        editor.draft.text = first.text
        let old = editor.presentation
        editor.draft.text += " changed"
        editor.draft.text = first.text
        XCTAssertFalse(editor.accepts(old))
        let current = editor.presentation
        XCTAssertTrue(editor.accepts(current))
        XCTAssertFalse(Session.Editor().accepts(current))
        editor.begin(first)
        XCTAssertFalse(editor.accepts(current))
        XCTAssertNil(editor.pendingKey(editor.presentation, cancel: true))
        try receive(first, "queued")
        let review = editor.presentation
        XCTAssertEqual(editor.pendingKey(review, cancel: true), first.key)
        editor.sending = true
        XCTAssertNil(editor.pendingKey(review, cancel: true))
        editor.sending = false
        editor.receive(nil, for: first.key)
        try receive(first, "queued")
        XCTAssertEqual(editor.pendingKey(review, cancel: true), first.key)
        try receive(first, "outcome_unknown")
        XCTAssertNil(editor.pendingKey(review, cancel: true))
        XCTAssertNil(editor.pendingKey(editor.presentation, cancel: true))
        try receive(first, "cancelled")
        editor.begin(next)
        try receive(next, "queued")
        XCTAssertNil(editor.pendingKey(review, cancel: true))
        XCTAssertNil(editor.pendingKey(review, cancel: false))
        XCTAssertEqual(editor.pendingKey(editor.presentation, cancel: true), next.key)
    }

    // spec[verify session.live.retry]
    @MainActor func testDiscardKeepsTheLastUnconfirmedDraftIfWritingFails() throws {
        let editor = Session.Editor()
        let input = try XCTUnwrap(Session.Input(offer: XCTUnwrap(fixture(idle: true).offer),
                                                 timing: .reply, text: "Keep these words"))
        editor.draft.text = input.text
        editor.begin(input)
        let sending = editor.presentation
        for _ in 0...ReplyChecks.seconds.count { editor.receive(nil, for: input.key) }
        let review = editor.presentation
        XCTAssertEqual(review.delivery, .unconfirmed)
        XCTAssertFalse(editor.discard(sending) { _ in XCTFail(); return true })
        XCTAssertFalse(editor.discard(review) { _ in false })
        XCTAssertEqual(editor.presentation, review)
        XCTAssertEqual(editor.draft.key, input.key)
        XCTAssertEqual(editor.draft.text, input.text)
        XCTAssertTrue(editor.discard(review) { fresh in
            XCTAssertNil(fresh.key)
            XCTAssertTrue(fresh.text.isEmpty)
            return true
        })
        XCTAssertEqual(editor.delivery, .idle)
        editor.draft.text = "New reply"
        XCTAssertFalse(editor.discard(review) { _ in XCTFail(); return true })
        XCTAssertEqual(editor.draft.text, "New reply")
    }

    // spec[verify session.live.phone]
    func testDetailKeepsLongAnswerAndSessionIdentity() throws {
        let board = try fixture(idle: true, answer: String(repeating: "文", count: 180000))
        XCTAssertTrue(board.matches(host: "mac", row: board.sessions.first))
        XCTAssertFalse(board.matches(host: "another", row: board.sessions.first))
        XCTAssertFalse(board.matches(host: "mac", row: nil))
        let data = try JSONEncoder().encode(board)
        let request = Session.Request.snapshot(session: "a")
        guard case let .board(loaded) = try request.response(data, host: "mac") else { return XCTFail() }
        XCTAssertEqual(loaded.moments[0].text.utf8.count, 540000)
        XCTAssertThrowsError(try Session.Request.snapshot(session: "b").response(data, host: "mac"))
        XCTAssertThrowsError(try Session.Request.snapshot(session: nil).response(data, host: "mac"))
    }

    // spec[verify session.live.phone] spec[verify ui.layout.built-in]
    func testOlderHostAttachmentsStayOutOfTheConversationAndReply() throws {
        let expected = try fixture(idle: true)
        let encoded = try JSONEncoder().encode(expected)
        var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let previous = #"{"version":1,"session":"a","started":7,"panels":[{"scope":"session","title":"Notes","result":"Draft","finding":"Empty","revision":1,"at":1,"filtered":false,"bars":false,"pinned":false,"kept":[],"rows":[]}]}"#
        let request = Session.Request.snapshot(session: "a")
        for attachment in [previous, #"{"panels":"invalid"}"#] {
            snapshot["views"] = try JSONSerialization.jsonObject(with: Data(attachment.utf8))
            let data = try JSONSerialization.data(withJSONObject: snapshot)
            guard case let .board(board) = try request.response(data, host: "mac") else { return XCTFail() }
            XCTAssertEqual(board, expected)
            let forwarded = try JSONEncoder().encode(board)
            XCTAssertNil(try XCTUnwrap(JSONSerialization.jsonObject(with: forwarded) as? [String: Any])["views"])
            XCTAssertThrowsError(try Session.Request.snapshot(session: nil).response(data, host: "mac"))
            XCTAssertThrowsError(try request.response(data, host: "other"))
        }
    }

    // spec[verify session.timeline.composer]
    func testReplyCorrectionAndDeliveryUseTheOriginalTurn() throws {
        let idle = try XCTUnwrap(fixture(idle: true).offer)
        let busy = try XCTUnwrap(fixture(idle: false).offer)
        let offered = try XCTUnwrap(fixture(idle: false, steer: true).offer)
        XCTAssertEqual(idle.timings, [.reply])
        XCTAssertEqual(busy.timings, [.queue])
        XCTAssertNil(Session.Input(offer: busy, timing: .steer, text: "Read this"))
        XCTAssertNil(Session.Input(offer: busy, timing: .reply, text: "Read this"))
        let correction = try XCTUnwrap(Session.Input(offer: offered, timing: .steer, text: "Use the first one"))
        XCTAssertEqual(correction.steer_turn, "turn")
        XCTAssertEqual(correction.request_id.count, 32)
        let request = Session.Request.send(correction)
        XCTAssertThrowsError(try request.command(host: "wrong"))
        let call = try request.command(host: "mac")
        XCTAssertEqual(call.arguments, ["sessions", "input", "send", "--stdin"])
        XCTAssertEqual(try JSONDecoder().decode(Session.Input.self, from: call.input), correction)
        let status = try Session.Request.status(correction.key).command(host: "mac")
        let cancel = try Session.Request.cancel(correction.key).command(host: "mac")
        XCTAssertEqual(try JSONDecoder().decode(Session.Key.self, from: status.input), correction.key)
        XCTAssertEqual(try JSONDecoder().decode(Session.Key.self, from: cancel.input), correction.key)
        let badReceipt = Data(#"{"request_id":"another","phase":"submitted"}"#.utf8)
        XCTAssertThrowsError(try request.response(badReceipt, host: "mac"))
        XCTAssertThrowsError(try Session.Request.cancel(correction.key).response(badReceipt, host: "mac"))
    }

    // spec[verify session.live.phone] spec[verify session.live.retry]
    @MainActor func testSlowReplyKeepsItsKeyUntilTheSelectedSessionConfirms() async throws {
        let editor = Session.Editor()
        let input = try XCTUnwrap(Session.Input(offer: XCTUnwrap(fixture(idle: true).offer),
                                                 timing: .reply, text: "Keep the first example"))
        editor.draft.text = input.text
        editor.begin(input)
        XCTAssertFalse(editor.canEdit)
        XCTAssertEqual(editor.delivery, .sending)
        func response(_ phase: String, id: String? = nil) throws -> Session.Receipt {
            let json = #"{"request_id":"\#(id ?? input.request_id)","phase":"\#(phase)"}"#
            return try JSONDecoder().decode(Session.Receipt.self, from: Data(json.utf8))
        }
        editor.receive(try response("queued"), for: input.key)
        XCTAssertEqual(editor.delivery, .waiting)
        editor.receive(nil, for: input.key)
        editor.receive(try response("submitted", id: "other"), for: input.key)
        XCTAssertEqual(editor.draft.phase, .queued, "Only a receipt for this reply can remove Cancel")
        XCTAssertEqual(editor.delivery, .waiting)
        for _ in 0..<20 { editor.receive(try response("queued"), for: input.key) }
        editor.receive(try response("outcome_unknown"), for: input.key)
        editor.receive(try response("submitted", id: "other"), for: input.key)
        editor.receive(nil, for: input.key)
        XCTAssertEqual(editor.delivery, .confirming)
        XCTAssertEqual(editor.draft.key, input.key)
        XCTAssertEqual(editor.draft.text, input.text)
        XCTAssertFalse(editor.canEdit)
        editor.receive(try response("submitted"), for: input.key)
        XCTAssertEqual(editor.delivery, .submitted)
        XCTAssertTrue(editor.canEdit)
        XCTAssertNil(editor.draft.key)
        XCTAssertTrue(editor.draft.text.isEmpty)
        editor.draft.text = "Another reply"
        editor.receive(try response("submitted"), for: input.key)
        XCTAssertEqual(editor.draft.text, "Another reply")
    }

    // spec[verify session.live.outcome]
    @MainActor func testOnlyConsecutiveMissesCanTimeOutAKnownQueue() async throws {
        let editor = Session.Editor()
        let input = try XCTUnwrap(Session.Input(offer: XCTUnwrap(fixture(idle: false).offer),
                                                 timing: .queue, text: "Check this later"))
        editor.draft.text = input.text
        editor.begin(input)
        let json = #"{"request_id":"\#(input.request_id)","phase":"queued"}"#
        let queued = try JSONDecoder().decode(Session.Receipt.self, from: Data(json.utf8))
        for _ in 0..<2 {
            editor.receive(queued, for: input.key)
            for _ in 0..<12 { editor.receive(nil, for: input.key) }
            XCTAssertEqual(editor.delivery, .queued)
        }
        for _ in 0..<12 { editor.receive(nil, for: input.key) }
        XCTAssertEqual(editor.delivery, .unconfirmed)
        XCTAssertNil(editor.nextCheck)
        XCTAssertEqual(editor.draft.key, input.key)
        editor.receive(queued, for: input.key)
        XCTAssertEqual(editor.delivery, .queued)
        XCTAssertNotNil(editor.nextCheck)
    }

    // spec[verify session.live.outcome]
    @MainActor func testLostReplyStopsAutomaticallyAndCanBeCheckedAfterReopening() async throws {
        let editor = Session.Editor()
        let input = try XCTUnwrap(Session.Input(offer: XCTUnwrap(fixture(idle: false).offer),
                                                 timing: .queue, text: "Check this later"))
        editor.draft.text = input.text
        editor.begin(input)
        let saved = try JSONEncoder().encode(editor.draft)
        let restored = try Session.Editor.open(owner: Data(UUID().uuidString.utf8)) {
            try JSONDecoder().decode(Session.Editor.Draft.self, from: saved)
        }
        var elapsed = Duration.zero
        for _ in 0..<50 {
            guard let delay = restored.nextCheck else { break }
            elapsed += delay
            restored.receive(nil, for: input.key)
        }
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(60))
        XCTAssertLessThan(elapsed, .seconds(100))
        XCTAssertNil(restored.nextCheck)
        XCTAssertEqual(restored.delivery, .unconfirmed)
        XCTAssertFalse(restored.canEdit)
        let json = #"{"request_id":"\#(input.request_id)","phase":"refused"}"#
        restored.receive(try JSONDecoder().decode(Session.Receipt.self, from: Data(json.utf8)), for: input.key)
        XCTAssertTrue(restored.canEdit)
        XCTAssertEqual(restored.draft.text, input.text)
        XCTAssertNil(restored.draft.key)
    }

    func testInvalidDraftAndOtherCodesCannotSend() {
        for value in ["", "  ", "next\nline", "@file", "a@b", "#task", "/quit", "!cmd", "Vapor: later",
                      "\u{202E}hidden", "tail ", String(repeating: "é", count: 251)] {
            XCTAssertFalse(Session.canSend(value), value)
        }
        XCTAssertTrue(Session.canSend(String(repeating: "é", count: 250)))
    }

    // spec[verify compose.draft.recover]
    @MainActor func testReopenDuringSpeechAndDeliverySharesTheSameEditor() async throws {
        let owner = Data(UUID().uuidString.utf8)
        let first = try Session.Editor.open(owner: owner) { .init() }
        first.draft.text = "First"
        first.finishing = true
        let second = try Session.Editor.open(owner: owner) { XCTFail("Loaded stale draft"); return .init() }
        XCTAssertTrue(first === second)
        XCTAssertFalse(second.canEdit)
        first.draft.text += " words"
        first.finishing = false
        XCTAssertEqual(second.draft.text, "First words")
        XCTAssertTrue(second.canEdit)
        let input = try XCTUnwrap(Session.Input(offer: XCTUnwrap(fixture(idle: true).offer),
                                                timing: .reply, text: second.draft.text))
        first.draft.key = input.key
        first.sending = true
        let third = try Session.Editor.open(owner: owner) { .init() }
        XCTAssertFalse(third.canEdit)
        first.sending = false
        XCTAssertEqual(third.draft.key, input.key)
        XCTAssertFalse(third.canEdit)
        let other = try Session.Editor.open(owner: Data(UUID().uuidString.utf8)) { .init() }
        XCTAssertTrue(other.canEdit)
        XCTAssertEqual(other.draft.text, "")
        first.draft = .init()
        XCTAssertTrue(third.canEdit)
    }

    @MainActor func testConfirmedReplyAllowsQueueAndSteeringAfterANewReadOfTheSameTurn() async throws {
        let editor = Session.Editor()
        let idle = try XCTUnwrap(fixture(idle: true).offer)
        let working = try XCTUnwrap(fixture(idle: false, steer: true).offer)
        let input = try XCTUnwrap(Session.Input(offer: idle, timing: .reply, text: "Continue"))
        editor.draft.key = input.key
        editor.draft.phase = .queued
        let inFlight = editor.deliveryRevision
        XCTAssertNil(editor.available(working, readAt: inFlight))
        editor.submitted()
        XCTAssertNil(editor.available(idle, readAt: inFlight))
        XCTAssertNil(editor.available(working, readAt: inFlight))
        XCTAssertEqual(editor.available(working, readAt: editor.deliveryRevision)?.timings, [.queue, .steer])
    }

    @MainActor func testMalformedCodesDoNotStartAPhoneConnection() async {
        for code in ["", "https://example.com", "vapor-sessions-1.invalid.key", String(repeating: "a", count: 129)] {
            XCTAssertThrowsError(try Session.Phone(code: code))
        }
    }
}
#endif
