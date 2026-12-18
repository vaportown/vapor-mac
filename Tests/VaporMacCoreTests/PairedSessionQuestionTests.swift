// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

private let questionJSON = #"{"version":1,"issuer":"https://vapor.town","audience":"vapor.notifications.answer.paired.v1","host_id":"studio","device_id":"phone","grant_id":"n-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","notification_id":"ntf_review","seen_updated":"2026-12-17T10:00:00.000Z"}"#

@MainActor
private final class PhoneFixture {
    let locator: PairedQuestionLocator
    var active = true
    var shows = 0
    var requests: [Data] = []
    var statusReads = 0
    var remembered: String?
    var form = #"{"id":"ntf_review","session_id":"build","title":"Continue?","state":"open","updated":"2026-12-17T10:00:00.000Z","request":{"answer_path":"mailbox","answer":{"kind":"choice","options":["Continue","Wait"]},"actions":[{"id":"choose","label":"Choose","surfaces":["ios"]}]}}"#
    var response = "applied"
    var wrongReceipt = false
    var onShow: (() -> Void)?
    var onSend: (() -> Void)?

    init() throws { locator = try PairedQuestionLocator(Data(questionJSON.utf8)) }

    func receipt() throws -> Data {
        let id = wrongReceipt ? String(repeating: "f", count: 32) : try XCTUnwrap(remembered)
        return Data(#"{"request_id":"\#(id)","disposition":"\#(response)"}"#.utf8)
    }

    func open(session: String = "build", mount: String = "phone") -> PairedSessionQuestion {
        let subject = NotificationAnswerSubject(host: "studio", mountID: mount, surface: "ios") { bytes in
            // A deterministic test discriminator. Production uses a device-local HMAC.
            let value = String(bytes.reduce(UInt64(17)) { $0 &* 31 &+ UInt64($1) }, radix: 16)
            return String(repeating: "0", count: 32 - value.count) + value
        }
        return PairedSessionQuestion(locator: locator, session: session, channel: .init(
            subject: subject,
            show: { self.shows += 1; self.onShow?(); return Data(self.form.utf8) },
            answer: { input in
                self.requests.append(input)
                self.onSend?()
                return try self.receipt()
            },
            receipt: { _ in self.statusReads += 1; return try self.receipt() },
            remembered: { self.remembered },
            remember: { self.remembered = $0 }
        ), current: { self.active })
    }

    func choose(_ model: PairedSessionQuestion, _ option: String = "Continue") throws -> NotificationFormSubmission {
        try XCTUnwrap(NotificationFormSubmission(record: try XCTUnwrap(model.form),
                                                subject: model.subject, action: "choose", value: .single(option)))
    }
}

// The test case has no mutable state. XCTest discovery transfers it to isolated tests on Linux.
final class PairedSessionQuestionTests: XCTestCase, @unchecked Sendable {
    @MainActor func testAlreadyCancelledObserverCannotTakeOverNewQuestionOrReview() async throws {
        for phase in [PairedSessionQuestion.Phase.checking, .ready] {
            let fixture = try PhoneFixture()
            let question = fixture.open()
            if phase == .ready { await question.check() }
            let shows = fixture.shows
            let old = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                await question.check()
            }
            await old.value
            XCTAssertEqual(question.phase, phase)
            XCTAssertEqual(fixture.shows, shows)
            await question.check()
            XCTAssertEqual(question.phase, .ready)
            XCTAssertEqual(fixture.shows, shows + 1)
            XCTAssertNotNil(question.form)
            XCTAssertTrue(fixture.requests.isEmpty)
            XCTAssertEqual(fixture.statusReads, 0)
        }
    }

