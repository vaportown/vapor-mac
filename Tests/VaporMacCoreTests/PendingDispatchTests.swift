// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

private let testConnection = "local:test"
private let relayConnection = "relay:vapor.town"

private extension PendingDispatchLedger {
    /// One Mac, reached directly, with its session list loaded.
    static let oneMac = Scope(connection: testConnection, hostCount: 1, sessionsCurrent: true)

    mutating func reconcile(tasks: [TaskRecord]) {
        reconcile(tasks: tasks, scope: Self.oneMac)
    }
}

/// A row that recorded an empty session list at its send, unless `known` says otherwise.
private func queued(_ prompt: String, at secs: UInt64 = 1_000, host: String? = nil, id: String? = nil,
                    connection: String? = testConnection, known: Set<String>? = [], project: String? = "vapor") -> PendingDispatch {
    PendingDispatch(
        id: id ?? "dispatch-\(prompt)-\(secs)",
        prompt: prompt,
        composerText: prompt,
        project: project,
        provider: .claude,
        hostId: host,
        connection: connection,
        knownSessions: known,
        createdAtSecs: secs
    )
}

private func task(_ id: String, prompt: String, createdAt: UInt64 = 1_001, host: String? = nil,
                  state: TaskState = .launching, origin: TaskOrigin? = nil, headline: String = "",
                  project: String = "vapor") -> TaskRecord {
    TaskRecord(
        id: id, prompt: prompt, title: "", provider: .claude, cwd: "/src/vapor", project: project,
        rexSession: "vapor", state: state, headline: headline, createdAtSecs: createdAt, updatedAtSecs: createdAt,
        hostId: host, origin: origin
    )
}

private func relay(hosts: Int, current: Bool = true) -> PendingDispatchLedger.Scope {
    .init(connection: relayConnection, hostCount: hosts, sessionsCurrent: current)
}

private func unanswered(_ rows: PendingDispatch...) -> PendingDispatchLedger {
    var ledger = PendingDispatchLedger()
    for row in rows {
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)
    }
    return ledger
}

final class PendingDispatchLaunchReceiptTests: XCTestCase {
    func testRecoverySeparatesCheckingALaunchFromSendingANewPrompt() {
        for reason in PendingDispatch.FailureCause.allCases {
            var row = queued("Check")
            row.phase = .failed("No answer", reason)
            XCTAssertEqual(row.recovery, reason.mayStillStart ? .sendAgain : .retry)
            XCTAssertEqual(row.retryLabel, reason.mayStillStart ? "Send again" : "Retry")
            XCTAssertEqual(row.recovery.allowsQuickAction, !reason.mayStillStart)
            if reason == .unconfirmed {
                XCTAssertEqual(row.metaLine(nowSecs: 20_000), "vapor · Launch unconfirmed · check sessions before sending again")
            }
            row.launchID = "0123456789abcdef0123456789abcdef"
            XCTAssertEqual(row.recovery, .checkLaunch)
            XCTAssertTrue(row.recovery.allowsQuickAction)
            XCTAssertEqual(row.retryLabel, "Check launch")
            XCTAssertEqual(row.metaLine(nowSecs: 20_000), "vapor · Launch unconfirmed · choose Check launch")
        }
    }

