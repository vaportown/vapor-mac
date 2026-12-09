import XCTest
@testable import VaporMacCore

final class PendingDispatchTests: XCTestCase {
    private func queued(_ prompt: String, at secs: UInt64 = 1_000, host: String? = nil, id: String? = nil,
                        connection: String? = nil, known: Set<String>? = nil) -> PendingDispatch {
        PendingDispatch(
            id: id ?? "dispatch-\(prompt)-\(secs)",
            prompt: prompt,
            composerText: prompt,
            project: "vapor",
            provider: .claude,
            hostId: host,
            connection: connection,
            knownSessions: known,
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
        XCTAssertEqual(failed.metaLine, "vapor · No answer yet · the session may open late")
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
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), [row.id], "the retry waits for its own session")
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
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"], "one session settles one row, the latest sent")
        XCTAssertEqual(ledger.rowKey(for: first), "b")

        ledger.reconcile(tasks: [first])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"], "the same session is never counted twice")

        let second = task("t2", prompt: "run tests", createdAt: 1_040)
        ledger.reconcile(tasks: [second, first])
        XCTAssertTrue(ledger.pending.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: second), "a")
    }

    func testADaemonFailureSettlesAnUnansweredRowAsAKnownFailure() {
        var ledger = PendingDispatchLedger()
        let row = queued("deploy", at: 1_000)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)

        let failedTask = task("t", prompt: "deploy", createdAt: 1_004, state: .failed, headline: "rex refused\nthe pane")
        ledger.reconcile(tasks: [failedTask])
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.hides(failedTask), "one row for one prompt")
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

    // MARK: - Review defects

    func testASessionForANewerQueuedPromptIsNotTakenByAnOlderUnansweredOne() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same prompt", at: 1_000, id: "a"))
        ledger.fail("a", message: "no answer", cause: .timedOut)
        // The same prompt is sent again, and its session reaches the list before its reply.
        ledger.enqueue(queued("same prompt", at: 1_100, id: "b"))
        let session = task("t-b", prompt: "same prompt", createdAt: 1_101)
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.rowKey(for: session), "b", "a request in flight comes before one that went unanswered")
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"])

        ledger.resolve("b", with: session)
        XCTAssertEqual(ledger.rowKey(for: session), "b")
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"], "the older prompt waits for its own session")
        XCTAssertEqual(ledger.unsettled.map(\.id), ["a"])
    }

    func testARefusedRetryNeverHidesTheFirstAttemptsRunningSession() {
        var ledger = PendingDispatchLedger()
        let row = queued("ship it", at: 1_000)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
        _ = ledger.requeue(row.id, nowSecs: 1_060)

        // The first attempt's session shows up while the retry is in flight and links to it.
        let first = task("t1", prompt: "ship it", createdAt: 1_061, state: .working)
        ledger.reconcile(tasks: [first])
        XCTAssertEqual(ledger.rowKey(for: first), row.id)

        // The retry is refused. The session is running: it is never hidden behind the row.
        ledger.fail(row.id, message: "rex refused", cause: .refused, tasks: [first])
        XCTAssertFalse(ledger.hides(first))
        XCTAssertEqual(ledger.rowKey(for: first), first.hostIdentity, "it shows as its own row")
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.isFailed), [true])
        ledger.reconcile(tasks: [first])
        XCTAssertFalse(ledger.hides(first))

        // Dismissing the row leaves nothing behind.
        ledger.remove(row.id)
        ledger.reconcile(tasks: [first])
        XCTAssertFalse(ledger.hides(first))
        XCTAssertTrue(ledger.isIdle)
    }

    func testASessionThatIsNoLongerFailedIsNeverLeftHidden() {
        var ledger = PendingDispatchLedger()
        let row = queued("flaky", at: 1_000)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "rex refused")
        let failed = task("t", prompt: "flaky", createdAt: 1_001, state: .failed)
        ledger.reconcile(tasks: [failed])
        XCTAssertTrue(ledger.hides(failed))
        ledger.reconcile(tasks: [task("t", prompt: "flaky", createdAt: 1_001, state: .working)])
        XCTAssertFalse(ledger.hides(failed), "only a failed session is drawn as its failed row")
    }

    func testAnAnswerPutsBackARowThatWasShownAsTheAnsweredSession() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same prompt", at: 1_000, id: "a"))
        ledger.fail("a", message: "no answer", cause: .timedOut)
        ledger.enqueue(queued("same prompt", at: 1_100, id: "b"))

        // The older prompt's late session arrives first and is taken for the one in flight.
        let late = task("t-a", prompt: "same prompt", createdAt: 1_099)
        ledger.reconcile(tasks: [late])
        XCTAssertEqual(ledger.rowKey(for: late), "b")
        // The newer prompt's own session arrives and is taken for the unanswered row.
        let own = task("t-b", prompt: "same prompt", createdAt: 1_101)
        ledger.reconcile(tasks: [own, late])
        XCTAssertEqual(ledger.rowKey(for: own), "a")
        XCTAssertTrue(ledger.visible(selectedHostId: nil).isEmpty)

        // The answer names the session. Both guesses are undone and no row is stranded.
        ledger.resolve("b", with: own)
        XCTAssertEqual(ledger.rowKey(for: own), "b")
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"], "the unanswered row is listed again")
        ledger.reconcile(tasks: [own, late])
        XCTAssertEqual(ledger.rowKey(for: late), "a", "and takes the session that was its own")
        XCTAssertEqual(ledger.rowKey(for: own), "b")
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testARetrysAnswerFreesTheFirstAttemptsSessionCreatedAfterTheRetry() {
        var ledger = PendingDispatchLedger()
        let row = queued("run the suite", at: 1_000, known: [])
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
        XCTAssertEqual(ledger.requeue(row.id, nowSecs: 1_070, knownSessions: ["other"])?.knownSessions, ["other"])

        // The slow daemon opens the first attempt's session after the retry was sent. It
        // cannot be told from the retry's own, so it is shown under the row for now.
        let first = task("t1", prompt: "run the suite", createdAt: 1_072)
        ledger.reconcile(tasks: [first])
        XCTAssertEqual(ledger.rowKey(for: first), row.id)

        // The retry's answer names another session: the first one shows as its own row.
        let second = task("t2", prompt: "run the suite", createdAt: 1_075)
        ledger.resolve(row.id, with: second)
        ledger.reconcile(tasks: [second, first])
        XCTAssertEqual(ledger.rowKey(for: second), row.id)
        XCTAssertEqual(ledger.rowKey(for: first), first.hostIdentity)
        XCTAssertFalse(ledger.hides(first))
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testASessionListedWhenThePromptWasSentIsNeverItsOwn() {
        var ledger = PendingDispatchLedger()
        let row = queued("same words", at: 1_000, known: ["listed"])
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
        // Listed before the send, though the daemon's clock puts it after.
        ledger.reconcile(tasks: [task("listed", prompt: "same words", createdAt: 1_004)])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), [row.id])
        XCTAssertTrue(ledger.aliases.isEmpty)
    }

    func testADaemonWithAnotherClockIsMatchedByTheSessionsItHadNotListed() {
        let tolerance = PendingDispatchLedger.clockToleranceSecs
        for skew in [-Int64(tolerance) + 10, -120, 120] {
            var ledger = PendingDispatchLedger()
            let row = queued("add a divider", at: 10_000, known: ["listed"])
            ledger.enqueue(row)
            ledger.fail(row.id, message: "no answer", cause: .timedOut)
            // Opened 20 s after the send, stamped by a clock `skew` seconds from this Mac's.
            let late = task("new", prompt: "add a divider", createdAt: UInt64(10_020 + skew))
            ledger.reconcile(tasks: [late, task("listed", prompt: "add a divider", createdAt: UInt64(9_990 + skew))])
            XCTAssertTrue(ledger.pending.isEmpty, "skew \(skew)")
            XCTAssertEqual(ledger.rowKey(for: late), row.id, "skew \(skew)")
        }

        // The clock is a second guard: a session stamped far from the send is not this prompt's.
        var ledger = PendingDispatchLedger()
        let row = queued("add a divider", at: 10_000, known: [])
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
        let window = PendingDispatch.lateSessionWindowSecs
        ledger.reconcile(tasks: [
            task("long-before", prompt: "add a divider", createdAt: 10_000 - tolerance - 1),
            task("long-after", prompt: "add a divider", createdAt: 10_000 + window + tolerance + 1),
        ])
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.aliases.isEmpty)

        // A row that did not record the listed sessions keeps the tight bound.
        var legacy = PendingDispatchLedger()
        legacy.enqueue(queued("add a divider", at: 10_000))
        legacy.reconcile(tasks: [task("older", prompt: "add a divider", createdAt: 9_990)])
        XCTAssertTrue(legacy.aliases.isEmpty)
    }

    func testARowIsListedAndMatchedOnlyOnTheConnectionItWasSentOn() {
        var ledger = PendingDispatchLedger()
        let row = queued("deploy", at: 1_000, connection: "local:http://127.0.0.1:7845", known: [])
        let old = queued("older build", at: 900)
        ledger.enqueue(old)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)

        let relay = PendingDispatchLedger.Scope(connection: "relay:vapor.town", hostCount: 1)
        XCTAssertEqual(ledger.visible(selectedHostId: nil, connection: relay.connection).map(\.id), [old.id],
                       "a row from before connections were recorded is listed everywhere")
        let session = task("t", prompt: "deploy", createdAt: 1_010)
        ledger.reconcile(tasks: [session], scope: relay)
        XCTAssertEqual(ledger.rowKey(for: session), session.hostIdentity, "another daemon's session is not this prompt's")
        XCTAssertEqual(ledger.unsettled.map(\.id), [row.id, old.id], "and the row is kept for its own connection")

        let local = PendingDispatchLedger.Scope(connection: "local:http://127.0.0.1:7845", hostCount: 1)
        XCTAssertEqual(ledger.visible(selectedHostId: nil, connection: local.connection).map(\.id), [row.id, old.id])
        ledger.reconcile(tasks: [session], scope: local)
        XCTAssertEqual(ledger.rowKey(for: session), row.id)
    }

    func testAnUnansweredPromptAimedAtNoMacAdoptsOnlyWhereThereIsOneMac() {
        func unanswered() -> PendingDispatchLedger {
            var ledger = PendingDispatchLedger()
            ledger.enqueue(queued("same words", at: 1_000, id: "row", known: []))
            ledger.fail("row", message: "no answer", cause: .timedOut)
            return ledger
        }
        let session = task("t", prompt: "same words", createdAt: 1_010, host: "mini")

        var several = unanswered()
        several.reconcile(tasks: [session], scope: .init(connection: nil, hostCount: 2))
        XCTAssertEqual(several.visible(selectedHostId: nil).map(\.id), ["row"], "any of the Macs could hold another prompt's session")
        XCTAssertTrue(several.aliases.isEmpty)

        var one = unanswered()
        one.reconcile(tasks: [session], scope: .init(connection: nil, hostCount: 1))
        XCTAssertTrue(one.pending.isEmpty)
        XCTAssertEqual(one.rowKey(for: session), "row")

        // Aimed at a Mac, the row adopts that Mac's session however many there are.
        var aimed = PendingDispatchLedger()
        aimed.enqueue(queued("same words", at: 1_000, host: "mini", id: "row", known: []))
        aimed.fail("row", message: "no answer", cause: .timedOut)
        aimed.reconcile(tasks: [task("s", prompt: "same words", createdAt: 1_010, host: "studio"), session],
                        scope: .init(connection: nil, hostCount: 2))
        XCTAssertEqual(aimed.rowKey(for: session), "row")
    }

    func testAfterTheWindowAnUnansweredRowSaysNoSessionOpened() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("slow daemon", at: 1_000))
        ledger.fail("dispatch-slow daemon-1000", message: "no answer", cause: .timedOut)
        let row = ledger.pending[0]
        let window = PendingDispatch.lateSessionWindowSecs
        XCTAssertEqual(window, PendingDispatchLedger.lateAdoptionWindowSecs, "the row stops saying it when adoption stops")

        XCTAssertTrue(row.awaitsSession(nowSecs: 1_000 + window))
        XCTAssertEqual(row.stateLabel(nowSecs: 1_000 + window), "No answer yet")
        XCTAssertEqual(row.metaLine(nowSecs: 1_000 + window), "vapor · No answer yet · the session may open late")

        XCTAssertFalse(row.awaitsSession(nowSecs: 1_001 + window))
        XCTAssertEqual(row.stateLabel(nowSecs: 1_001 + window), "No session opened")
        XCTAssertEqual(row.metaLine(nowSecs: 1_001 + window), "vapor · No answer in 15 minutes · no session opened")

        // Without a current session list nothing is known: one may have opened unseen.
        XCTAssertTrue(row.awaitsSession(nowSecs: 1_001 + window, sessionsListed: false))
        XCTAssertEqual(row.metaLine(nowSecs: 1_001 + window, sessionsListed: false),
                       "vapor · No answer yet · the session may open late")

        // A known failure never waited for a session.
        ledger.fail(row.id, message: "rex refused")
        XCTAssertFalse(ledger.pending[0].awaitsSession(nowSecs: 1_001))
        XCTAssertEqual(ledger.pending[0].stateLabel(nowSecs: 9_999), "Couldn't start")
    }

    func testSigningOutDropsOnlyTheRowsSentOnThatConnection() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("local", id: "local", connection: "local:unix:/run/vapord.sock"))
        ledger.enqueue(queued("relay", id: "relay", connection: "relay:vapor.town"))
        let session = task("t", prompt: "relay")
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.rowKey(for: session), "relay")

        ledger.removeAll { $0.connection?.hasPrefix("relay:") == true }
        XCTAssertEqual(ledger.pending.map(\.id), ["local"])
        XCTAssertEqual(ledger.rowKey(for: session), session.hostIdentity)
        ledger.remove("local")
        XCTAssertTrue(ledger.isIdle)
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
        XCTAssertEqual(ledger.pending[0].metaLine, "vapor · Vapor quit before an answer · the session may open late")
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
