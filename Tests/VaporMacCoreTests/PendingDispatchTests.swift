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
                      state: TaskState = .launching, origin: TaskOrigin? = nil) -> TaskRecord {
        TaskRecord(
            id: id, prompt: prompt, title: "", provider: .claude, cwd: "/src/vapor", project: "vapor",
            rexSession: "vapor", state: state, headline: "", createdAtSecs: createdAt, updatedAtSecs: createdAt,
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

    func testVisibleFollowsTheMacPicker() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("any", host: nil))
        ledger.enqueue(queued("studio", host: "studio"))
        ledger.enqueue(queued("mini", host: "mini"))
        XCTAssertEqual(ledger.visible(selectedHostId: nil).count, 3)
        XCTAssertEqual(Set(ledger.visible(selectedHostId: "studio").map(\.prompt)), ["any", "studio"])
    }
}