    func testAPersistedLaunchCannotBeMatchedOrRetriedByPromptAfterRestart() throws {
        let original = PendingDispatch(id: "row", prompt: "same", composerText: "same", project: "vapor",
                                       provider: nil, route: .init(), hostId: "studio", connection: testConnection,
                                       knownSessions: [], createdAtSecs: 1000)
        let data = try PendingDispatchFile.encode([original])
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var rows = try XCTUnwrap(document["rows"] as? [[String: Any]])
        let key = "0123456789abcdef0123456789abcdef"
        rows[0]["launch_id"] = key
        document["rows"] = rows
        let decoded = try XCTUnwrap(PendingDispatchFile.decode(JSONSerialization.data(withJSONObject: document)))
        var ledger = PendingDispatchLedger()
        ledger.restore(decoded, interruptedMessage: "closed")
        let saved = try PendingDispatchFile.encode(ledger.unsettled)
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains(key))
        let other = task("unrelated", prompt: "same", host: "studio")
        ledger.reconcile(tasks: [other])
        XCTAssertEqual(ledger.pending.first?.id, original.id)
        XCTAssertEqual(ledger.rowKey(for: other), "studio:unrelated")
        XCTAssertEqual(ledger.pending.first?.stateLabel, "Launch unconfirmed")
        XCTAssertTrue(ledger.pending.first?.launchHelp?.contains("never opens another pane") == true)
        XCTAssertNil(original.launchHelp)
        let check = try XCTUnwrap(ledger.requeue("row", nowSecs: 5000))
        XCTAssertEqual(check.sentAtSecs, original.sentAtSecs)
        XCTAssertEqual(check.stateLabel, "Waiting for this Mac")
        XCTAssertEqual(check.launchHelp, "Vapor is waiting for this Mac to confirm the launch.")
        XCTAssertEqual(check.metaLine(nowSecs: 5001), "vapor · Waiting for this Mac")
        ledger.reconcile(tasks: [other])
        XCTAssertEqual(ledger.visible(selectedHostId: "studio", connection: testConnection).first?.id, original.id)
    }

    func testAnUnconfirmedLocalLaunchSurvivesAWeekOnAnotherConnection() throws {
        let row = PendingDispatch(id: "dispatch-row", prompt: "guide", composerText: "draft",
                                  project: "vapor", provider: nil, route: .init(), hostId: "studio",
                                  connection: testConnection, knownSessions: [], createdAtSecs: 1000)
        var ledger = PendingDispatchLedger()
        ledger.enqueue(row)
        let key = try XCTUnwrap(ledger.beginLaunch(row.id, on: "studio")?.launchID)
        XCTAssertTrue(ledger.hasQueuedLaunch(row.id, launchID: key))
        XCTAssertFalse(ledger.hasQueuedLaunch(row.id, launchID: "stale"))
        ledger.fail(row.id, message: "unconfirmed", cause: .unconfirmed)
        XCTAssertFalse(ledger.hasQueuedLaunch(row.id, launchID: key))
        ledger.dropStale(nowSecs: 1001 + 8 * 86_400, connection: "relay:another")
        XCTAssertEqual(ledger.pending.first?.launchID, key)
        XCTAssertEqual(ledger.pending.first?.composerText, "draft")
        XCTAssertEqual(ledger.requeue(row.id, nowSecs: 1_000_000)?.retryLabel, "Check launch")
        XCTAssertTrue(ledger.hasQueuedLaunch(row.id, launchID: key))
        ledger.remove(row.id)
        XCTAssertFalse(ledger.hasQueuedLaunch(row.id, launchID: key))
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testAnOlderSavePreservesTheLaunchWhenItDropsUnknownFields() throws {
        let shot = ComposerAttachment(id: "shot", kind: .image, path: "/images/one.png", displayName: "one.png")
        let original = PendingDispatch(id: "dispatch-local", prompt: "same", composerText: "draft", attachments: [shot],
                                       project: "vapor", provider: nil, route: .init(), hostId: "studio",
                                       connection: testConnection, knownSessions: [], createdAtSecs: 1000)
        var ledger = PendingDispatchLedger()
        ledger.enqueue(original)
        let sent = try XCTUnwrap(ledger.beginLaunch(original.id, on: "studio"))
        let key = try XCTUnwrap(sent.launchID)
        let data = try PendingDispatchFile.encode([sent])
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var rows = try XCTUnwrap(document["rows"] as? [[String: Any]])
        let wireID = try XCTUnwrap(rows[0]["id"] as? String)
        XCTAssertTrue(wireID.hasPrefix("dispatch-receipt-v1:"))
        for badID in [wireID.replacingOccurrences(of: key, with: String(repeating: "f", count: 32)),
                      "dispatch-receipt-v1:broken", "dispatch-receipt-v1::row"] {
            var damaged = rows[0]
            damaged["id"] = badID
            document["rows"] = [damaged]
            let decoded = try XCTUnwrap(PendingDispatchFile.decodeCounting(JSONSerialization.data(withJSONObject: document)))
            XCTAssertTrue(decoded.rows.isEmpty)
            XCTAssertEqual(decoded.skipped, 1)
        }
        // The prior app saves known fields, including the opaque row ID.
        rows[0].removeValue(forKey: "launch_id")
        document["rows"] = rows
        let oldSave = try JSONSerialization.data(withJSONObject: document)
        let restored = try XCTUnwrap(PendingDispatchFile.decode(oldSave))
        XCTAssertEqual(restored, [sent])
        var restarted = PendingDispatchLedger()
        restarted.restore(restored, interruptedMessage: "closed")
        XCTAssertEqual(restarted.pending.first?.retryLabel, "Check launch")
        let check = try XCTUnwrap(restarted.requeue(original.id, nowSecs: 3000))
        XCTAssertEqual(check.launchID, key)
        XCTAssertEqual(check.sentAtSecs, sent.sentAtSecs)
        XCTAssertEqual(check.attachments, [shot])
        XCTAssertEqual(PendingDispatchFile.decode(try PendingDispatchFile.encode([check])), [sent])
    }

    // spec[verify writing.send.reconcile]
    func testProviderReceiptSurvivesRestartAndNeverAdoptsAnIdenticalPrompt() throws {
        let connection = RelayConnectionMode.local(.defaultLocal).connectionKey
        let row = PendingDispatch(id: "dispatch-local", prompt: "same", composerText: "draft", project: "vapor",
                                  provider: .claude, hostId: nil, connection: connection,
                                  knownSessions: [], createdAtSecs: 1000)
        var ledger = PendingDispatchLedger()
        ledger.enqueue(row)
        let submitted = try XCTUnwrap(ledger.beginLaunch(row.id, on: "studio"))
        let id = try XCTUnwrap(submitted.launchID)
        let data = try PendingDispatchFile.encode([submitted])
        // A reader that knows only model receipts can keep the row, but it must
        // never offer an Auto launch or check it on the default connection.
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(document["rows"] as? [[String: Any]])
        let archived = try XCTUnwrap(rows.first)
        XCTAssertNil(archived["provider"])
        XCTAssertEqual((archived["route"] as? [String: Any])?["choice"] as? String, "auto")
        XCTAssertTrue((archived["connection"] as? String)?.hasPrefix(RelayConnectionMode.localKeyPrefix) == true)
        XCTAssertNotEqual(archived["connection"] as? String, connection)
        let restored = try XCTUnwrap(PendingDispatchFile.decode(data))
        XCTAssertEqual(restored, [submitted])
        var reopened = PendingDispatchLedger()
        reopened.restore(restored, interruptedMessage: "closed")
        reopened.reconcile(tasks: [task("other", prompt: "same", host: "studio")],
                           scope: .init(connection: connection, hostCount: 1, sessionsCurrent: true))
        let check = try XCTUnwrap(reopened.requeue(row.id, nowSecs: 3000))
        XCTAssertEqual(check.launchID, id)
        XCTAssertEqual(check.hostId, "studio")
        XCTAssertEqual(check.provider, .claude)
        XCTAssertNil(check.route)
        XCTAssertNil(reopened.beginLaunch(row.id, on: "studio"))
        reopened.releaseUnsentLaunch(row.id, launchID: id)
        let unsent = try XCTUnwrap(PendingDispatchFile.decode(PendingDispatchFile.encode(reopened.unsettled))?.first)
        XCTAssertEqual(unsent.provider, .claude)
        XCTAssertEqual(unsent.connection, connection)
        XCTAssertNil(unsent.launchID)
    }

    // spec[verify writing.send.reconcile]
    func testProviderReceiptDoesNotClaimAnEndpointQueue() throws {
        // URLComponents can percent-decode ':' and '#' into the endpoint's host.
        let connection = "local:http://127.0.0.1:7845#provider=claude"
        let row = PendingDispatch(id: "dispatch-other", prompt: "keep", composerText: "keep", project: nil,
                                  provider: .claude, hostId: nil, connection: connection,
                                  knownSessions: [], createdAtSecs: 1000)
        XCTAssertEqual(PendingDispatchFile.decode(try PendingDispatchFile.encode([row])), [row])
    }
}

