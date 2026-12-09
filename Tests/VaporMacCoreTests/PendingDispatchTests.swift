import XCTest
@testable import VaporMacCore

final class PendingDispatchTests: XCTestCase {
    private func queued(_ prompt: String, at secs: UInt64 = 1_000, host: String? = nil, id: String? = nil) -> PendingDispatch {
        PendingDispatch(
            id: id ?? "dispatch-\(prompt)-\(secs)",
            prompt: prompt,
            composerText: prompt,
            project: "vapor",
            provider: .claude,
            hostId: host,
            createdAtSecs: secs
        )
    }

    private func task(_ id: String, prompt: String, createdAt: UInt64 = 1_001, host: String? = nil,
                      state: TaskState = .launching, origin: TaskOrigin? = nil, headline: String = "") -> TaskRecord {
        TaskRecord(
            id: id, prompt: prompt, title: "", provider: .claude, cwd: "/src/vapor", project: "vapor",
            rexSession: "vapor", state: state, headline: headline, createdAtSecs: createdAt, updatedAtSecs: createdAt,
            hostId: host, origin: origin
        )
    }

    func testEnqueueListsNewestFirstAndShowsQueued() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("first", at: 1))
        ledger.enqueue(queued("second", at: 2))
        XCTAssertEqual(ledger.pending.map(\.prompt), ["second", "first"])
        XCTAssertEqual(ledger.pending[0].metaLine, "vapor · Queued")
        XCTAssertEqual(ledger.pending[0].title, "second")
    }

    func testResolveKeepsRowKeySoTheListMorphsInPlace() {
        var ledger = PendingDispatchLedger()
        let row = queued("fix lint")
        ledger.enqueue(row)
        let session = task("task-1", prompt: "fix lint", host: "studio")

        ledger.resolve(row.id, with: session)
        XCTAssertTrue(ledger.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: session), row.id)
        XCTAssertEqual(ledger.rowKey(for: task("task-2", prompt: "other")), "task-2")
    }

    func testReconcileLinksASessionThatArrivesBeforeTheReply() {
        var ledger = PendingDispatchLedger()
        let row = queued("add retries", at: 1_000)
        ledger.enqueue(row)
        let session = task("task-9", prompt: "  add retries\n", createdAt: 998)

        ledger.reconcile(tasks: [session])
        XCTAssertTrue(ledger.visible(selectedHostId: nil).isEmpty, "the session is drawn instead of the queued row")
        XCTAssertEqual(ledger.rowKey(for: session), row.id)

        // A refresh that started earlier drops the session for a moment: the queued row
        // comes back instead of the prompt vanishing from the list.
        ledger.reconcile(tasks: [])
        XCTAssertEqual(ledger.rowKey(for: session), row.id, "a link stays while its request is open")
        XCTAssertTrue(ledger.visible(selectedHostId: nil).isEmpty)

        // The late HTTP reply settles it, still under the queued row's key.
        ledger.resolve(row.id, with: session)
        XCTAssertTrue(ledger.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: session), row.id)
    }

    func testReconcileIgnoresOlderSessionsTerminalSessionsAndOtherMacs() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same prompt", at: 1_000, host: "studio"))
        ledger.reconcile(tasks: [
            task("old", prompt: "same prompt", createdAt: 900, host: "studio"),
            task("term", prompt: "same prompt", createdAt: 1_001, host: "studio", origin: .terminal),
            task("mini", prompt: "same prompt", createdAt: 1_001, host: "mini"),
        ])
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.aliases.isEmpty)
    }

    func testIdenticalPromptsStayTwoRowsMatchedInOrder() {
        var ledger = PendingDispatchLedger()
        let a = queued("run tests", at: 1_000, id: "a")
        let b = queued("run tests", at: 1_001, id: "b")
        ledger.enqueue(a)
        ledger.enqueue(b)

        let first = task("t1", prompt: "run tests", createdAt: 1_000)
        ledger.reconcile(tasks: [first])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["b"])
        XCTAssertEqual(ledger.rowKey(for: first), "a")

        let second = task("t2", prompt: "run tests", createdAt: 1_002)
        ledger.reconcile(tasks: [second, first])
        XCTAssertTrue(ledger.visible(selectedHostId: nil).isEmpty)
        XCTAssertEqual(ledger.rowKey(for: second), "b")
        XCTAssertEqual(ledger.rowKey(for: first), "a")
    }

    func testFailedRowsAreNotMatchedAndCanBeRequeued() {
        var ledger = PendingDispatchLedger()
        let row = queued("deploy")
        ledger.enqueue(row)
        ledger.fail(row.id, message: "vapord is not running\nretry later")
        XCTAssertEqual(ledger.pending[0].metaLine, "vapor · Couldn't start: vapord is not running retry later")

        ledger.reconcile(tasks: [task("t", prompt: "deploy")])
        XCTAssertEqual(ledger.pending.count, 1, "a failed row never adopts a session")

        XCTAssertEqual(ledger.requeue(row.id, nowSecs: 1_100)?.phase, .queued)
        XCTAssertNil(ledger.requeue(row.id, nowSecs: 1_100), "only a failed row can be requeued")
        XCTAssertEqual(ledger.remove(row.id)?.id, row.id)
        XCTAssertTrue(ledger.isEmpty)
    }

    func testReconcileForgetsLinksToSessionsThatLeftTheList() {
        var ledger = PendingDispatchLedger()
        let row = queued("x")
        ledger.enqueue(row)
        let session = task("t", prompt: "x")
        ledger.resolve(row.id, with: session)
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.aliases.count, 1)
        ledger.reconcile(tasks: [])
        XCTAssertTrue(ledger.aliases.isEmpty)
        XCTAssertTrue(ledger.isIdle)
    }

    func testLinksAreDroppedOnceTheSessionFinishesSoTheLedgerGoesIdle() {
        var ledger = PendingDispatchLedger()
        let row = queued("x")
        ledger.enqueue(row)
        ledger.resolve(row.id, with: task("t", prompt: "x"))
        ledger.reconcile(tasks: [task("t", prompt: "x", state: .working)])
        XCTAssertFalse(ledger.isIdle)
        ledger.reconcile(tasks: [task("t", prompt: "x", state: .exited)])
        XCTAssertTrue(ledger.isIdle, "no per-change cost after dispatched sessions are done")
    }

    func testResolveLinksEvenWhenTheReplyCarriesAnotherIdentity() {
        var ledger = PendingDispatchLedger()
        let row = queued("y")
        ledger.enqueue(row)
        let seen = task("t", prompt: "y")
        ledger.reconcile(tasks: [seen])
        let answered = task("t", prompt: "y", host: "studio")
        ledger.resolve(row.id, with: answered)
        XCTAssertEqual(ledger.rowKey(for: answered), row.id)
        XCTAssertEqual(ledger.rowKey(for: seen), seen.hostIdentity, "the provisional link is replaced")
    }

    func testDaemonFailureShowsOneRowWithRetryWhicheverMessageArrivesFirst() {
        // Event first: the queued row linked to the session, then the request fails.
        var eventFirst = PendingDispatchLedger()
        let row = queued("ship it", at: 1_000)
        eventFirst.enqueue(row)
        eventFirst.reconcile(tasks: [task("t", prompt: "ship it", createdAt: 1_000)])
        let failedTask = task("t", prompt: "ship it", createdAt: 1_000, state: .failed)
        eventFirst.fail(row.id, message: "rex refused")
        eventFirst.reconcile(tasks: [failedTask])
        XCTAssertEqual(eventFirst.visible(selectedHostId: nil).map(\.isFailed), [true])
        XCTAssertTrue(eventFirst.hides(failedTask))

        // Reply first: the failed row adopts the daemon's failed session when it arrives.
        var replyFirst = PendingDispatchLedger()
        replyFirst.enqueue(row)
        replyFirst.fail(row.id, message: "rex refused")
        replyFirst.reconcile(tasks: [failedTask])
        XCTAssertEqual(replyFirst.visible(selectedHostId: nil).count, 1)
        XCTAssertTrue(replyFirst.hides(failedTask))

        // A retry never adopts the session the failed attempt left behind.
        _ = replyFirst.requeue(row.id, nowSecs: 1_060)
        replyFirst.reconcile(tasks: [failedTask, task("old", prompt: "ship it", createdAt: 1_001)])
        XCTAssertEqual(replyFirst.visible(selectedHostId: nil).first?.phase, .queued)
        let retried = task("t2", prompt: "ship it", createdAt: 1_060)
        replyFirst.reconcile(tasks: [retried, failedTask])
        XCTAssertEqual(replyFirst.rowKey(for: retried), row.id)
    }

    // MARK: - Unanswered requests

    func testAQueuedRowSaysWhenItIsTakingLong() {
        let row = queued("slow", at: 1_000)
        XCTAssertEqual(row.metaLine(nowSecs: 1_009), "vapor · Queued")
        XCTAssertFalse(row.isSlow(nowSecs: 1_009))
        XCTAssertEqual(row.metaLine(nowSecs: 1_010), "vapor · Queued · taking longer than usual")
        XCTAssertTrue(row.isSlow(nowSecs: 1_010))
        XCTAssertEqual(row.stateLabel, "Queued")
    }

    func testATimedOutRowSaysTheSessionMayStillOpen() {
        var ledger = PendingDispatchLedger()
        let row = queued("slow daemon")
        ledger.enqueue(row)
        ledger.fail(row.id, message: "vapord on this Mac was reached but did not answer in time.", cause: .timedOut)
        let failed = ledger.pending[0]
        XCTAssertTrue(failed.isFailed)
        XCTAssertTrue(failed.mayStillStart)
        XCTAssertFalse(failed.isSlow(nowSecs: 9_999), "only a queued row is slow")
        XCTAssertEqual(failed.stateLabel, "No answer yet")
        XCTAssertEqual(failed.metaLine, "vapor · No answer yet · the session may still open")
        XCTAssertEqual(failed.failureMessage, "vapord on this Mac was reached but did not answer in time.")

        for cause in PendingDispatch.FailureCause.allCases {
            XCTAssertEqual(cause.mayStillStart, cause == .timedOut || cause == .interrupted, cause.rawValue)
        }
    }

    func testALateSessionTurnsTheTimedOutRowIntoItself() {
        var ledger = PendingDispatchLedger()
        let row = queued("add a divider", at: 1_000)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
        ledger.reconcile(tasks: [])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), [row.id])

        // The daemon opened the session 90 seconds after the app stopped waiting.
        let late = task("task-late", prompt: "add a divider", createdAt: 1_150)
        ledger.reconcile(tasks: [late])
        XCTAssertTrue(ledger.pending.isEmpty, "one prompt, one row: the session replaces it")
        XCTAssertEqual(ledger.rowKey(for: late), row.id, "under the same key, so the list changes one row in place")
        XCTAssertFalse(ledger.hides(late))
        XCTAssertTrue(ledger.unsettled.isEmpty)

        // The link lasts as long as the session is active, like an answered dispatch.
        ledger.reconcile(tasks: [task("task-late", prompt: "add a divider", createdAt: 1_150, state: .working)])
        XCTAssertEqual(ledger.rowKey(for: late), row.id)
    }

    func testATimeoutAfterTheSessionWasSeenKeepsTheSession() {
        var ledger = PendingDispatchLedger()
        let row = queued("ship it", at: 1_000)
        ledger.enqueue(row)
        let session = task("t", prompt: "ship it", createdAt: 1_001)
        ledger.reconcile(tasks: [session])

        // Only the answer was lost: the session is there, so nothing failed.
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
        XCTAssertTrue(ledger.pending.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: session), row.id)
        XCTAssertFalse(ledger.hides(session))
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.rowKey(for: session), row.id)
    }

    func testRetryAfterATimeoutNeverAdoptsTheFirstAttemptsSession() {
        var ledger = PendingDispatchLedger()
        let row = queued("run the suite", at: 1_000)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)

        // The person retries a minute later, then the first attempt's session shows up.
        XCTAssertEqual(ledger.requeue(row.id, nowSecs: 1_070)?.phase, .queued)
        let first = task("t1", prompt: "run the suite", createdAt: 1_002)
        ledger.reconcile(tasks: [first])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), [row.id], "the retry is still waiting for its own session")
        XCTAssertEqual(ledger.rowKey(for: first), first.hostIdentity, "the first attempt's session is its own row")

        let second = task("t2", prompt: "run the suite", createdAt: 1_071)
        ledger.reconcile(tasks: [second, first])
        XCTAssertTrue(ledger.visible(selectedHostId: nil).isEmpty)
        XCTAssertEqual(ledger.rowKey(for: second), row.id)
        XCTAssertEqual(ledger.rowKey(for: first), first.hostIdentity)
    }

    func testTwoIdenticalUnansweredPromptsStayTwoRowsUntilEachHasASession() {
        var ledger = PendingDispatchLedger()
        let a = queued("run tests", at: 1_000, id: "a")
        let b = queued("run tests", at: 1_002, id: "b")
        ledger.enqueue(a)
        ledger.enqueue(b)
        ledger.fail("a", message: "no answer", cause: .timedOut)
        ledger.fail("b", message: "no answer", cause: .timedOut)
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["b", "a"])

        let first = task("t1", prompt: "run tests", createdAt: 1_030)
        ledger.reconcile(tasks: [first])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["b"], "one session settles one row, the oldest")
        XCTAssertEqual(ledger.rowKey(for: first), "a")

        ledger.reconcile(tasks: [first])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["b"], "the same session is never counted twice")

        let second = task("t2", prompt: "run tests", createdAt: 1_040)
        ledger.reconcile(tasks: [second, first])
        XCTAssertTrue(ledger.pending.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: second), "b")
    }

    func testADaemonFailureSettlesAnUnansweredRowAsAKnownFailure() {
        var ledger = PendingDispatchLedger()
        let row = queued("deploy", at: 1_000)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)

        let failedTask = task("t", prompt: "deploy", createdAt: 1_004, state: .failed, headline: "rex refused\nthe pane")
        ledger.reconcile(tasks: [failedTask])
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.hides(failedTask), "still one row for one prompt")
        XCTAssertEqual(ledger.pending[0].failureCause, .refused)
        XCTAssertEqual(ledger.pending[0].failureMessage, "rex refused the pane")
        XCTAssertEqual(ledger.pending[0].stateLabel, "Couldn't start")
    }

    func testAnUnansweredRowOnlyAdoptsASessionFromItsOwnWindow() {
        var ledger = PendingDispatchLedger()
        let row = queued("same words", at: 1_000, host: "studio")
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
        let window = PendingDispatchLedger.lateAdoptionWindowSecs
        ledger.reconcile(tasks: [
            task("before", prompt: "same words", createdAt: 900, host: "studio"),
            task("too-late", prompt: "same words", createdAt: 1_001 + window, host: "studio"),
            task("other-mac", prompt: "same words", createdAt: 1_010, host: "mini"),
            task("typed", prompt: "same words", createdAt: 1_010, host: "studio", origin: .terminal),
        ])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), [row.id])
        XCTAssertTrue(ledger.aliases.isEmpty)

        ledger.reconcile(tasks: [task("in-time", prompt: "same words", createdAt: 1_000 + window, host: "studio")])
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testAnUnreachableDaemonLeavesAKnownFailure() {
        var ledger = PendingDispatchLedger()
        let row = queued("nothing sent")
        ledger.enqueue(row)
        ledger.fail(row.id, message: "Could not connect to vapord on this Mac. It may not be running.", cause: .unreachable)
        XCTAssertFalse(ledger.pending[0].mayStillStart)
        XCTAssertEqual(ledger.pending[0].stateLabel, "Couldn't start")
        ledger.reconcile(tasks: [task("t", prompt: "nothing sent")])
        XCTAssertEqual(ledger.pending.count, 1, "nothing reached the daemon, so no session is this row's")
    }

    // MARK: - Rows kept across a relaunch

    func testRestoreBringsQueuedRowsBackAsUnanswered() {
        var kept = PendingDispatchLedger()
        let failed = queued("failed before", at: 900, id: "failed")
        let waiting = queued("was queued", at: 1_000, id: "waiting")
        kept.enqueue(failed)
        kept.enqueue(waiting)
        kept.fail("failed", message: "rex refused")
        XCTAssertEqual(kept.unsettled.map(\.id), ["waiting", "failed"])

        var ledger = PendingDispatchLedger()
        ledger.restore(kept.unsettled, interruptedMessage: "Vapor quit first.")
        XCTAssertEqual(ledger.pending.map(\.id), ["waiting", "failed"], "the order is kept")
        XCTAssertEqual(ledger.pending[0].phase, .failed("Vapor quit first.", .interrupted))
        XCTAssertEqual(ledger.pending[0].metaLine, "vapor · Vapor quit before an answer · the session may still open")
        XCTAssertEqual(ledger.pending[1].phase, .failed("rex refused", .refused))

        // Restoring twice lists nothing twice.
        ledger.restore(kept.unsettled, interruptedMessage: "Vapor quit first.")
        XCTAssertEqual(ledger.pending.count, 2)

        // The session the daemon opened while the app was away replaces the restored row.
        let session = task("t", prompt: "was queued", createdAt: 1_003)
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.pending.map(\.id), ["failed"])
        XCTAssertEqual(ledger.rowKey(for: session), "waiting")
    }

    func testARowWithALinkedSessionIsNotKept() {
        var ledger = PendingDispatchLedger()
        let row = queued("linked")
        ledger.enqueue(row)
        XCTAssertEqual(ledger.unsettled.count, 1)
        ledger.reconcile(tasks: [task("t", prompt: "linked")])
        XCTAssertTrue(ledger.unsettled.isEmpty, "its session is listed, so nothing would be lost")
    }

    func testVisibleFollowsTheMacPicker() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("any", host: nil))
        ledger.enqueue(queued("studio", host: "studio"))
        ledger.enqueue(queued("mini", host: "mini"))
        XCTAssertEqual(ledger.visible(selectedHostId: nil).count, 3)
        XCTAssertEqual(Set(ledger.visible(selectedHostId: "studio").map(\.prompt)), ["any", "studio"])
    }
}
