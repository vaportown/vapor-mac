// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class ApprovalsTests: XCTestCase {
    private func record(
        _ id: String = "wrap-1/1",
        session: String = "wrap-1",
        state: ApprovalState,
        summary: String = "npm run seo:indexnow",
        requestedAt: UInt64 = 1_000,
        decidedAt: UInt64? = nil,
        rationale: String? = nil
    ) -> ApprovalRecord {
        ApprovalRecord(
            approvalId: id,
            sessionId: session,
            provider: .antigravity,
            accountId: "agy-work",
            kind: .command,
            summary: summary,
            clientReason: "Notifies search engines",
            cwd: "/work/site",
            state: state,
            judge: state == .approved ? ApprovalJudge(provider: .codex, model: "sol", accountId: "codex-1") : nil,
            rationale: rationale,
            requestedAtSecs: requestedAt,
            decidedAtSecs: decidedAt
        )
    }

    private func task(
        _ id: String = "task-1",
        session: String? = "wrap-1",
        attention: TaskAttention? = nil,
        updatedAt: UInt64 = 1_000
    ) -> TaskRecord {
        TaskRecord(
            id: id,
            prompt: "fix the sitemap",
            title: "sitemap",
            provider: .antigravity,
            cwd: "/work/site",
            project: "site",
            rexSession: "site",
            accountId: "agy-work",
            sessionId: session,
            state: .working,
            headline: "",
            createdAtSecs: 900,
            updatedAtSecs: updatedAt,
            attention: attention
        )
    }

    private func connected() -> PoolState {
        var state = PoolState()
        _ = PoolReducer.reduce(state: &state, event: .snapshot(PoolSnapshot(generatedAtSecs: 1_000, accounts: [])), nowSecs: 1_000)
        return state
    }

    // MARK: - Wire

    func testTheWireShapeMatchesTheDaemonsContract() throws {
        // Same JSON as `approval_updated_has_a_stable_wire_shape` in vapor-proto.
        let json = #"""
        {"type":"approval_updated","approval_id":"wrap-1/3","session_id":"wrap-1",
         "provider":"antigravity","account_id":"agy-work","kind":"command",
         "summary":"npm run seo:indexnow","client_reason":"Notifies search engines",
         "cwd":"/work/site","state":"approved",
         "judge":{"provider":"codex","model":"sol","account_id":"codex-1"},
         "rationale":"Part of the SEO task the person asked for.",
         "requested_at_secs":100,"decided_at_secs":104}
        """#
        let event = try JSONDecoder().decode(PoolEvent.self, from: Data(json.utf8))
        guard case .approvalUpdated(let decoded) = event else { return XCTFail("decoded \(event)") }
        XCTAssertEqual(decoded.state, .approved)
        XCTAssertEqual(decoded.judge?.model, "sol")
        XCTAssertEqual(decoded.decidedAtSecs, 104)
        XCTAssertEqual(event.eventTypeName, "approval_updated")
        let again = try JSONDecoder().decode(PoolEvent.self, from: JSONEncoder().encode(event))
        XCTAssertEqual(again, event)
    }

    func testANewerKindOrStateStaysReadable() throws {
        let json = #"""
        {"type":"approval_updated","approval_id":"w/1","session_id":"w","provider":"claude",
         "account_id":"a","kind":"plan","summary":"Ship it","cwd":"/","state":"deferred",
         "requested_at_secs":1}
        """#
        let event = try JSONDecoder().decode(PoolEvent.self, from: Data(json.utf8))
        guard case .approvalUpdated(let decoded) = event else { return XCTFail("decoded \(event)") }
        XCTAssertEqual(decoded.kind, .other("plan"))
        XCTAssertEqual(decoded.state, .other("deferred"))
        XCTAssertFalse(decoded.state.isFinal)
        XCTAssertNil(decoded.judge)
    }

    // MARK: - Reducing

    func testTheNewestCopyWinsAndALateReviewingNeverUndoesAnAnswer() {
        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .reviewing)), nowSecs: 1_000)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .approved, decidedAt: 1_004)), nowSecs: 1_004)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .reviewing)), nowSecs: 1_005)
        let rows = state.activity(for: task())
        XCTAssertEqual(rows.count, 1)
        guard case .approval(let shown) = rows[0].kind else { return XCTFail() }
        XCTAssertEqual(shown.state, .approved)
        XCTAssertTrue(rows[0].byVapor)
    }

    func testReplayPreservesTheFirstAnswerEvenWhenItArrivedAfterWithdrawal() {
        for (first, competing) in [(ApprovalState.answered, ApprovalState.approved), (.approved, .answered)] {
            var state = connected()
            func report(_ receipt: ApprovalRecord, on host: String = "a") {
                _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(receipt), nowSecs: 2_000, hostId: host)
            }
            let answer = record(state: first, decidedAt: 1_010, rationale: "First confirmation")
            report(record(state: .withdrawn, decidedAt: 1_020))
            report(answer)
            let key = SessionKey(hostId: "a", sessionId: "wrap-1")
            XCTAssertEqual(state.activity.approvals[key]?["wrap-1/1"], answer)
            for replayed in [first, competing, .withdrawn, .escalated, .reviewing] {
                report(record(state: replayed, decidedAt: 1_050))
                XCTAssertEqual(state.activity.approvals[key]?["wrap-1/1"], answer)
            }
            report(record("wrap-1/2", state: .escalated))
            report(record(state: .escalated), on: "b")
            XCTAssertEqual(state.activity.escalated(for: key)?.approvalId, "wrap-1/2")
            XCTAssertEqual(state.activity.escalated(for: SessionKey(hostId: "b", sessionId: "wrap-1"))?.approvalId, "wrap-1/1")
        }
    }

    // spec[verify timeline.approval.shown]
    func testAClientObservationBeatsSessionClosureInEitherOrder() throws {
        func closed(on event: String, at time: UInt64) throws -> ApprovalRecord {
            let data = try JSONEncoder().encode(record(state: .withdrawn, decidedAt: time))
            var row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            row["withdrawn_on"] = event
            return try JSONDecoder().decode(ApprovalRecord.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let inferred = try closed(on: "session_ended", at: 1_010)
        let observed = try closed(on: "other_dialog", at: 1_004)
        let unknown = try closed(on: "future_event", at: 1_012)
        let legacy = record(state: .withdrawn, decidedAt: 1_014)
        XCTAssertEqual(ApprovalPresentation.closingEvent(inferred), "The session ended")
        for receipts in [[inferred, observed], [observed, inferred], [unknown, observed, legacy], [legacy, observed, unknown]] {
            var log = SessionActivityLog()
            let key = SessionKey(hostId: "a", sessionId: "wrap-1")
            log.apply(record(state: .escalated), hostId: key.hostId)
            for receipt in receipts { log.apply(receipt, hostId: key.hostId) }
            XCTAssertNil(log.escalated(for: key))
            XCTAssertEqual(log.approvals[key]?[observed.approvalId], observed)
            let answer = record(state: .answered, decidedAt: 1_003)
            log.apply(answer, hostId: key.hostId)
            log.apply(inferred, hostId: key.hostId)
            XCTAssertEqual(log.approvals[key]?[observed.approvalId], answer)
        }
    }

    func testApprovalsAndSwitchesShareOneTimelineNewestFirst() {
        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record("wrap-1/1", state: .approved, requestedAt: 1_000, decidedAt: 1_002)), nowSecs: 1_002)
        _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(HandoffReceipt(
            sessionId: "wrap-1", swapEpoch: 1, fromAccount: "agy-work", toAccount: "claude-1",
            toProvider: .claude, committedAtSecs: 1_010
        )), nowSecs: 1_010)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record("wrap-1/2", state: .answered, requestedAt: 1_020, decidedAt: 1_030)), nowSecs: 1_030)
        // Another session's request stays out of this one.
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record("wrap-2/1", session: "wrap-2", state: .approved, decidedAt: 1_040)), nowSecs: 1_040)

        let rows = state.activity(for: task())
        XCTAssertEqual(rows.map(\.id), ["approval:wrap-1/2", "switch:wrap-1:1", "approval:wrap-1/1"])
        XCTAssertEqual(rows.map(\.byVapor), [false, true, true])
        XCTAssertTrue(state.activity(for: task(session: nil)).isEmpty)
    }

    func testTheSameSessionIdOnAnotherMacIsAnotherSession() {
        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .approved)), nowSecs: 1_000, hostId: "mac-b")
        var onA = task()
        onA.hostId = "mac-a"
        XCTAssertTrue(state.activity(for: onA).isEmpty)
        var onB = task()
        onB.hostId = "mac-b"
        XCTAssertEqual(state.activity(for: onB).count, 1)
    }

    func testTheLogStaysBounded() {
        var log = SessionActivityLog()
        for i in 0..<(SessionActivityLog.perSessionLimit + 15) {
            log.apply(record("wrap-1/\(i)", state: .approved, requestedAt: UInt64(i), decidedAt: UInt64(i)), hostId: nil)
        }
        let rows = log.entries(for: SessionKey(hostId: nil, sessionId: "wrap-1"))
        XCTAssertEqual(rows.count, SessionActivityLog.perSessionLimit)
        XCTAssertEqual(rows.last?.id, "approval:wrap-1/15")

        for i in 0..<(SessionActivityLog.sessionLimit + 5) {
            log.apply(record("s\(i)/1", session: "s\(i)", state: .approved, requestedAt: 10_000 + UInt64(i)), hostId: nil)
        }
        XCTAssertLessThanOrEqual(log.approvals.count, SessionActivityLog.sessionLimit)
        XCTAssertTrue(log.entries(for: SessionKey(hostId: nil, sessionId: "wrap-1")).isEmpty)
    }

    // MARK: - Words

    func testClosedRequestAndConfirmedApprovalHaveDistinctOutcomes() {
        let closed = record(state: .withdrawn, decidedAt: 1_006)
        XCTAssertEqual(ApprovalPresentation.outcome(closed), "No answer confirmed")
        XCTAssertEqual(ApprovalPresentation.outcome(record(state: .approved, decidedAt: 1_006)),
                       "Vapor approved in 6s")
        XCTAssertEqual(ApprovalPresentation.outcome(record(state: .approved, decidedAt: 1_077)),
                       "Vapor approved in 1m")
        XCTAssertEqual(ApprovalPresentation.outcome(record(state: .answered, decidedAt: 1_006)),
                       "You answered")
    }

    // spec[verify approval-request.review-not-needs-you]
    func testReviewAgeStopsAtTheHostDecision() {
        let reviewing = record(state: .reviewing)
        XCTAssertEqual(ApprovalPresentation.outcome(reviewing, nowSecs: 1_014), "In review for 14s")
        XCTAssertEqual(ApprovalPresentation.outcome(reviewing, nowSecs: 999), "Vapor is reviewing")
        XCTAssertEqual(ApprovalPresentation.outcome(record(state: .approved, decidedAt: 1_002), nowSecs: 1_014),
                       "Vapor approved in 2s")
        XCTAssertEqual(ApprovalPresentation.outcome(record(state: .escalated), nowSecs: 1_014), "Needs you")
    }

    // spec[verify approval-request.left-needs-you]
    func testOnlyUnconfirmedAndOpenHandoffsShowTheirLastReason() {
        for state in [ApprovalState.withdrawn, .escalated] {
            let request = record(state: state, rationale: "  First line\n another line ")
            if state == .withdrawn {
                XCTAssertEqual(ApprovalPresentation.lastReason(request), "Vapor last reported “First line another line”")
                XCTAssertEqual(ApprovalPresentation.lastReason(request, limit: 6), "Vapor last reported “First…”")
            } else {
                XCTAssertEqual(ApprovalPresentation.lastReason(request), "First line another line")
                XCTAssertEqual(ApprovalPresentation.lastReason(request, limit: 6), "First…")
            }
            XCTAssertNil(ApprovalPresentation.lastReason(record(state: state)))
            XCTAssertNil(ApprovalPresentation.lastReason(record(state: state, rationale: " \n ")))
        }
        for state in [ApprovalState.reviewing, .approved, .answered, .other("unknown")] {
            XCTAssertNil(ApprovalPresentation.lastReason(record(state: state, rationale: "Earlier decision")))
        }
    }

    // spec[verify timeline.approval.shown]
    func testWithdrawalEventAndEarlierReviewSurviveTheEventRoundTrip() throws {
        let data = Data(#"""
        {"type":"approval_updated","approval_id":"wrap-1/1","session_id":"wrap-1","provider":"codex","account_id":"work","kind":"command","summary":"cargo test","cwd":"/work","state":"withdrawn","rationale":"Choose the test suite.","requested_at_secs":1,"decided_at_secs":4,"withdrawn_on":"other_dialog"}
        """#.utf8)
        let event = try JSONDecoder().decode(PoolEvent.self, from: data)
        guard case .approvalUpdated(let record) = event else { return XCTFail("Expected an approval request") }
        XCTAssertEqual(record.state, .withdrawn)
        XCTAssertEqual(record.rationale, "Choose the test suite.")
        XCTAssertEqual(ApprovalPresentation.outcome(record), "No answer confirmed")
        XCTAssertEqual(ApprovalPresentation.lastReason(record), "Vapor last reported “Choose the test suite.”")
        let encoded = try JSONEncoder().encode(event)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["withdrawn_on"] as? String, "other_dialog")
        XCTAssertEqual(ApprovalPresentation.closingEvent(record), "Another dialog replaced the request")
        XCTAssertEqual(try JSONDecoder().decode(PoolEvent.self, from: encoded), event)
    }

    // spec[verify timeline.approval.shown]
    func testClosingEventNeedsAnObservedWithdrawal() throws {
        func decode(_ state: ApprovalState, _ end: Any?) throws -> ApprovalRecord {
            let bytes = try JSONEncoder().encode(record(state: state))
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            object["withdrawn_on"] = end
            return try JSONDecoder().decode(ApprovalRecord.self, from: JSONSerialization.data(withJSONObject: object))
        }

        let events = [
            "client_moved_on": "The client moved on",
            "different_request": "Another request replaced this one",
            "menu_disappeared": "The menu disappeared",
            "other_dialog": "Another dialog replaced the request",
            "client_exited": "The client exited",
            "client_switched": "The session switched clients",
            "interrupted": "The session ended without a complete final screen",
            "session_ended": "The session ended",
        ]
        for (key, message) in events {
            let closed = try decode(.withdrawn, key)
            XCTAssertEqual(ApprovalPresentation.closingEvent(closed), message)
            XCTAssertNil(ApprovalPresentation.reviewMessage(closed))
        }
        for end: Any? in [nil, NSNull(), "unmeasured", "future_event", 42, ["event": "client_exited"]] {
            let closed = try decode(.withdrawn, end)
            XCTAssertEqual(ApprovalPresentation.outcome(closed), "No answer confirmed")
            XCTAssertNil(ApprovalPresentation.closingEvent(closed))
        }
        for state in [ApprovalState.approved, .answered, .escalated, .reviewing, .other("new")] {
            let request = try decode(state, "client_exited")
            XCTAssertNil(ApprovalPresentation.closingEvent(request))
        }
    }

    // spec[verify approval-request.left-needs-you]
    func testEarlierHandoffIsHistoryWhenTheRequestCloses() {
        let instruction = "Choose an answer in the terminal."
        let open = record(state: .escalated, rationale: instruction)
        let closed = record(state: .withdrawn, rationale: instruction)
        XCTAssertEqual(ApprovalPresentation.lastReason(open), instruction)
        XCTAssertEqual(ApprovalPresentation.lastReason(closed), "Vapor last reported “Choose an answer in the terminal.”")
        XCTAssertEqual(ApprovalPresentation.reviewMessage(open), instruction)
        XCTAssertEqual(ApprovalPresentation.reviewMessage(closed), ApprovalPresentation.lastReason(closed))
        let answered = record(state: .answered, rationale: "First line\nChoose an answer in the terminal.")
        XCTAssertEqual(ApprovalPresentation.reviewMessage(answered),
                       "Vapor last reported “First line\nChoose an answer in the terminal.”")
        XCTAssertNil(ApprovalPresentation.lastReason(answered))
    }

    func testApprovalTimeNeedsTwoDistinctOrderedTimestamps() {
        for (start, end): (UInt64, UInt64?) in [
            (0, 1_000), (999, nil), (1_000, 1_000), (.max, 1),
        ] {
            let approval = record(state: .approved, requestedAt: start, decidedAt: end)
            XCTAssertEqual(ApprovalPresentation.outcome(approval), "Vapor approved")
        }
    }

    func testRowsSayWhatHappenedAndCutLongCommands() {
        XCTAssertEqual(ApprovalPresentation.outcome(record(state: .approved)), "Vapor approved")
        XCTAssertEqual(ApprovalPresentation.outcome(record(state: .escalated)), "Needs you")
        XCTAssertEqual(ApprovalPresentation.question(record(state: .escalated)), "Approve to run: npm run seo:indexnow")
        let long = record(state: .approved, summary: "echo one\n  echo two\n" + String(repeating: "x", count: 300))
        let line = ApprovalPresentation.summaryLine(long)
        XCTAssertFalse(line.contains("\n"))
        XCTAssertTrue(line.hasPrefix("echo one echo two"))
        XCTAssertEqual(line.count, 160)
        XCTAssertEqual(ApprovalPresentation.judgeLine(ApprovalJudge(provider: .codex, model: "sol", accountId: "c")), "sol on Codex")
    }

    // MARK: - Notifications

    func testANeedsYouNotificationSaysWhichRequestAndWhyVaporLeftIt() {
        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(task()), nowSecs: 1_000)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record(
            state: .escalated, rationale: "It posts to a third-party service."
        )), nowSecs: 1_001)
        let intents = PoolReducer.reduce(state: &state, event: .taskUpdated(task(
            attention: TaskAttention(kind: .permission, message: "Waiting to approve a command", sinceSecs: 1_001),
            updatedAt: 1_002
        )), nowSecs: 1_002)
        XCTAssertEqual(intents.count, 1)
        XCTAssertEqual(intents[0].identifier, "needs_you:task-1")
        XCTAssertEqual(intents[0].body, "Approve to run: npm run seo:indexnow\nIt posts to a third-party service.")
    }

    func testAnApprovalVaporMadeDoesNotNotify() {
        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(task()), nowSecs: 1_000)
        XCTAssertTrue(PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .reviewing)), nowSecs: 1_001).isEmpty)
        XCTAssertTrue(PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .approved, decidedAt: 1_003)), nowSecs: 1_003).isEmpty)
    }

    private func waiting(since: UInt64 = 1_000) -> TaskRecord {
        task(attention: TaskAttention(kind: .question, message: "Which branch?", sinceSecs: since))
    }

    private func intent(for task: TaskRecord) -> NotificationIntent {
        NotificationIntent(
            identifier: NeedsYouReminders.identifier(for: task),
            title: "Needs you",
            body: "",
            category: NotificationPolicy.needsYouCategory
        )
    }

    func testRemindersComeAfterTenMinutesThenEveryThirtyAndStop() {
        var reminders = NeedsYouReminders()
        let open = waiting()
        reminders.posted(intent(for: open), sinceSecs: 1_000, nowSecs: 1_000)

        XCTAssertTrue(reminders.due(needsYou: [open], nowSecs: 1_000 + 599).isEmpty)
        let first = reminders.due(needsYou: [open], nowSecs: 1_000 + 600)
        XCTAssertEqual(first.map(\.identifier), ["needs_you:task-1"])
        XCTAssertEqual(first.first?.title, "Needs you · sitemap")
        XCTAssertTrue(first.first?.body.hasPrefix("Waiting 10 minutes.") ?? false)

        var now: UInt64 = 1_600
        XCTAssertTrue(reminders.due(needsYou: [open], nowSecs: now + 1_799).isEmpty)
        for _ in 1..<NeedsYouReminders.maxReminders {
            now += 1_800
            XCTAssertEqual(reminders.due(needsYou: [open], nowSecs: now).count, 1)
        }
        XCTAssertTrue(reminders.due(needsYou: [open], nowSecs: now + 100_000).isEmpty, "capped")
    }

    func testOpeningVaporStopsReminders() {
        var reminders = NeedsYouReminders()
        let open = waiting()
        reminders.posted(intent(for: open), sinceSecs: 1_000, nowSecs: 1_000)
        reminders.markSeen()
        XCTAssertTrue(reminders.due(needsYou: [open], nowSecs: 10_000).isEmpty)
    }

    func testAnAnsweredRequestIsWithdrawn() {
        var reminders = NeedsYouReminders()
        let open = waiting()
        reminders.posted(intent(for: open), sinceSecs: 1_000, nowSecs: 1_000)
        XCTAssertEqual(reminders.reconcile(needsYou: [open]).withdraw, [])
        XCTAssertEqual(reminders.reconcile(needsYou: []).withdraw, ["needs_you:task-1"])
        XCTAssertTrue(reminders.open.isEmpty)
        XCTAssertTrue(reminders.due(needsYou: [], nowSecs: 99_999).isEmpty)
    }

    /// Regression: a second request inside the reducer's 20 s cooldown got no notification
    /// of its own, and dropping the open entry left the first banner up for good.
    func testANewRequestUnderAnOpenNotificationIsRefreshedNotForgotten() {
        var reminders = NeedsYouReminders()
        reminders.posted(intent(for: waiting()), sinceSecs: 1_000, nowSecs: 1_000)

        let next = waiting(since: 1_010)
        let changes = reminders.reconcile(needsYou: [next])
        XCTAssertEqual(changes.withdraw, [])
        XCTAssertEqual(changes.refresh.map(\.id), ["task-1"])
        XCTAssertEqual(reminders.open["needs_you:task-1"]?.sinceSecs, 1_010, "kept and moved to the new request")
        XCTAssertTrue(reminders.reconcile(needsYou: [next]).refresh.isEmpty, "refreshed once")
        XCTAssertEqual(reminders.reconcile(needsYou: []).withdraw, ["needs_you:task-1"])
    }

    func testARemindersBodyRepeatsTheRequest() {
        var reminders = NeedsYouReminders()
        let open = task(attention: TaskAttention(kind: .permission, message: "Waiting to approve a command", sinceSecs: 1_000))
        reminders.posted(intent(for: open), sinceSecs: 1_000, nowSecs: 1_000)
        let due = reminders.due(needsYou: [open], nowSecs: 1_600) { _ in
            self.record(state: .escalated, rationale: "It posts to a third-party service.")
        }
        XCTAssertEqual(due.first?.body, "Waiting 10 minutes. Approve to run: npm run seo:indexnow\nIt posts to a third-party service.")
    }

    // spec[verify session.switch.shown]
    func testASwitchKeepsItsReasonAndCarriesTheVaporMark() throws {
        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(HandoffReceipt(
            sessionId: "wrap-1", swapEpoch: 1, fromAccount: "agy-work", toAccount: "claude-1",
            toProvider: .claude, committedAtSecs: 1_010, reason: "5h rate limit reached"
        )), nowSecs: 1_010)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .approved, requestedAt: 1_000, decidedAt: 1_002)), nowSecs: 1_002)

        let rows = state.activity(for: task())
        XCTAssertEqual(rows.map(\.id), ["switch:wrap-1:1", "approval:wrap-1/1"])
        XCTAssertEqual(rows.map(\.byVapor), [true, true])
        guard case .switched(let receipt) = rows[0].kind else { return XCTFail() }
        XCTAssertEqual(ApprovalPresentation.switchReason(receipt), "5h rate limit reached")
        XCTAssertEqual(
            ApprovalPresentation.switchLine(receipt, label: { $0 }),
            "Moved from agy-work to claude-1 (Claude)"
        )
    }

    // A copy Vapor had the client make is a row with the Vapor mark, beside the switch it
    // belongs to. An older app reads the same bytes as an unknown event.
    func testANativeSessionCopyIsARowWithTheVaporMark() throws {
        let json = """
        {"type": "native_session_copied", "session_id": "wrap-1", "account_id": "claude-2",
         "provider": "claude", "from_id": "0f8e6c1a-aaaa-4bbb-8ccc-0123456789ab",
         "to_id": "0f8e6c1a-bbbb-4bbb-8ccc-0123456789ab", "copied_at_secs": 1012,
         "outcome": "continued"}
        """
        let event = try JSONDecoder().decode(PoolEvent.self, from: Data(json.utf8))
        guard case .nativeSessionCopied(let copy) = event else { return XCTFail("\(event)") }
        XCTAssertEqual(copy.toId, "0f8e6c1a-bbbb-4bbb-8ccc-0123456789ab")
        XCTAssertEqual(copy.outcome, .continued)
        let encoded = try JSONEncoder().encode(event)
        XCTAssertEqual(try JSONDecoder().decode(PoolEvent.self, from: encoded), event)

        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(HandoffReceipt(
            sessionId: "wrap-1", swapEpoch: 1, fromAccount: "claude-1", toAccount: "claude-2",
            toProvider: .claude, committedAtSecs: 1_010
        )), nowSecs: 1_010)
        XCTAssertEqual(PoolReducer.reduce(state: &state, event: event, nowSecs: 1_012), [])
        // The same report twice is one row.
        _ = PoolReducer.reduce(state: &state, event: event, nowSecs: 1_013)
        let passedOver = NativeSessionCopy(
            sessionId: "wrap-1", accountId: "claude-3", provider: .claude,
            fromId: copy.fromId, toId: nil, copiedAtSecs: 1_005, outcome: .removed
        )
        _ = PoolReducer.reduce(state: &state, event: .nativeSessionCopied(passedOver), nowSecs: 1_013)

        let rows = state.activity(for: task())
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows[0].id.hasPrefix("copy:wrap-1:claude-2:"))
        XCTAssertEqual(rows[1].id, "switch:wrap-1:1")
        XCTAssertEqual(rows.map(\.byVapor), [true, true, true])
        XCTAssertEqual(ApprovalPresentation.copyOutcome(copy), "Vapor copied the session's history")
        XCTAssertEqual(
            ApprovalPresentation.copyLine(copy, label: { $0 }),
            "Copied from another login to claude-2 (Claude)"
        )
        guard case .copied(let removed) = rows[2].kind else { return XCTFail() }
        XCTAssertEqual(ApprovalPresentation.copyOutcome(removed), "Vapor removed an unused copy")

        // An outcome from a newer daemon, and a report from before `outcome`, both read.
        let newer = try JSONDecoder().decode(PoolEvent.self, from: Data(json.replacingOccurrences(of: "continued", with: "archived").utf8))
        guard case .nativeSessionCopied(let later) = newer else { return XCTFail() }
        XCTAssertEqual(later.outcome, .unknown("archived"))
        let older = try JSONDecoder().decode(PoolEvent.self, from: Data(json.replacingOccurrences(of: "\"outcome\": \"continued\"", with: "\"extra\": 1").utf8))
        guard case .nativeSessionCopied(let earlier) = older else { return XCTFail() }
        XCTAssertEqual(earlier.outcome, .continued)
        XCTAssertEqual(ApprovalPresentation.copyOutcome(later), "Vapor made a copy")
        // History Vapor placed and left, because the passed-over client changed it.
        let placed = try JSONDecoder().decode(PoolEvent.self, from: Data(json.replacingOccurrences(of: "continued", with: "placement_kept").utf8))
        guard case .nativeSessionCopied(let left) = placed else { return XCTFail() }
        XCTAssertEqual(left.outcome, .placementKept)
        XCTAssertEqual(ApprovalPresentation.copyOutcome(left), "Vapor left the session's history in place")
        XCTAssertEqual(try JSONDecoder().decode(PoolEvent.self, from: JSONEncoder().encode(placed)), placed)

        // A copy whose id the wrapper never found reads without one.
        let unfound = try JSONDecoder().decode(PoolEvent.self, from: Data(json.replacingOccurrences(of: "\"0f8e6c1a-bbbb-4bbb-8ccc-0123456789ab\"", with: "null").utf8))
        guard case .nativeSessionCopied(let noId) = unfound else { return XCTFail() }
        XCTAssertNil(noId.toId)

        // A later report of the same copy replaces its row instead of adding one.
        _ = PoolReducer.reduce(state: &state, event: unfound, nowSecs: 1_014)
        XCTAssertEqual(state.activity(for: task()).count, 3)
    }

    func testASwitchReasonIsOneLineAndAbsentWhenEmpty() throws {
        func receipt(_ reason: String?) -> HandoffReceipt {
            HandoffReceipt(
                sessionId: "wrap-1", swapEpoch: 1, fromAccount: "a", toAccount: "b",
                toProvider: .codex, committedAtSecs: 1_000, reason: reason
            )
        }
        XCTAssertNil(ApprovalPresentation.switchReason(receipt(nil)))
        XCTAssertNil(ApprovalPresentation.switchReason(receipt("")))
        XCTAssertNil(ApprovalPresentation.switchReason(receipt("  \n \n")))
        XCTAssertEqual(
            ApprovalPresentation.switchReason(receipt("Weekly limit reached\n  resets in 2d ")),
            "Weekly limit reached resets in 2d"
        )
        let long = ApprovalPresentation.switchReason(receipt(String(repeating: "x", count: 400)), limit: 40)
        XCTAssertEqual(long?.count, 40)
        XCTAssertEqual(long?.hasSuffix("…"), true)

        // An older daemon's receipt has no reason, and the app writes none back.
        let encoded = try JSONEncoder().encode(receipt(nil))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["reason"])
    }

    // MARK: - Review regressions

    /// Regression: a local daemon sends events with no host but stamps its host id on the
    /// sessions it lists, so keying by (nil, session) hid every row from the session view.
    func testALocalEventWithNoHostShowsOnAHostStampedSession() {
        var state = connected()
        var stamped = task(attention: TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 1_001))
        stamped.hostId = "this-mac"
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(stamped), nowSecs: 1_000)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record(state: .escalated)), nowSecs: 1_001)
        _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(HandoffReceipt(
            sessionId: "wrap-1", swapEpoch: 1, fromAccount: "a", toAccount: "b", toProvider: .claude, committedAtSecs: 1_002
        )), nowSecs: 1_002)
        XCTAssertEqual(state.activity(for: stamped).count, 2)
        XCTAssertEqual(state.escalatedApproval(for: stamped)?.approvalId, "wrap-1/1")
        // A different Mac's record for the same session id stays out.
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record("wrap-1/9", state: .approved)), nowSecs: 1_003, hostId: "other-mac")
        XCTAssertEqual(state.activity(for: stamped).count, 2)
    }

    /// Regression: a `reviewing` copy arriving late replaced an `escalated` one.
    func testALateReviewingDoesNotUndoAnEscalation() {
        var log = SessionActivityLog()
        log.apply(record(state: .escalated, requestedAt: 1_000, decidedAt: 1_005), hostId: nil)
        log.apply(record(state: .reviewing, requestedAt: 1_000), hostId: nil)
        XCTAssertEqual(log.escalated(for: SessionKey(hostId: nil, sessionId: "wrap-1"))?.state, .escalated)
        log.apply(record(state: .answered, requestedAt: 1_000, decidedAt: 1_009), hostId: nil)
        XCTAssertNil(log.escalated(for: SessionKey(hostId: nil, sessionId: "wrap-1")))
    }

    func testAnEscalationOnlyDescribesASessionWaitingOnAPermissionAndTheNewestWins() {
        var state = connected()
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(task()), nowSecs: 1_000)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record("wrap-1/1", state: .escalated, requestedAt: 1_000)), nowSecs: 1_000)
        _ = PoolReducer.reduce(state: &state, event: .approvalUpdated(record("wrap-1/2", state: .escalated, summary: "git push", requestedAt: 1_100)), nowSecs: 1_100)
        XCTAssertNil(state.escalatedApproval(for: task()), "not waiting")
        XCTAssertNil(state.escalatedApproval(for: task(attention: TaskAttention(kind: .question, message: "?", sinceSecs: 1_100))))
        let waitingOnPermission = task(attention: TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 1_100))
        XCTAssertEqual(state.escalatedApproval(for: waitingOnPermission)?.summary, "git push")
    }

    func testLookingUpAnApprovalUsesTheSameExactHostAndSessionAsReconnect() {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        var log = SessionActivityLog()
        log.apply(record(session: composed, state: .escalated), hostId: composed)
        let intended = SessionKey(hostId: composed, sessionId: composed)
        XCTAssertNotNil(log.escalated(for: intended))
        for other in [SessionKey(hostId: composed, sessionId: decomposed), SessionKey(hostId: decomposed, sessionId: composed)] {
            XCTAssertNil(log.escalated(for: other))
            XCTAssertTrue(log.entries(for: other).isEmpty)
        }
        log.dropOpen(keeping: [SessionKey(hostId: decomposed, sessionId: composed)])
        XCTAssertNil(log.escalated(for: intended))
    }

    func testReconnectSeesWaitingSessionsBeyondTheDisplayCapAndReplaysNewerEvents() throws {
        let wait = TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 1_000)
        var older = task("task:old", session: "older", attention: wait)
        older.hostId = "mac"
        let newer = (0..<PoolState.maxTrackedTasks).map { task("later-\($0)", session: "s-\($0)", updatedAt: 2_000 + UInt64($0)) }
        let rows = String(decoding: try JSONEncoder().encode([older] + newer), as: UTF8.self)
        // Each reconnect receives the same full history. Decode its immutable
        // frame once, then replay it against a fresh feed and state every time.
        func frame(_ raw: String) throws -> SurfaceFrame {
            try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8))
        }
        let connected = try frame(#"{"kind":"connected","sequence":3}"#)
        let history = try frame(#"{"kind":"http","sequence":5,"started_sequence":3,"status":200,"resource":"tasks","body":\#(rows)}"#)
        func confirmed(after event: PoolEvent?) throws -> Bool {
            var state = PoolState(), feed = SurfaceFeed()
            state.activity.apply(record("older/1", session: "older", state: .escalated), hostId: nil)
            _ = feed.apply(connected, state: &state, now: 3_000)
            if let event {
                let body = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
                let update = try frame(#"{"kind":"event","sequence":4,"body":\#(body)}"#)
                _ = feed.apply(update, state: &state, now: 3_000)
            }
            _ = feed.apply(history, state: &state, now: 3_000)
            XCTAssertEqual(state.tasks.count, PoolState.maxTrackedTasks)
            XCTAssertFalse(state.tasks.contains { $0.id == older.id })
            return state.escalatedApproval(for: older) != nil
        }
        XCTAssertTrue(try confirmed(after: nil))
        XCTAssertTrue(try confirmed(after: .taskUpdated(task(older.id, session: "older", updatedAt: 999))))
        XCTAssertFalse(try confirmed(after: .taskUpdated(task(older.id, session: "older", updatedAt: 1_001))))
        XCTAssertFalse(try confirmed(after: .taskRemoved(taskId: older.id)))
    }

    func testTaskEventsRespectBareLocalIDsAndAmbiguousHostsDuringReplay() {
        var a = task("id:with%punctuation", session: "first", attention: TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 500))
        let bare = a
        a.hostId = "mac"
        var b = task(a.id, session: "second", updatedAt: 2_000)
        let done = b
        b.hostId = "studio"
        let key = NeedsYouReminders.identifier(for: a)
        let bareKey = NeedsYouReminders.identifier(for: bare)

        var only = NeedsYouNotificationSnapshot([a], collectingPermissionWaits: true)
        XCTAssertEqual(only.apply(.taskRemoved(taskId: a.id), host: nil), key)
        XCTAssertTrue(only.takePermissionWaits().isEmpty)
        var local = NeedsYouNotificationSnapshot([bare], collectingPermissionWaits: true)
        XCTAssertEqual(local.apply(.taskRemoved(taskId: a.id), host: a.hostId), bareKey)
        XCTAssertTrue(local.takePermissionWaits().isEmpty)
        var replay = NeedsYouNotificationSnapshot([a], collectingPermissionWaits: true)
        XCTAssertEqual(replay.apply(.taskUpdated(done), host: nil), key)
        XCTAssertTrue(replay.openIdentifiers.isEmpty)
        XCTAssertTrue(replay.takePermissionWaits().isEmpty)
        var both = NeedsYouNotificationSnapshot([a, b], collectingPermissionWaits: true)
        XCTAssertNil(both.apply(.taskRemoved(taskId: a.id), host: nil))
        XCTAssertNil(both.apply(.taskUpdated(done), host: nil))
        XCTAssertNil(both.apply(.taskRemoved(taskId: a.id), host: "unrelated"))
        XCTAssertEqual(both.openIdentifiers, [key])
        XCTAssertEqual(both.takePermissionWaits(), [SessionKey(hostId: a.hostId, sessionId: "first")])
        var exact = NeedsYouNotificationSnapshot([a, b, bare])
        XCTAssertEqual(exact.apply(.taskRemoved(taskId: a.id), host: nil), bareKey)
        XCTAssertEqual(exact.openIdentifiers, [key])
        var upgrade = NeedsYouNotificationSnapshot([bare], collectingPermissionWaits: true)
        XCTAssertNil(upgrade.apply(.taskUpdated(task(a.id, updatedAt: 999)), host: a.hostId))
        XCTAssertEqual(upgrade.openIdentifiers, [bareKey])
        XCTAssertEqual(upgrade.apply(.taskUpdated(a), host: nil), bareKey)
        XCTAssertEqual(upgrade.openIdentifiers, [key])
        XCTAssertEqual(upgrade.takePermissionWaits(), [SessionKey(hostId: a.hostId, sessionId: "first")])
        var legacy = NeedsYouNotificationSnapshot([bare, b])
        XCTAssertNil(legacy.apply(.taskRemoved(taskId: a.id), host: a.hostId))
        XCTAssertEqual(legacy.openIdentifiers, [bareKey])
        var pruned = NeedsYouNotificationSnapshot([a, b])
        pruned.retainOpen(among: [key])
        XCTAssertNil(pruned.apply(.taskRemoved(taskId: a.id), host: nil, onlyTracked: true))
        XCTAssertEqual(pruned.openIdentifiers, [key])
    }

    // spec[verify notification.needs-you.withdrawn]
    func testLargeReplayTracksNewHostsAndRejectsAmbiguousRemovals() {
        let wait = TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 500)
        let bare = task("task:%42", attention: wait)
        var first = bare, second = bare
        first.hostId = "mac:caf\u{e9}"
        second.hostId = "mac:cafe\u{301}"
        let firstKey = NeedsYouReminders.identifier(for: first)
        let secondKey = NeedsYouReminders.identifier(for: second)
        let bareKey = NeedsYouReminders.identifier(for: bare)
        XCTAssertNotEqual(firstKey, secondKey)

        // Exercise both the bounded set of hosts and the full scan.
        for count in [1, 20] {
            let history = (0..<PoolState.maxTrackedTasks).map { i in
                var row = task("older-\(i)")
                row.hostId = "host-\(i % count)"
                return row
            }
            var replay = NeedsYouNotificationSnapshot(history + [bare], collectingPermissionWaits: true)
            XCTAssertNil(replay.apply(.taskUpdated(task(bare.id, updatedAt: 999)), host: first.hostId))
            XCTAssertEqual(replay.openIdentifiers, [bareKey])
            XCTAssertEqual(replay.apply(.taskUpdated(first), host: nil), bareKey)
            var copy = replay
            XCTAssertNil(replay.apply(.taskUpdated(second), host: nil))
            XCTAssertNil(replay.apply(.taskRemoved(taskId: bare.id), host: nil))
            XCTAssertEqual(replay.openIdentifiers, [firstKey, secondKey])
            XCTAssertEqual(replay.apply(.taskRemoved(taskId: bare.id), host: first.hostId), firstKey)
            XCTAssertEqual(replay.apply(.taskRemoved(taskId: bare.id), host: nil), secondKey)
            XCTAssertTrue(replay.takePermissionWaits().isEmpty)
            XCTAssertEqual(copy.apply(.taskUpdated(task(bare.id, updatedAt: 1_001)), host: nil), firstKey)
            XCTAssertTrue(copy.openIdentifiers.isEmpty)

            var mixed = NeedsYouNotificationSnapshot(history + [bare, first])
            XCTAssertNil(mixed.apply(.taskRemoved(taskId: bare.id), host: second.hostId))
            XCTAssertEqual(mixed.apply(.taskRemoved(taskId: bare.id), host: nil), bareKey)
            mixed.retainOpen(among: [firstKey])
            XCTAssertNil(mixed.apply(.taskRemoved(taskId: bare.id), host: nil, onlyTracked: true))
            XCTAssertEqual(mixed.openIdentifiers, [firstKey])
        }
    }

    // spec[verify notification.needs-you.withdrawn]
    func testLongIdentifiersStillResolveAfterAnAmbiguousRemoval() {
        let history = (0..<PoolState.maxTrackedTasks).map { task("older-\($0)") }
        let long = String(repeating: "é", count: 129)
        for (id, host) in [(long, "first"), ("task", long)] {
            var first = task(id, attention: TaskAttention(kind: .permission, message: "Wait", sinceSecs: 500))
            first.hostId = host
            var second = first
            second.hostId = "other"
            var snapshot = NeedsYouNotificationSnapshot(history + [first, second])
            let remove = PoolEvent.taskRemoved(taskId: id)
            XCTAssertNil(snapshot.apply(remove, host: nil))
            XCTAssertEqual(snapshot.apply(remove, host: host), NeedsYouReminders.identifier(for: first))
            XCTAssertEqual(snapshot.apply(remove, host: nil), NeedsYouReminders.identifier(for: second))
            XCTAssertTrue(snapshot.openIdentifiers.isEmpty)
        }
    }

    // spec[verify notification.needs-you.withdrawn]
    func testOnlyRetainedDeliveriesCanSilenceAQuestionAndRemovalAllowsReuse() {
        let wait = TaskAttention(kind: .question, message: "Which release?", sinceSecs: 1_000)
        let history = (0..<(PoolState.maxTrackedTasks * 2)).map { task("older-\($0)", attention: wait) }
        var held = task("current", attention: wait)
        held.hostId = "mac"
        let id = NeedsYouReminders.identifier(for: held)
        var snapshot = NeedsYouNotificationSnapshot(history + [held])
        snapshot.retainOpen(among: [id])
        XCTAssertEqual(snapshot.openIdentifiers, [id])
        XCTAssertFalse(history.contains(where: snapshot.containsQuestion))
        XCTAssertTrue(snapshot.containsQuestion(held))
        var other = held
        other.hostId = "other"
        XCTAssertFalse(snapshot.containsQuestion(other))
        XCTAssertNil(snapshot.apply(.taskRemoved(taskId: held.id), host: "other", onlyTracked: true))
        XCTAssertTrue(snapshot.containsQuestion(held))

        XCTAssertEqual(snapshot.apply(.taskRemoved(taskId: held.id), host: held.hostId, onlyTracked: true), id)
        let reused = PoolEvent.taskUpdated(held)
        XCTAssertNil(snapshot.apply(reused, host: held.hostId, onlyTracked: true))
        XCTAssertTrue(snapshot.openIdentifiers.isEmpty)
        XCTAssertFalse(snapshot.containsQuestion(held))
        var state = connected()
        let intents = PoolReducer.reduce(state: &state, event: reused, nowSecs: 1_100, delivered: snapshot)
        XCTAssertEqual(intents.map(\.identifier), [id])
    }

    func testReplacementOnlyCountsAsDeliveredAfterPosting() {
        let first = task(attention: TaskAttention(kind: .question, message: "Caf\u{e9}?", sinceSecs: 1_000))
        let changed = task(attention: TaskAttention(kind: .question, message: "Cafe\u{301}?", sinceSecs: 1_000))
        let id = NeedsYouReminders.identifier(for: first)
        var delivered = NeedsYouNotificationSnapshot([first])
        delivered.retainOpen(among: [id])
        XCTAssertNil(delivered.apply(.taskUpdated(changed), host: nil, onlyTracked: true))
        XCTAssertEqual(delivered.openIdentifiers, [id])
        XCTAssertFalse(delivered.containsQuestion(changed))
        XCTAssertFalse(delivered.containsQuestion(first))
        delivered.postedQuestion(changed)
        XCTAssertTrue(delivered.containsQuestion(changed))
        XCTAssertFalse(delivered.containsQuestion(first))
    }

    func testNotificationSnapshotRequiresAnExactHostAndUsesTheSameRemovalKey() {
        var waiting = task("task:old", attention: TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 1_000))
        waiting.hostId = "caf\u{e9}"
        let id = NeedsYouReminders.identifier(for: waiting)
        var snapshot = NeedsYouNotificationSnapshot([waiting])
        var done = task(waiting.id, updatedAt: 2_000)
        done.hostId = waiting.hostId
        XCTAssertNil(snapshot.apply(.taskUpdated(done), host: "cafe\u{301}"))
        XCTAssertEqual(snapshot.openIdentifiers, [id])
        XCTAssertEqual(snapshot.apply(.taskRemoved(taskId: waiting.id), host: waiting.hostId), id)
        XCTAssertTrue(snapshot.openIdentifiers.isEmpty)
    }

    // spec[verify approval-request.left-needs-you]
    func testReconnectDoesNotAttributeAnOlderCommandToAReplacementPermission() throws {
        let wait = TaskAttention(kind: .permission, message: "Waiting for approval", sinceSecs: 1_000)
        func reconnect(_ attention: TaskAttention, event: Bool = false, fresh: Bool = false, offscreen: Bool = false) throws -> String? {
            var state = PoolState(), feed = SurfaceFeed()
            @discardableResult func apply(_ raw: String) throws -> SurfaceUpdate {
                try feed.apply(JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 2_000)
            }
            var before = task(attention: wait)
            before.hostId = "mac"
            PoolReducer.setTasks(state: &state, tasks: [before])
            state.activity.apply(record(state: .escalated, summary: "old command"), hostId: nil)
            try apply(#"{"kind":"connected","sequence":3}"#)
            let snapshot = PoolSnapshot(generatedAtSecs: 1_000, accounts: [])
            let body = String(decoding: try JSONEncoder().encode(PoolEvent.snapshot(snapshot)), as: UTF8.self)
            try apply(#"{"kind":"event","sequence":4,"body":\#(body)}"#)
            if fresh {
                let next = record("wrap-1/2", state: .escalated, summary: "new command", requestedAt: 1_001)
                let value = String(decoding: try JSONEncoder().encode(PoolEvent.approvalUpdated(next)), as: UTF8.self)
                try apply(#"{"kind":"event","sequence":5,"body":\#(value)}"#)
            }
            var after = task(attention: attention, updatedAt: 1_001)
            after.hostId = "mac"
            if event {
                let value = String(decoding: try JSONEncoder().encode(PoolEvent.taskUpdated(after)), as: UTF8.self)
                let update = try apply(#"{"kind":"event","sequence":6,"body":\#(value)}"#)
                XCTAssertEqual(update.intents.count, 1)
                XCTAssertFalse(try XCTUnwrap(update.intents.first).body.contains("old command"))
                XCTAssertEqual(state.escalatedApproval(for: after)?.summary, fresh ? "new command" : nil)
            }
            var list = [event ? before : after]
            if offscreen {
                list += (0..<PoolState.maxTrackedTasks).map { task("other-\($0)", session: "wrap-other-\($0)", updatedAt: 2_002) }
            }
            let rows = String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
            try apply(#"{"kind":"http","sequence":7,"started_sequence":3,"status":200,"resource":"tasks","body":\#(rows)}"#)
            if offscreen { XCTAssertFalse(state.tasks.contains { $0.id == after.id }) }
            else { XCTAssertEqual(state.tasks.first?.attention, attention) }
            return state.escalatedApproval(for: after)?.summary
        }
        let later = TaskAttention(kind: .permission, message: wait.message, sinceSecs: 1_001)
        let replaced = TaskAttention(kind: .permission, message: "Request 2. " + wait.message, sinceSecs: wait.sinceSecs)
        XCTAssertNil(try reconnect(later))
        XCTAssertNil(try reconnect(replaced))
        XCTAssertNil(try reconnect(later, event: true))
        XCTAssertNil(try reconnect(later, offscreen: true))
        XCTAssertEqual(try reconnect(wait, offscreen: true), "old command")
        XCTAssertEqual(try reconnect(wait), "old command")
        XCTAssertEqual(try reconnect(later, fresh: true), "new command")
        XCTAssertEqual(try reconnect(later, event: true, fresh: true), "new command")
    }

    func testOnlyANewerEventOnTheSameHostCanRetireAPermission() throws {
        var state = PoolState(), feed = SurfaceFeed()
        func apply(_ raw: String) throws {
            _ = try feed.apply(JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 2_000)
        }
        let wait = TaskAttention(kind: .permission, message: "Waiting for approval", sinceSecs: 1_000)
        var a = task(attention: wait), b = a
        a.hostId = "caf\u{e9}"
        b.hostId = "cafe\u{301}"
        PoolReducer.setTasks(state: &state, tasks: [a, b])
        state.activity.apply(record(state: .escalated, summary: "A"), hostId: a.hostId)
        state.activity.apply(record(state: .escalated, summary: "B"), hostId: b.hostId)
        try apply(#"{"kind":"connected","sequence":3}"#)
        for (index, replacement) in [task(updatedAt: 1_001), task(updatedAt: 999), task(updatedAt: 1_001)].enumerated() {
            var next = replacement
            if index != 0 { next.hostId = a.hostId }
            let body = String(decoding: try JSONEncoder().encode(PoolEvent.taskUpdated(next)), as: UTF8.self)
            try apply(#"{"kind":"event","sequence":\#(index + 4),"body":\#(body)}"#)
            XCTAssertEqual(state.escalatedApproval(for: a)?.summary, index < 2 ? "A" : nil)
            XCTAssertEqual(state.escalatedApproval(for: b)?.summary, "B")
        }
    }

    func testANewSocketRequestSurvivesTheFirstListEvenBeforeTaskAttention() throws {
        var state = PoolState(), feed = SurfaceFeed()
        func apply(_ raw: String) throws {
            _ = feed.apply(try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 2_000)
        }
        let sent = record("wrap-1/2", state: .escalated)
        state.activity.apply(record("wrap-1/1", state: .reviewing), hostId: nil)
        state.activity.apply(sent, hostId: nil)
        state.activity.apply(record("wrap-1/3", state: .reviewing), hostId: nil)
        try apply(#"{"kind":"connected","sequence":3}"#)
        for (index, approval) in [sent, record("wrap-1/3", state: .escalated), record("wrap-1/4", state: .reviewing)].enumerated() {
            let event = String(decoding: try JSONEncoder().encode(PoolEvent.approvalUpdated(approval)), as: UTF8.self)
            try apply(#"{"kind":"event","sequence":\#(index + 4),"body":\#(event)}"#)
        }
        let rows = String(decoding: try JSONEncoder().encode([task()]), as: UTF8.self)
        try apply(#"{"kind":"http","sequence":7,"started_sequence":3,"status":200,"resource":"tasks","body":\#(rows)}"#)
        XCTAssertEqual(state.activity(for: task()).map(\.id).sorted(), ["approval:wrap-1/2", "approval:wrap-1/3", "approval:wrap-1/4"])
        let waiting = task(attention: TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 1_000))
        XCTAssertEqual(state.escalatedApproval(for: waiting)?.approvalId, "wrap-1/3")
        try apply(#"{"kind":"connected","sequence":8}"#)
        try apply(#"{"kind":"reconnecting","sequence":9,"attempt":1,"delay_ms":500}"#)
        try apply(#"{"kind":"http","sequence":10,"started_sequence":9,"status":200,"resource":"tasks","body":\#(rows)}"#)
        XCTAssertEqual(state.activity(for: task()).count, 3, "an offline fallback cannot settle approvals")
        try apply(#"{"kind":"connected","sequence":11}"#)
        try apply(#"{"kind":"http","sequence":12,"started_sequence":11,"status":200,"resource":"tasks","body":\#(rows)}"#)
        XCTAssertTrue(state.activity(for: task()).isEmpty)
    }

    /// Regression: a request left open across a disconnect never got its final copy and
    /// showed as open forever.
    func testAReconnectDropsRequestsLeftOpenUnlessTheSessionIsWaiting() throws {
        var state = PoolState(), feed = SurfaceFeed()
        func apply(_ raw: String) throws {
            _ = feed.apply(try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 2_000)
        }
        PoolReducer.setTasks(state: &state, tasks: [task(), task("task-2", session: "wrap-2")])
        state.activity.apply(record("wrap-1/1", state: .reviewing), hostId: nil)
        state.activity.apply(record("wrap-1/2", state: .approved, decidedAt: 1_001), hostId: nil)
        state.activity.apply(record("wrap-2/1", session: "wrap-2", state: .escalated), hostId: nil)

        // A live refresh while connected keeps a request Vapor is still reviewing.
        let unchanged = String(decoding: try JSONEncoder().encode(state.tasks), as: UTF8.self)
        try apply(#"{"kind":"http","sequence":1,"status":200,"resource":"tasks","body":\#(unchanged)}"#)
        XCTAssertEqual(state.activity(for: task()).count, 2)

        try apply(#"{"kind":"reconnecting","sequence":2,"attempt":1,"delay_ms":1000}"#)
        try apply(#"{"kind":"connected","sequence":3}"#)
        let second = task("task-2", session: "wrap-2", attention: TaskAttention(kind: .permission, message: "Waiting", sinceSecs: 1_000))
        let rows = String(decoding: try JSONEncoder().encode([task(), second]), as: UTF8.self)
        try apply(#"{"kind":"http","sequence":4,"started_sequence":1,"status":200,"resource":"tasks","body":\#(unchanged)}"#)
        XCTAssertEqual(state.activity(for: task()).count, 2, "a list sent before the gap cannot settle an open request")
        try apply(#"{"kind":"http","sequence":5,"started_sequence":3,"status":200,"resource":"tasks","body":\#(rows)}"#)

        XCTAssertEqual(state.activity(for: task()).map(\.id), ["approval:wrap-1/2"], "the open copy is gone, the answer stays")
        XCTAssertEqual(state.escalatedApproval(for: second)?.approvalId, "wrap-2/1", "still waiting, so kept")
    }

    // spec[verify approval-request.left-needs-you]
    func testFallbackCannotAttachAnOldCommandToAReplacementWait() throws {
        enum Scenario: CaseIterable { case unchanged, replaced, missing, redial, socket, fresh, interrupted, beforeTask }
        for scenario in Scenario.allCases {
            var state = PoolState(), feed = SurfaceFeed()
            @discardableResult func apply(_ raw: String) throws -> SurfaceUpdate {
                try feed.apply(JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 2_000)
            }
            let before = task(attention: .init(kind: .permission, message: "Request A", sinceSecs: 1_000))
            let after = scenario == .unchanged ? before
                : task(attention: .init(kind: .permission, message: "Request B", sinceSecs: 1_002), updatedAt: 1_002)
            try apply(#"{"kind":"connected","sequence":1}"#)
            PoolReducer.setTasks(state: &state, tasks: [before])
            state.activity.apply(record(state: .escalated, summary: "old command"), hostId: nil)
            let rows = String(decoding: try JSONEncoder().encode([after]), as: UTF8.self)
            try apply(#"{"kind":"reconnecting","sequence":2,"attempt":3,"delay_ms":15000}"#)
            let missing = [.missing, .redial, .socket, .fresh, .interrupted, .beforeTask].contains(scenario)
            let fallback = missing ? "[]" : rows
            try apply(#"{"kind":"http","sequence":3,"started_sequence":2,"status":200,"resource":"tasks","body":\#(fallback)}"#)
            if missing {
                XCTAssertTrue(state.tasks.isEmpty)
                XCTAssertEqual(state.activity(for: before).count, 1, "An absent fallback row proves nothing")
            } else {
                XCTAssertEqual(state.escalatedApproval(for: after)?.summary, scenario == .unchanged ? "old command" : nil)
            }
            try apply(#"{"kind":"connected","sequence":4}"#)
            if scenario == .redial {
                try apply(#"{"kind":"reconnecting","sequence":5,"attempt":4,"delay_ms":15000}"#)
                try apply(#"{"kind":"http","sequence":6,"started_sequence":5,"status":200,"resource":"tasks","body":\#(rows)}"#)
                XCTAssertNil(state.escalatedApproval(for: after))
                try apply(#"{"kind":"connected","sequence":7}"#)
            }
            if [.fresh, .interrupted, .beforeTask].contains(scenario) {
                let next = record("wrap-1/2", state: .escalated, summary: "new command", requestedAt: 1_002)
                let value = String(decoding: try JSONEncoder().encode(PoolEvent.approvalUpdated(next)), as: UTF8.self)
                try apply(#"{"kind":"event","sequence":8,"body":\#(value)}"#)
            }
            if scenario == .socket || scenario == .interrupted {
                let value = String(decoding: try JSONEncoder().encode(PoolEvent.taskUpdated(after)), as: UTF8.self)
                try apply(#"{"kind":"event","sequence":9,"body":\#(value)}"#)
                XCTAssertEqual(state.escalatedApproval(for: after)?.summary, scenario == .socket ? nil : "new command")
            }
            if scenario == .interrupted {
                try apply(#"{"kind":"reconnecting","sequence":10,"attempt":2,"delay_ms":15000}"#)
                let third = task(attention: .init(kind: .permission, message: "Request C", sinceSecs: 1_003), updatedAt: 1_003)
                let later = String(decoding: try JSONEncoder().encode([third]), as: UTF8.self)
                try apply(#"{"kind":"http","sequence":11,"started_sequence":10,"status":200,"resource":"tasks","body":\#(later)}"#)
                XCTAssertNil(state.escalatedApproval(for: third))
                try apply(#"{"kind":"connected","sequence":12}"#)
                try apply(#"{"kind":"http","sequence":13,"started_sequence":12,"status":200,"resource":"tasks","body":\#(later)}"#)
                XCTAssertNil(state.escalatedApproval(for: third))
                continue
            }
            if scenario == .beforeTask {
                try apply(#"{"kind":"reconnecting","sequence":9,"attempt":1,"delay_ms":500}"#)
                try apply(#"{"kind":"connected","sequence":10}"#)
            }
            try apply(#"{"kind":"http","sequence":11,"started_sequence":10,"status":200,"resource":"tasks","body":\#(rows)}"#)
            XCTAssertEqual(state.tasks.first?.attention, after.attention)
            let current = scenario == .unchanged ? "old command" : [.fresh, .beforeTask].contains(scenario) ? "new command" : nil
            XCTAssertEqual(state.escalatedApproval(for: after)?.summary, current, String(describing: scenario))
            XCTAssertEqual(state.activity(for: after).count, current == nil ? 0 : 1, String(describing: scenario))
        }
    }

    // spec[verify approval-request.left-needs-you]
    func testWakeDropsThePreviousPermissionButKeepsTheSwitchAndReobservedID() throws {
        for refreshed in [false, true] {
            var state = PoolState(), feed = SurfaceFeed()
            func apply(_ raw: String) throws {
                _ = try feed.apply(JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)), state: &state, now: 2_000)
            }
            let a = task(attention: .init(kind: .permission, message: "First", sinceSecs: 1_000))
            let b = task(attention: .init(kind: .permission, message: "Second", sinceSecs: 1_001), updatedAt: 1_001)
            PoolReducer.setTasks(state: &state, tasks: [a])
            state.activity.apply(record(state: .escalated, summary: "old command"), hostId: nil)
            state.activity.apply(HandoffReceipt(sessionId: "wrap-1", swapEpoch: 1, fromAccount: "agy-work",
                                                toAccount: "claude-1", toProvider: .claude, committedAtSecs: 999), hostId: nil)
            PoolReducer.markDisconnected(state: &state)
            state.tasks = []
            feed = SurfaceFeed()
            try apply(#"{"kind":"connected","sequence":1}"#)
            if refreshed {
                let fresh = record(state: .escalated, summary: "new command", requestedAt: 1_001)
                let value = String(decoding: try JSONEncoder().encode(PoolEvent.approvalUpdated(fresh)), as: UTF8.self)
                try apply(#"{"kind":"event","sequence":2,"body":\#(value)}"#)
            }
            let rows = String(decoding: try JSONEncoder().encode([b]), as: UTF8.self)
            try apply(#"{"kind":"http","sequence":3,"started_sequence":1,"status":200,"resource":"tasks","body":\#(rows)}"#)
            XCTAssertEqual(state.escalatedApproval(for: b)?.summary, refreshed ? "new command" : nil)
            XCTAssertEqual(state.activity(for: b).last?.id, "switch:wrap-1:1")
            XCTAssertEqual(state.activity(for: b).count, refreshed ? 2 : 1)
        }
    }
}