final class PendingDispatchTests: XCTestCase {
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
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), [row.id])
        ledger.reconcile(tasks: [session])
        XCTAssertTrue(ledger.visible(selectedHostId: nil).isEmpty)

        // The late HTTP reply settles it, still under the queued row's key.
        ledger.resolve(row.id, with: session)
        XCTAssertTrue(ledger.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: session), row.id)
    }

    func testReconcileIgnoresOlderSessionsTerminalSessionsAndOtherMacs() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same prompt", at: 1_000, host: "studio", known: ["studio:old"]))
        ledger.reconcile(tasks: [
            task("old", prompt: "same prompt", createdAt: 900, host: "studio"),
            task("term", prompt: "same prompt", createdAt: 1_001, host: "studio", origin: .terminal),
            task("mini", prompt: "same prompt", createdAt: 1_001, host: "mini"),
        ])
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.aliases.isEmpty)
    }

    func testLegacyTrimmedReceiptsMatchOnlyWholeDrafts() {
        let draft = "    code block\n  second line\n\n"
        let stored = "code block\n  second line"
        XCTAssertTrue(PendingDispatchLedger.samePrompt(stored, draft))
        XCTAssertTrue(PendingDispatchLedger.samePrompt(draft, stored))
        XCTAssertFalse(PendingDispatchLedger.samePrompt("code block\nsecond line", draft))
        XCTAssertFalse(PendingDispatchLedger.samePrompt("  code block\n  second line", draft))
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
}

