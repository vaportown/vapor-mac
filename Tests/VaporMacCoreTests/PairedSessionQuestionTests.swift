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
    var onShow: (@MainActor () async -> Void)?
    var onSend: (() -> Void)?
    var pending: PairedReceipt.Index?

    private static let approved = Result { try PairedQuestionLocator(Data(questionJSON.utf8)) }
    init() throws { locator = try Self.approved.get() }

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
            show: { self.shows += 1; await self.onShow?(); return Data(self.form.utf8) },
            answer: { input in
                self.requests.append(input)
                self.onSend?()
                return try self.receipt()
            },
            receipt: { _ in self.statusReads += 1; return try self.receipt() },
            remembered: { self.remembered },
            remember: { self.remembered = $0 }, pending: pending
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

    func testConcurrentLocatorChecksStillRequireCanonicalTimestamps() async {
        await withTaskGroup(of: (String, Bool, String?).self) { group in
            for (day, valid) in [("2024-02-29", true), ("2026-02-29", false), ("2026-04-31", false), ("2026-04-30", true)] {
                group.addTask {
                    let stamp = day + "T10:00:00.500Z"
                    let bytes = Data(questionJSON.replacingOccurrences(of: "2026-12-17T10:00:00.000Z", with: stamp).utf8)
                    let result = try? PairedQuestionLocator(bytes)
                    return (stamp, valid, result?.seen_updated)
                }
            }
            for await (stamp, valid, seen) in group { XCTAssertEqual(seen, valid ? stamp : nil, stamp) }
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

    @MainActor private func timedPermission() throws -> PhoneFixture {
        let f = try PhoneFixture()
        f.form = permission.replacingOccurrences(of: #""answer_path":"mailbox""#,
            with: #""answer_path":"mailbox","expires":"2099-12-17T10:00:00.125Z""#)
        return f
    }

    @MainActor func testPermissionClosesAtItsDeadlineEvenAfterAnUnchangedRefresh() async throws {
        let f = try timedPermission()
        let screen = f.open()
        await screen.check()
        let decision = try XCTUnwrap(NotificationFormSubmission(record: try XCTUnwrap(screen.form),
            subject: screen.subject, action: "allow_once"))
        let timer = try XCTUnwrap(screen.expiryID)
        await screen.waitForExpiry { $0.addingTimeInterval(-0.001) }
        XCTAssertEqual(screen.phase, .ready)
        await screen.waitForExpiry { deadline in
            await screen.check()
            XCTAssertEqual(screen.expiryID, timer)
            return deadline
        }
        XCTAssertEqual(screen.phase, .expired)
        XCTAssertNil(screen.expiryID)
        XCTAssertNil(screen.form)
        await screen.submit(decision)
        await screen.check()
        XCTAssertEqual(f.shows, 2)
        XCTAssertTrue(f.requests.isEmpty)
        XCTAssertNil(f.remembered)
        XCTAssertEqual(f.statusReads, 0)
    }

    @MainActor func testLateAuthorizedRefreshCannotReopenAnExpiredReview() async throws {
        let f = try timedPermission()
        let screen = f.open()
        await screen.check()
        f.onShow = { await screen.waitForExpiry { $0 } }
        await screen.check()
        f.onShow = nil
        XCTAssertEqual(screen.phase, .expired)
        XCTAssertNil(screen.form)
        XCTAssertEqual(f.shows, 2)
        XCTAssertTrue(f.requests.isEmpty)
    }

    @MainActor func testWallClockChangesRescheduleOrRetireWithoutNetworkTraffic() async throws {
        let f = try timedPermission()
        let screen = f.open()
        await screen.check()
        let deadline = try XCTUnwrap(screen.form?.answerDeadline)
        let initial = try XCTUnwrap(screen.expiryID)
        screen.clockDidChange(at: deadline.addingTimeInterval(-1))
        let near = try XCTUnwrap(screen.expiryID)
        XCTAssertNotEqual(near, initial)
        await screen.waitForExpiry { deadline in
            screen.clockDidChange(at: deadline.addingTimeInterval(-3600))
            return deadline
        }
        XCTAssertEqual(screen.phase, .ready)
        XCTAssertNotEqual(try XCTUnwrap(screen.expiryID), near)
        screen.clockDidChange(at: deadline.addingTimeInterval(3600))
        screen.clockDidChange(at: deadline.addingTimeInterval(-3600))
        XCTAssertEqual(screen.phase, .expired)
        XCTAssertNil(screen.form)
        XCTAssertEqual(f.shows, 1)
        XCTAssertEqual(f.statusReads, 0)
        XCTAssertTrue(f.requests.isEmpty)
    }

    @MainActor func testOldTimerCannotDismissAnotherReviewOrAnUnconfirmedSend() async throws {
        let f = try timedPermission()
        let screen = f.open()
        await screen.check()
        let old = try XCTUnwrap(screen.expiryID)
        let answer = try XCTUnwrap(NotificationFormSubmission(record: try XCTUnwrap(screen.form),
            subject: screen.subject, action: "reject_once"))
        f.response = "not_applied"
        await screen.waitForExpiry { deadline in
            await screen.submit(answer)
            XCTAssertEqual(screen.phase, .notApplied)
            await screen.check()
            return deadline
        }
        XCTAssertNotEqual(try XCTUnwrap(screen.expiryID), old)
        XCTAssertEqual(screen.phase, .ready)
        XCTAssertTrue(screen.sameAnswerRequired)
        f.response = "outcome_unknown"
        f.onSend = { screen.clockDidChange(at: .distantFuture) }
        await screen.waitForExpiry { deadline in
            await screen.submit(answer)
            return deadline
        }
        f.onSend = nil
        XCTAssertEqual(screen.phase, .unconfirmed)
        XCTAssertEqual(f.remembered, answer.request_id)
        XCTAssertEqual(f.requests.count, 2)
        XCTAssertEqual(f.statusReads, 1)
    }

    @MainActor func testTimerEndsWithVisitAndCannotAffectARescan() async throws {
        let f = try timedPermission()
        let old = f.open()
        let fresh = f.open()
        await old.check()
        await old.waitForExpiry { deadline in
            old.stop()
            await fresh.check()
            return deadline
        }
        XCTAssertEqual(old.phase, .unavailable)
        XCTAssertNil(old.form)
        XCTAssertEqual(fresh.phase, .ready)
        await fresh.waitForExpiry { _ in throw CancellationError() }
        XCTAssertEqual(fresh.phase, .ready)
        await fresh.waitForExpiry { deadline in
            f.active = false
            return deadline
        }
        XCTAssertEqual(fresh.phase, .unavailable)
        XCTAssertNil(fresh.form)
        XCTAssertEqual(f.shows, 2)
        XCTAssertTrue(f.requests.isEmpty)
    }

    @MainActor func testUntimedPermissionAndInvalidDeadlineNeverScheduleAnExpiry() async throws {
        for invalid in [false, true] {
            let f = try timedPermission()
            f.form = invalid ? f.form.replacingOccurrences(of: "2099-12-17T10:00:00.125Z", with: "bad") : permission
            let screen = f.open()
            await screen.check()
            await screen.waitForExpiry { deadline in
                XCTFail("Unexpected timer")
                return deadline
            }
            XCTAssertNil(screen.expiryID)
            XCTAssertEqual(screen.phase, invalid ? .unavailable : .ready)
            XCTAssertTrue(f.requests.isEmpty)
        }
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
                           ("mailbox", "action"), ("Wait", "Continue"),
                           ("Wait", String(decoding: Data(repeating: UInt8(ascii: "w"), count: 100_000), as: UTF8.self))] {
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
}

final class PairedSessionReceiptTests: XCTestCase, @unchecked Sendable {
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

    // spec[verify session.live.phone] spec[verify session.live.retry]
    @MainActor func testReopenSpentGrantWithoutTheCodeOrAnotherFormRead() async throws {
        let host = try PhoneFixture()
        var saved: String?
        let store = PairedReceipt.Store(read: { saved }, write: { saved = $0 }, now: { 100 })
        let index = PairedReceipt.Index(store: store, host: "studio", scope: String(repeating: "a", count: 32))
        host.pending = index
        let first = host.open()
        await first.check()
        let answer = try host.choose(first)
        host.onSend = { first.stop() }
        await first.submit(answer)
        XCTAssertEqual(first.phase, .unavailable)
        let serialized = try XCTUnwrap(saved)
        XCTAssertFalse(serialized.contains("Continue"))
        XCTAssertFalse(serialized.contains("Wait"))
        XCTAssertFalse(serialized.contains("mailbox"))
        XCTAssertEqual(host.shows, 2)
        XCTAssertEqual(host.requests.count, 1)

        // A fresh device-side store has only the outstanding receipt. The
        // original Mac grant is spent and its form cannot be fetched.
        let restored = PairedReceipt.Store(read: { saved }, write: { saved = $0 }, now: { 101 })
        let access = PairedReceipt.Index(store: restored, host: index.host, scope: index.scope)
        let item = try XCTUnwrap(access.open(current: { host.active }) { locator, id in
            XCTAssertEqual(locator, try host.locator.json)
            XCTAssertEqual(id, answer.request_id)
            host.statusReads += 1
            if host.statusReads == 1 { throw URLError(.timedOut) }
            return try host.receipt()
        })
        let lost = await item.check()
        XCTAssertEqual(lost, .unknown)
        XCTAssertEqual(saved, serialized)
        let applied = await item.check()
        XCTAssertEqual(applied, .applied)
        XCTAssertNil(saved)
        let consumed = await item.check()
        XCTAssertEqual(consumed, .unavailable)
        XCTAssertEqual(host.statusReads, 2)
        XCTAssertEqual(host.shows, 2)
        XCTAssertEqual(host.requests.count, 1)
    }

    @MainActor func testConfirmedAnswersAndRechecksRemoveOnlyTheLocator() async throws {
        for disposition in ["applied", "not_applied", "already_resolved_elsewhere", "unavailable"] {
            let host = try PhoneFixture()
            var saved: String?
            let store = PairedReceipt.Store(read: { saved }, write: { saved = $0 }, now: { 100 })
            host.pending = PairedReceipt.Index(store: store, host: "studio", scope: String(repeating: "a", count: 32))
            host.onSend = { XCTAssertNotNil(saved) }
            host.response = disposition
            let first = host.open()
            await first.check()
            let answer = try host.choose(first)
            await first.submit(answer)
            XCTAssertNil(saved)
            XCTAssertEqual(host.remembered, answer.request_id)
            XCTAssertEqual(host.requests.count, 1)
        }
    }

    // spec[verify session.live.revocation] spec[verify session.live.retry]
    @MainActor func testExpiryLogoutAndChangedGrantRetireAReadWhileItIsPending() async throws {
        for change in ["expire", "clock rollback", "logout", "replacement", "leave session"] {
            let host = try PhoneFixture()
            var saved: String?
            var now: UInt64 = 100
            let store = PairedReceipt.Store(read: { saved }, write: { saved = $0 }, now: { now })
            let index = PairedReceipt.Index(store: store, host: "studio", scope: String(repeating: "a", count: 32))
            let request = String(repeating: "1", count: 32)
            try index.remember(host.locator, request: request)
            host.remembered = request
            let original = try XCTUnwrap(saved)
            let receipt = try XCTUnwrap(index.open(current: { host.active }) { _, _ in
                host.statusReads += 1
                switch change {
                case "expire": now += 900
                case "clock rollback": now -= 1
                case "logout": try store.clear()
                case "replacement": try index.remember(host.locator, request: request)
                default: host.active = false
                }
                return try host.receipt()
            })
            XCTAssertEqual(receipt.secondsRemaining, 900)
            let result = await receipt.check()
            XCTAssertEqual(result, .unavailable, change)
            let stale = await receipt.check()
            XCTAssertEqual(stale, .unavailable, change)
            XCTAssertEqual(host.statusReads, 1)
            if change == "replacement" {
                XCTAssertNotNil(saved)
                XCTAssertNotEqual(saved, original)
            } else if change == "leave session" {
                XCTAssertEqual(saved, original)
            } else {
                XCTAssertNil(saved)
            }
        }
    }

    @MainActor func testReceiptLimitAndMismatchNeverRevealAQuestion() async throws {
        var saved: String?
        var now: UInt64 = 100
        let host = try PhoneFixture()
        let store = PairedReceipt.Store(read: { saved }, write: { saved = $0 }, now: { now })
        func index(_ id: Int, _ mac: String = "studio") -> PairedReceipt.Index {
            PairedReceipt.Index(store: store, host: mac, scope: String(repeating: String(id), count: 32))
        }
        func pending(_ value: PairedReceipt.Index) throws -> PairedReceipt? {
            try value.open(current: { true }) { _, _ in XCTFail("No implicit request"); return Data() }
        }
        for number in 0..<5 {
            try index(number).remember(host.locator, request: String(repeating: "e", count: 32))
        }
        XCTAssertNil(try pending(index(0)))
        XCTAssertNil(try pending(index(4, "second-mac")))
        XCTAssertNil(try pending(index(7)))
        for number in 1...4 { XCTAssertNotNil(try pending(index(number))) }
        now += 899
        let last = try XCTUnwrap(pending(index(4)))
        XCTAssertEqual(last.secondsRemaining, 1)
        now += 1
        last.expire()
        XCTAssertNil(saved)
        XCTAssertNil(try pending(index(4)))
        for corrupt in ["{}", "[", String(decoding: Data(repeating: UInt8(ascii: "a"), count: 32_769), as: UTF8.self)] {
            saved = corrupt
            XCTAssertNil(try pending(index(4)))
            XCTAssertNil(saved)
        }
    }

    @MainActor func testExpiryFollowsTheOldestReceiptEvenWithNoQuestionOnScreen() async throws {
        var saved: String?
        var now: UInt64 = 100
        var delay: UInt64?
        let store = PairedReceipt.Store(read: { saved }, write: { saved = $0 }, now: { now },
                                        schedule: { delay = $0 })
        let host = try PhoneFixture()
        let request = String(repeating: "9", count: 32)
        let first = PairedReceipt.Index(store: store, host: "studio", scope: String(repeating: "a", count: 32))
        let next = PairedReceipt.Index(store: store, host: "studio", scope: String(repeating: "b", count: 32))
        try first.remember(host.locator, request: request)
        XCTAssertEqual(delay, 900)
        now += 45
        try next.remember(host.locator, request: request)
        XCTAssertEqual(delay, 855)
        // The app stays open on another tab as the two deadlines arrive.
        now += 855
        try store.prune()
        XCTAssertNotNil(saved)
        XCTAssertEqual(delay, 45)
        now += 45
        try store.prune()
        XCTAssertNil(saved)
        XCTAssertNil(delay)

        try first.remember(host.locator, request: request)
        XCTAssertEqual(delay, 900)
        try first.consume(host.locator, request: request)
        XCTAssertNil(delay)
        try next.remember(host.locator, request: request)
        XCTAssertEqual(delay, 900)
        try store.clear()
        XCTAssertNil(delay)
    }

    func testSessionBindingIncludesTheExactMacDeviceAndWrapperWithoutItsPrompt() throws {
        func key(_ host: String = "studio", _ session: String = "café", created: UInt64 = 1,
                 device: UInt8 = 4, prompt: String = "Private", native: Bool = false) throws -> String {
            var row = TaskRecord(id: "id", prompt: prompt, title: "", provider: .codex, cwd: "/repo",
                                 project: "project", rexSession: "session", sessionId: session, state: .working,
                                 headline: "", createdAtSecs: created, updatedAtSecs: 100, hostId: host)
            if native { row.facets["vapor.native_session"] = .object(["id": .string("replacement")]) }
            return try PairedQuestionSession(row).key(witness: Data([device])) { $0.base64EncodedString() }
        }
        let current = try key()
        XCTAssertEqual(current, try key(prompt: "Updated"))
        XCTAssertNotEqual(current, try key(device: 5))
        XCTAssertNotEqual(current, try key("other"))
        XCTAssertNotEqual(current, try key(created: 2))
        XCTAssertNotEqual(current, try key("studio", "cafe\u{301}"))
        XCTAssertNotEqual(current, try key(native: true))
    }
}
