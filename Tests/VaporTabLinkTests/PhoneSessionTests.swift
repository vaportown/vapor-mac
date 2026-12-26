// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import Foundation
import VaporTabLink
import XCTest

final class PhoneSessionTests: XCTestCase {
    typealias Session = PhoneSessions

    private func fixture(idle: Bool, steer: Bool = false) throws -> Session.Board {
        let value = """
        {"host":"mac","sessions":[{"id":"a","title":"Write notes","client":"Codex","status":"working",
          "summary":"Writing notes","started":7,"updated":12,"review":false}],"chapters":[],
          "moments":[{"at":13,"kind":"said","text":"\(String(repeating: "文", count: 180000))"}],
          "offer":{"prompt_revision":12,"idle":\(idle),"steer_turn":\(steer ? "\"turn\"" : "null"),
            "target":{"subject":{"host_id":"mac","task_id":"a","session_id":"live","created_at_secs":7},
              "instance":"wrapper","generation":"original"}}}
        """
        return try JSONDecoder().decode(Session.Board.self, from: Data(value.utf8))
    }

    // spec[verify session.live.phone]
    func testDetailKeepsLongAnswerAndSessionIdentity() throws {
        let board = try fixture(idle: true)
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

    func testInvalidDraftAndOtherCodesCannotSend() {
        for value in ["", "  ", "next\nline", "@file", "a@b", "#task", "/quit", "!cmd", "Vapor: later",
                      "\u{202E}hidden", "tail ", String(repeating: "é", count: 251)] {
            XCTAssertFalse(Session.canSend(value), value)
        }
        XCTAssertTrue(Session.canSend(String(repeating: "é", count: 250)))
    }

    @MainActor func testMalformedCodesDoNotStartAPhoneConnection() async {
        for code in ["", "https://example.com", "vapor-sessions-1.invalid.key", String(repeating: "a", count: 129)] {
            XCTAssertThrowsError(try Session.Phone(code: code))
        }
    }
}
#endif