final class PendingDispatchTimeoutTests: XCTestCase {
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
            XCTAssertEqual(cause.mayStillStart, cause == .timedOut || cause == .interrupted || cause == .unconfirmed, cause.rawValue)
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

        // The link was for display. The timeout undoes it and the row is unanswered.
        ledger.fail(row.id, message: "no answer", cause: .timedOut, tasks: [session])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), [row.id])
        XCTAssertFalse(ledger.hides(session))
        // One unanswered row and one new session with its prompt: only the answer was lost.
        ledger.reconcile(tasks: [session])
        XCTAssertTrue(ledger.pending.isEmpty)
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

    func testTwoIdenticalUnansweredPromptsStayTwoRowsBesideTheirSessions() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("run tests", at: 1_000, id: "a"))
        ledger.enqueue(queued("run tests", at: 1_002, id: "b"))
        ledger.fail("a", message: "no answer", cause: .timedOut)
        ledger.fail("b", message: "no answer", cause: .timedOut)

        // Which prompt opened which session cannot be told, so neither row is taken
        // away. Each stays, says so, and can be dismissed.
        let first = task("t1", prompt: "run tests", createdAt: 1_030)
        let second = task("t2", prompt: "run tests", createdAt: 1_040)
        for tasks in [[first], [second, first]] {
            ledger.reconcile(tasks: tasks)
            XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["b", "a"])
            XCTAssertTrue(ledger.aliases.isEmpty)
            XCTAssertTrue(ledger.candidateListed(for: "a", tasks: tasks, scope: PendingDispatchLedger.oneMac))
        }
        XCTAssertNotNil(ledger.remove("a"))
        XCTAssertNotNil(ledger.remove("b"))
        XCTAssertTrue(ledger.isIdle)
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
}

final class PendingDispatchReplyOrderingTests: XCTestCase {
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
        // The newer prompt's own session arrives. With a request in flight the
        // unanswered row takes nothing.
        let own = task("t-b", prompt: "same prompt", createdAt: 1_101)
        ledger.reconcile(tasks: [own, late])
        XCTAssertEqual(ledger.rowKey(for: own), own.hostIdentity)
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"])

        // The answer names the session. The guess is undone and no row is stranded.
        ledger.resolve("b", with: own)
        XCTAssertEqual(ledger.rowKey(for: own), "b")
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"])
        ledger.reconcile(tasks: [own, late])
        XCTAssertEqual(ledger.rowKey(for: late), "a", "and the unanswered row takes the session that was its own")
        XCTAssertEqual(ledger.rowKey(for: own), "b")
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testAReplyNamingAnAdoptedSessionListsTheAdoptedRowAgain() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same prompt", at: 1_000, id: "a"))
        ledger.fail("a", message: "no answer", cause: .timedOut)
        let session = task("t", prompt: "same prompt", createdAt: 1_020)
        ledger.reconcile(tasks: [session])
        XCTAssertTrue(ledger.pending.isEmpty)

        // The daemon says the session is another prompt's. Its word outranks the guess.
        ledger.enqueue(queued("same prompt", at: 1_019, id: "b", known: nil))
        ledger.resolve("b", with: session)
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"])
        XCTAssertEqual(ledger.rowKey(for: session), "b")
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
}

