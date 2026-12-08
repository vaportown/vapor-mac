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
        XCTAssertTrue(state.activity(for: task()).isEmpty)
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

    func testAnAnsweredRequestIsWithdrawnAndANewOneInTheSameSessionIsNot() {
        var reminders = NeedsYouReminders()
        let open = waiting()
        reminders.posted(intent(for: open), sinceSecs: 1_000, nowSecs: 1_000)

        // A new request replaces the old one under the same identifier: nothing to withdraw.
        XCTAssertEqual(reminders.reconcile(needsYou: [waiting(since: 2_000)]), [])
        XCTAssertTrue(reminders.open.isEmpty)

        reminders.posted(intent(for: open), sinceSecs: 2_000, nowSecs: 2_000)
        XCTAssertEqual(reminders.reconcile(needsYou: [waiting(since: 2_000)]), [])
        XCTAssertEqual(reminders.reconcile(needsYou: []), ["needs_you:task-1"])
        XCTAssertTrue(reminders.due(needsYou: [], nowSecs: 99_999).isEmpty)
    }
}