    @MainActor func testCancellationDuringActiveReadStillRevokesReview() async throws {
        let fixture = try PhoneFixture()
        let question = fixture.open()
        await question.check()
        fixture.onShow = { withUnsafeCurrentTask { $0?.cancel() } }
        await Task { @MainActor in await question.check() }.value
        XCTAssertEqual(question.phase, .unavailable)
        XCTAssertNil(question.form)
        fixture.onShow = nil
        await question.check()
        XCTAssertEqual(question.phase, .unavailable)
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testQuestionCodeCarriesOnlyExactPublicCoordinates() throws {
        let code = try PairedQuestionLocator.code(for: Data(questionJSON.utf8))
        XCTAssertTrue(code.hasPrefix("vapor-question-v1:{"))
        let parsed = try PairedQuestionLocator(code: code, host: "studio")
        XCTAssertEqual(parsed.device_id, "phone")
        XCTAssertEqual(parsed.notification_id, "ntf_review")
        XCTAssertEqual(try PairedQuestionLocator.code(for: parsed.json), code)
        XCTAssertThrowsError(try PairedQuestionLocator(code: code, host: "second"))
        XCTAssertThrowsError(try PairedQuestionLocator(code: questionJSON, host: "studio"))
        for (old, replacement) in [
            ("vapor-question-v1:", "vapor-history-v1:"), ("https://vapor.town", "https://other.test"),
            ("studio", "a/b"), ("ntf_review", "review"), ("n-aaaaaaaa", "n-AAAAaaaa"),
            (#""version":1"#, #""version":true"#), (#""version":1"#, #""version":1.0"#),
            ("2026-12", "2026-15"), ("{", #"{"token":"private","#), ("{", #"{"version":1,"#),
            ("phone", String(repeating: "x", count: 4097)),
        ] {
            XCTAssertThrowsError(try PairedQuestionLocator(code: code.replacingOccurrences(of: old, with: replacement), host: "studio"))
        }
    }

    // spec[verify notification.needs-you.declared] spec[verify notification.answer.seen-version]
    @MainActor func testReviewRechecksExactSessionThenSendsOnlySelectedAnswer() async throws {
        let f = try PhoneFixture()
        let screen = f.open()
        await screen.check()
        XCTAssertTrue(f.requests.isEmpty)
        let input = try f.choose(screen)
        await screen.submit(input)
        XCTAssertEqual(f.shows, 2)
        XCTAssertEqual(f.remembered, input.request_id)
        XCTAssertNil(screen.form)
        XCTAssertEqual(screen.phase, .applied)
        let data = try XCTUnwrap(f.requests.first)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(fields, ["request_id": input.request_id, "host_id": "studio", "value": "Continue",
                                "seen_updated": f.locator.seen_updated, "action": "choose"])
        await screen.submit(input)
        XCTAssertEqual(f.requests.count, 1)
    }

    private var permission: String {
        #"""
        {"id":"ntf_review","session_id":"build","title":"Inspect **one** log?","state":"open","updated":"2026-12-17T10:00:00.000Z",
         "request":{"answer_path":"mailbox","answer":{"kind":"approval"},"actions":[
          {"id":"allow_once","label":"Allow once","surfaces":["ios"]},
          {"id":"reject_once","label":"Reject once","surfaces":["ios"]}]}}
        """#
    }

    @MainActor func testOnlyTheReviewedPermissionCanBeSentOnce() async throws {
        for action in ["allow_once", "reject_once"] {
            let f = try PhoneFixture()
            f.form = permission
            let screen = f.open()
            await screen.check()
            let row = try XCTUnwrap(screen.form)
            XCTAssertEqual(row.title, "Inspect **one** log?")
            XCTAssertTrue(f.requests.isEmpty)
            let input = try XCTUnwrap(NotificationFormSubmission(record: row, subject: screen.subject, action: action))
            await screen.submit(input)
            await screen.submit(input)
            XCTAssertEqual(f.requests.count, 1)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.requests.first)) as? [String: String])
            XCTAssertEqual(fields, ["request_id": input.request_id, "host_id": "studio",
                                    "seen_updated": f.locator.seen_updated, "action": action])
        }
    }

    @MainActor func testARewordedOrBroaderDecisionCannotUseAnOpenReview() async throws {
        let f = try PhoneFixture()
        f.form = permission
        let screen = f.open()
        await screen.check()
        let input = try XCTUnwrap(NotificationFormSubmission(
            record: XCTUnwrap(screen.form), subject: screen.subject, action: "allow_once"))
        f.form = permission.replacingOccurrences(of: "one", with: "every")
        await screen.submit(input)
        XCTAssertTrue(f.requests.isEmpty)
        XCTAssertNil(screen.form)
        for (from, to) in [("allow_once", "allow_always"), ("reject_once", "allow_once"),
                           ("Allow once", "Reject once"), ("approval", "text"), ("ios", "mac"),
                           (#""session_id""#, #""mission_id":"release","session_id""#)] {
            f.form = permission.replacingOccurrences(of: from, with: to)
            let changed = f.open()
            await changed.check()
            XCTAssertNil(changed.form, from)
        }
        XCTAssertTrue(f.requests.isEmpty)
    }

    @MainActor func testMismatchedSessionOldFormOrMalformedApprovalNeverOpens() async throws {
        for (from, to) in [("build", "other"), ("ntf_review", "ntf_other"), ("10:00", "11:00"),
                           ("choice", "approval"), ("choose", "allow_once"), ("ios", "mac"),
                           ("mailbox", "action"), ("Wait", "Continue"), ("Wait", String(repeating: "w", count: 100_000))] {
            let f = try PhoneFixture()
            f.form = f.form.replacingOccurrences(of: from, with: to)
            let screen = f.open()
            await screen.check()
            XCTAssertEqual(screen.phase, .unavailable, from)
            XCTAssertNil(screen.form)
            XCTAssertTrue(f.requests.isEmpty)
        }
    }

    @MainActor func testReplacedPhoneChangedOptionAndRevocationInvalidateReview() async throws {
        let f = try PhoneFixture()
        let first = f.open()
        let second = f.open(mount: "replacement")
        await first.check()
        await second.check()
        let input = try f.choose(first)
        await second.submit(input)
        XCTAssertTrue(f.requests.isEmpty)
        f.form = f.form.replacingOccurrences(of: "Wait", with: "Hold")
        await first.submit(input)
        XCTAssertEqual(first.phase, .unavailable)
        XCTAssertNil(first.form)
        XCTAssertTrue(f.requests.isEmpty)
        let third = f.open()
        await third.check()
        f.onShow = { f.active = false }
        await third.submit(try f.choose(third))
        XCTAssertNil(third.form)
        XCTAssertTrue(f.requests.isEmpty)
        f.onShow = nil
    }

    @MainActor func testLostReceiptChecksStatusBeforeAllowingSameAnswerOnly() async throws {
        let f = try PhoneFixture()
        let first = f.open()
        await first.check()
        f.wrongReceipt = true
        await first.submit(try f.choose(first))
        XCTAssertEqual(first.phase, .unconfirmed)
        XCTAssertNil(first.form)
        first.stop()
        f.wrongReceipt = false
        f.response = "not_applied"
        let next = f.open()
        await next.check()
        XCTAssertEqual(f.statusReads, 1)
        XCTAssertEqual(next.phase, .notApplied)
        XCTAssertNil(next.form)
        await next.check()
        XCTAssertTrue(next.sameAnswerRequired)
        await next.submit(try f.choose(next, "Wait"))
        XCTAssertEqual(f.requests.count, 1)
        await next.check()
        f.response = "applied"
        await next.submit(try f.choose(next))
        XCTAssertEqual(next.phase, .applied)
        XCTAssertEqual(f.requests.count, 2)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: f.requests[0]) as? [String: String],
                       try JSONSerialization.jsonObject(with: f.requests[1]) as? [String: String])
    }

    @MainActor func testLateReceiptCannotReopenAndStatusNeverResubmits() async throws {
        let f = try PhoneFixture()
        let screen = f.open()
        await screen.check()
        f.onSend = { screen.stop() }
        await screen.submit(try f.choose(screen))
        f.onSend = nil
        XCTAssertEqual(screen.phase, .unavailable)
        XCTAssertNil(screen.form)
        for (outcome, phase) in [("outcome_unknown", PairedSessionQuestion.Phase.unconfirmed),
                                 ("unavailable", .unavailable), ("already_resolved_elsewhere", .elsewhere), ("applied", .applied)] {
            f.response = outcome
            let restored = f.open()
            await restored.check()
            XCTAssertEqual(restored.phase, phase)
            XCTAssertNil(restored.form)
        }
        XCTAssertEqual(f.statusReads, 4)
        XCTAssertEqual(f.requests.count, 1)
    }
}