final class PendingDispatchConnectionTests: XCTestCase {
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
        legacy.enqueue(queued("add a divider", at: 10_000, known: nil))
        legacy.reconcile(tasks: [task("older", prompt: "add a divider", createdAt: 9_990)])
        XCTAssertTrue(legacy.aliases.isEmpty)
    }

    func testARowIsListedAndMatchedOnlyOnTheConnectionItWasSentOn() {
        var ledger = PendingDispatchLedger()
        let row = queued("deploy", at: 1_000, connection: "local:http://127.0.0.1:7845", known: [])
        let old = queued("older build", at: 900, connection: nil)
        ledger.enqueue(old)
        ledger.enqueue(row)
        ledger.fail(row.id, message: "no answer", cause: .timedOut)

        let relay = PendingDispatchLedger.Scope(connection: "relay:vapor.town", hostCount: 1, sessionsCurrent: true)
        XCTAssertEqual(ledger.visible(selectedHostId: nil, connection: relay.connection).map(\.id), [old.id],
                       "a row from before connections were recorded is listed everywhere")
        let session = task("t", prompt: "deploy", createdAt: 1_010)
        ledger.reconcile(tasks: [session], scope: relay)
        XCTAssertEqual(ledger.rowKey(for: session), session.hostIdentity, "another daemon's session is not this prompt's")
        XCTAssertEqual(ledger.unsettled.map(\.id), [row.id, old.id], "and the row is kept for its own connection")

        let local = PendingDispatchLedger.Scope(connection: "local:http://127.0.0.1:7845", hostCount: 1, sessionsCurrent: true)
        XCTAssertEqual(ledger.visible(selectedHostId: nil, connection: local.connection).map(\.id), [row.id, old.id])
        ledger.reconcile(tasks: [session], scope: local)
        XCTAssertEqual(ledger.rowKey(for: session), row.id)
    }

    func testAnUnansweredPromptAimedAtNoMacAdoptsOnlyWhereThereIsOneMac() {
        func hostless() -> PendingDispatchLedger {
            unanswered(queued("same words", at: 1_000, id: "row", connection: relayConnection))
        }
        let session = task("t", prompt: "same words", createdAt: 1_010, host: "mini")

        var several = hostless()
        several.reconcile(tasks: [session], scope: relay(hosts: 2))
        XCTAssertEqual(several.visible(selectedHostId: nil).map(\.id), ["row"], "any of the Macs could hold another prompt's session")
        XCTAssertTrue(several.aliases.isEmpty)

        var one = hostless()
        one.reconcile(tasks: [session], scope: relay(hosts: 1))
        XCTAssertTrue(one.pending.isEmpty)
        XCTAssertEqual(one.rowKey(for: session), "row")

        // Aimed at a Mac, the row adopts that Mac's session however many there are.
        var aimed = PendingDispatchLedger()
        aimed.enqueue(queued("same words", at: 1_000, host: "mini", id: "row", connection: relayConnection))
        aimed.fail("row", message: "no answer", cause: .timedOut)
        aimed.reconcile(tasks: [task("s", prompt: "same words", createdAt: 1_010, host: "studio"), session],
                        scope: relay(hosts: 2))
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
        XCTAssertEqual(row.stateLabel(nowSecs: 1_001 + window), "Launch unconfirmed")
        XCTAssertEqual(row.metaLine(nowSecs: 1_001 + window), "vapor · Check sessions before sending again · no answer in 15 minutes")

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
        ledger.reconcile(tasks: [session], scope: relay(hosts: 1))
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

    func testVisibleFollowsTheMacPicker() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("any", host: nil))
        ledger.enqueue(queued("studio", host: "studio"))
        ledger.enqueue(queued("mini", host: "mini"))
        XCTAssertEqual(ledger.visible(selectedHostId: nil).count, 3)
        XCTAssertEqual(Set(ledger.visible(selectedHostId: "studio").map(\.prompt)), ["any", "studio"])
    }
}

final class PendingDispatchAmbiguousMatchTests: XCTestCase {
    func testALinkedQueuedRowThatTimesOutIsKept() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same", at: 1_000, id: "a"))
        ledger.enqueue(queued("same", at: 1_001, id: "b"))
        let s1 = task("s1", prompt: "same", createdAt: 1_002)
        ledger.reconcile(tasks: [s1])
        XCTAssertEqual(ledger.rowKey(for: s1), "a", "shown as the oldest request in flight")
        ledger.fail("a", message: "no answer", cause: .timedOut, tasks: [s1])
        XCTAssertTrue(ledger.pending.contains { $0.id == "a" }, "a guess never removes a row")
        ledger.reconcile(tasks: [s1])
        ledger.resolve("b", with: s1)
        ledger.reconcile(tasks: [s1])
        XCTAssertEqual(ledger.pending.map(\.id), ["a"], "two prompts were sent and one session opened")
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"])
        XCTAssertEqual(ledger.rowKey(for: s1), "b")
    }

    func testALinkedQueuedRowIsKeptInTheFileUntilTheDaemonAnswers() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same", id: "a"))
        let session = task("s1", prompt: "same")
        ledger.reconcile(tasks: [session])
        XCTAssertTrue(ledger.visible(selectedHostId: nil).isEmpty, "drawn as its session")
        XCTAssertEqual(ledger.unsettled.map(\.id), ["a"])
        XCTAssertNil(ledger.unsettled[0].linkedTask)
        ledger.resolve("a", with: session)
        XCTAssertTrue(ledger.unsettled.isEmpty)
    }

    func testAQueuedRowIsListedAgainWhenTheSessionItWasShownAsLeavesTheList() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same", id: "a"))
        ledger.reconcile(tasks: [task("s1", prompt: "same")])
        ledger.reconcile(tasks: [])
        XCTAssertEqual(ledger.visible(selectedHostId: nil).map(\.id), ["a"])
        XCTAssertTrue(ledger.aliases.isEmpty)
    }

    func testTwoUnansweredRowsAndOneSessionAreAmbiguous() {
        var ledger = unanswered(queued("same", at: 1_000, id: "a"), queued("same", at: 1_010, id: "b"))
        let session = task("s1", prompt: "same", createdAt: 1_020)
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.pending.count, 2)
        XCTAssertTrue(ledger.aliases.isEmpty)
        XCTAssertTrue(ledger.candidateListed(for: "a", tasks: [session], scope: PendingDispatchLedger.oneMac))
        XCTAssertEqual(ledger.pending[0].metaLine(nowSecs: 9_000, candidateListed: true),
                       "vapor · No answer yet · a listed session may be this one")
        // Dismissing one does not make the other's claim certain: the dismissed prompt
        // may be the one that opened the session.
        ledger.remove("a")
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.pending.map(\.id), ["b"])
    }

    func testOneUnansweredRowAndTwoSessionsAreAmbiguous() {
        var ledger = unanswered(queued("same", id: "a"))
        ledger.reconcile(tasks: [task("s1", prompt: "same", createdAt: 1_020), task("s2", prompt: "same", createdAt: 1_030)])
        XCTAssertEqual(ledger.pending.map(\.id), ["a"])
        XCTAssertTrue(ledger.aliases.isEmpty)
    }

    func testTheSamePromptInAnotherProjectIsNotTheRowsSession() {
        var ledger = unanswered(queued("same", id: "a", project: "vapor"))
        let other = task("s1", prompt: "same", createdAt: 1_020, project: "relay")
        ledger.reconcile(tasks: [other])
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.aliases.isEmpty)
        // vapord answers with its own spelling of the project's name.
        ledger.reconcile(tasks: [other, task("s2", prompt: "same", createdAt: 1_021, project: "Vapor")])
        XCTAssertTrue(ledger.pending.isEmpty)

        var queuedRow = PendingDispatchLedger()
        queuedRow.enqueue(queued("same", id: "q", project: "vapor"))
        queuedRow.reconcile(tasks: [other])
        XCTAssertEqual(queuedRow.rowKey(for: other), other.hostIdentity, "a request in flight is not shown as another project's session")
    }

    func testAnUnansweredRowWaitsWhileARequestWithTheSamePromptIsInFlight() {
        var ledger = unanswered(queued("same", at: 1_000, id: "a"))
        ledger.enqueue(queued("same", at: 1_010, id: "b", known: []))
        let session = task("s1", prompt: "same", createdAt: 1_012)
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.rowKey(for: session), "b", "shown as the request in flight")
        XCTAssertEqual(ledger.pending.count, 2)
        // The reply names another session: the first one could be the unanswered row's.
        let named = task("s2", prompt: "same", createdAt: 1_013)
        ledger.resolve("b", with: named)
        ledger.reconcile(tasks: [named, session])
        XCTAssertTrue(ledger.pending.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: session), "a")
    }
}

final class PendingDispatchHostIdentityTests: XCTestCase {
    func testARelayWithNoHostsLoadedIsNotOneMac() {
        var ledger = unanswered(queued("same", id: "a", connection: relayConnection))
        let session = task("s1", prompt: "same", createdAt: 1_020, host: "mini")
        ledger.reconcile(tasks: [session], scope: relay(hosts: 0))
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.aliases.isEmpty)
        ledger.reconcile(tasks: [session], scope: relay(hosts: 1))
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testAHostlessQueuedRowAmongTwoMacsIsNeverRemovedByAnotherMacsSession() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same", id: "a", connection: relayConnection))
        let other = task("s1", prompt: "same", createdAt: 1_002, host: "mini")
        ledger.reconcile(tasks: [other], scope: relay(hosts: 2))
        ledger.fail("a", message: "no answer", cause: .timedOut, tasks: [other])
        ledger.reconcile(tasks: [other], scope: relay(hosts: 2))
        XCTAssertEqual(ledger.pending.map(\.id), ["a"])
        XCTAssertEqual(ledger.visible(selectedHostId: nil, connection: relayConnection).map(\.id), ["a"])
        XCTAssertEqual(ledger.rowKey(for: other), other.hostIdentity)
    }

    func testARowThatRecordedNoSessionListIsNeverAdoptedByGuess() {
        var ledger = unanswered(queued("same", id: "a", known: nil))
        let session = task("s1", prompt: "same", createdAt: 1_002)
        ledger.reconcile(tasks: [session])
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertTrue(ledger.aliases.isEmpty)
        // The daemon's reply to a retry still names its session.
        let retry = ledger.requeue("a", nowSecs: 1_100, knownSessions: nil)
        XCTAssertNotNil(retry)
        ledger.resolve("a", with: task("s2", prompt: "same", createdAt: 1_101))
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testNothingIsAdoptedWhileTheSessionListIsNotCurrent() {
        var ledger = unanswered(queued("same", id: "a"))
        let session = task("s1", prompt: "same", createdAt: 1_002)
        ledger.reconcile(tasks: [session], scope: .init(connection: testConnection, hostCount: 1, sessionsCurrent: false))
        XCTAssertEqual(ledger.pending.count, 1)
        ledger.reconcile(tasks: [session])
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testKnownSessionsAreToldApartByMac() {
        // `task.id` is unique on one Mac only: the same id on another Mac is another session.
        let listed = task("task-1", prompt: "same", createdAt: 1_001, host: "mini")
        var ledger = unanswered(queued("same", at: 1_005, host: "studio", id: "a", connection: relayConnection, known: [listed.hostIdentity]))
        let own = task("task-1", prompt: "same", createdAt: 1_006, host: "studio")
        ledger.reconcile(tasks: [listed, own], scope: relay(hosts: 2))
        XCTAssertTrue(ledger.pending.isEmpty)
        XCTAssertEqual(ledger.rowKey(for: own), "a")
        XCTAssertEqual(ledger.rowKey(for: listed), listed.hostIdentity)
    }
}

final class PendingDispatchRetentionTests: XCTestCase {
    func testARefusedRowHidesNoFailedSessionFromADayLaterAndDismissShowsItAgain() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same", id: "a"))
        ledger.fail("a", message: "rex refused")
        let later = task("s-late", prompt: "same", createdAt: 1_000 + 86_400, state: .failed)
        ledger.reconcile(tasks: [later])
        XCTAssertFalse(ledger.hides(later), "a failed session from a day later is another attempt")

        let own = task("s-own", prompt: "same", createdAt: 1_003, state: .failed)
        ledger.reconcile(tasks: [own, later])
        XCTAssertTrue(ledger.hides(own))
        ledger.remove("a")
        XCTAssertFalse(ledger.hides(own), "dismissing the row shows the session it stood for")
        XCTAssertTrue(ledger.isIdle)
    }

    func testASuccessfulRetryShowsTheFailedSessionOfTheFirstAttempt() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("same", id: "a"))
        let failed = task("s-failed", prompt: "same", createdAt: 1_001, state: .failed)
        ledger.fail("a", message: "rex refused")
        ledger.reconcile(tasks: [failed])
        XCTAssertTrue(ledger.hides(failed))
        _ = ledger.requeue("a", nowSecs: 1_050, knownSessions: [failed.hostIdentity])
        XCTAssertTrue(ledger.hides(failed), "hidden while the retry is in flight")
        let opened = task("s-ok", prompt: "same", createdAt: 1_051)
        ledger.resolve("a", with: opened)
        XCTAssertFalse(ledger.hides(failed))
        XCTAssertTrue(ledger.hiddenTasks.isEmpty)
    }

    func testASessionOfADismissedOrRetriedAttemptIsNotTakenByAnotherRow() {
        // Dismissed while unanswered: its late session is not the other row's.
        var ledger = unanswered(queued("same", at: 1_000, id: "gone"))
        ledger.remove("gone")
        ledger.enqueue(queued("same", at: 1_010, id: "b"))
        ledger.fail("b", message: "no answer", cause: .timedOut)
        ledger.reconcile(tasks: [task("s1", prompt: "same", createdAt: 1_020)])
        XCTAssertEqual(ledger.pending.map(\.id), ["b"])

        // Sent again and answered: the first attempt's late session is not another row's.
        var retried = unanswered(queued("same", at: 1_000, id: "r"))
        _ = retried.requeue("r", nowSecs: 1_030, knownSessions: [])
        let named = task("s-retry", prompt: "same", createdAt: 1_031)
        retried.resolve("r", with: named)
        retried.enqueue(queued("same", at: 1_005, id: "b"))
        retried.fail("b", message: "no answer", cause: .timedOut)
        retried.reconcile(tasks: [named, task("s-first", prompt: "same", createdAt: 1_040)])
        XCTAssertEqual(retried.pending.map(\.id), ["b"])

        // The row's own earlier attempt does not stand in its way.
        var own = unanswered(queued("same", at: 1_000, id: "r"))
        _ = own.requeue("r", nowSecs: 1_030, knownSessions: [])
        own.fail("r", message: "no answer", cause: .timedOut)
        let late = task("s-late", prompt: "same", createdAt: 1_040)
        own.reconcile(tasks: [late])
        XCTAssertTrue(own.pending.isEmpty)
        XCTAssertEqual(own.rowKey(for: late), "r")
    }

    func testAnAnsweredSessionIsNotTakenByGuessAfterTheListIsLoadedAgain() {
        var ledger = unanswered(queued("same", at: 1_000, id: "a"))
        ledger.enqueue(queued("same", at: 1_010, id: "b"))
        let named = task("s-b", prompt: "same", createdAt: 1_011)
        ledger.resolve("b", with: named)
        ledger.reconcile(tasks: [named])
        // A reconnect empties the list and loads it again.
        ledger.reconcile(tasks: [], scope: .init(connection: testConnection, hostCount: 1, sessionsCurrent: false))
        ledger.reconcile(tasks: [named])
        XCTAssertEqual(ledger.pending.map(\.id), ["a"])
    }

    func testRowsSentOnAnotherConnectionDoNotCountTowardIdleAndGoAfterAWeek() {
        var ledger = PendingDispatchLedger()
        ledger.enqueue(queued("on the relay", at: 1_000, id: "relay-row", connection: relayConnection))
        ledger.enqueue(queued("unknown", at: 1_000, id: "legacy", connection: nil))
        ledger.enqueue(queued("here", at: 1_000, id: "here"))
        ledger.fail("here", message: "refused")
        XCTAssertFalse(ledger.isIdle(on: testConnection))
        ledger.remove("here")
        XCTAssertTrue(ledger.isIdle(on: testConnection), "rows that cannot match a session here are not reconciled")
        XCTAssertFalse(ledger.isIdle(on: relayConnection))
        XCTAssertEqual(ledger.visible(selectedHostId: nil, connection: testConnection).map(\.id), ["legacy"],
                       "a row with no recorded connection is listed, so it can be dismissed")

        let week = PendingDispatchLedger.otherConnectionKeptSecs
        ledger.dropStale(nowSecs: 1_000 + week, connection: testConnection)
        XCTAssertEqual(ledger.pending.count, 2, "kept for a week")
        ledger.dropStale(nowSecs: 1_001 + week, connection: relayConnection)
        XCTAssertEqual(ledger.pending.map(\.id), ["relay-row"], "its own connection keeps it")
        ledger.dropStale(nowSecs: 1_001 + week, connection: testConnection)
        XCTAssertTrue(ledger.pending.isEmpty)
    }

    func testNoSessionOpenedWaitsForALoadedListAndFifteenMinutes() {
        var row = queued("same", at: 1_000)
        row.phase = .failed("no answer", .timedOut)
        let late = 1_000 + PendingDispatch.lateSessionWindowSecs + 1
        XCTAssertEqual(row.stateLabel(nowSecs: late, sessionsListed: false), "No answer yet")
        XCTAssertEqual(row.stateLabel(nowSecs: late, sessionsListed: true), "Launch unconfirmed")
        XCTAssertEqual(row.stateLabel(nowSecs: late, sessionsListed: true, candidateListed: true), "No answer yet",
                       "a listed session may be this prompt's")
        XCTAssertEqual(row.stateLabel(nowSecs: late - 2, sessionsListed: true), "No answer yet")
    }
}
