// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class SessionHeadlineTests: XCTestCase {
    // spec[verify session.live.freshness]
    func testAStateTransitionRetiresAToolLabelEvenBeforeTheNextSummary() {
        func display(_ state: TaskState, _ headline: String) -> SessionDisplay {
            SessionDisplay(TaskRecord(id: "sample", prompt: "Build the editor", title: "Build", provider: .codex,
                                      cwd: "/demo", project: "sample", rexSession: "example", state: state,
                                      headline: headline, createdAtSecs: 1, updatedAtSecs: 2))
        }
        for label in ["Thinking", "Reading files", "Running commands", "Editing files", "Searching", "Calling tools",
                      "Working", "Compacting the conversation", "Looking for a login with room"] {
            XCTAssertEqual(display(.working, label).activity, label)
            XCTAssertEqual(display(.waiting, label).activity, "Waiting for client status")
            XCTAssertNil(display(.waiting, label).status)
            XCTAssertEqual(display(.idle, label).status, TaskPresentation.idleStatus)
            XCTAssertEqual(display(.failed, label).status, "Failed")
            XCTAssertEqual(display(.exited, label).status, "Finished")
        }
        XCTAssertEqual(display(.idle, "Waiting for client status").status, TaskPresentation.idleStatus)
        XCTAssertEqual(display(.idle, "Reading files finished.").status, "Reading files finished.")
        XCTAssertEqual(display(.idle, "Switching harness: private reason").status, TaskPresentation.idleStatus)
        XCTAssertEqual(display(.failed, "Switching harness: private reason").status, "Failed")
        XCTAssertEqual(display(.idle, "Switching harnesses took a minute.").status, "Switching harnesses took a minute.")
    }

    // spec[verify session.grid.activity] spec[verify markdown.rich.shared]
    func testOnlyAnAuthoredHeadlineUsesReadingTypeAndMarkdown() {
        func headline(_ text: String, _ state: TaskState) -> String? {
            SessionDisplay(TaskRecord(id: "build", prompt: "Build", title: "Build",
                                      provider: .codex, cwd: "/example", project: "sample", rexSession: "example",
                                      state: state, headline: text, createdAtSecs: 1, updatedAtSecs: 2)).prose?.source
        }
        let note = "Review **logs** at https://example.invalid/build/42"
        XCTAssertEqual(headline(note, .exited), note)
        XCTAssertEqual(headline(note, .failed), note)
        XCTAssertEqual(headline(note, .idle), note)
        XCTAssertNil(headline(note, .working))
        XCTAssertNil(headline("Continued on codex:work", .working))
        XCTAssertNil(headline("Reading files", .waiting))
        XCTAssertNil(headline("Exited with status 1", .failed))
        XCTAssertNil(headline("Waiting for client status", .waiting))
        XCTAssertNil(headline("Ready", .idle))
    }

    // spec[verify session.title.automatic] spec[verify markdown.link.target-shown]
    func testUseTheIntactFirstLineOnlyWhenThePromptSuppliesTheTitle() {
        let line = "Read [guide](https://example.invalid/" + String(repeating: "part/", count: 18) + "last)"
        let shortened = String(line.prefix(80))
        func display(_ title: String) -> SessionDisplay {
            SessionDisplay(TaskRecord(id: "build", prompt: "  \n  " + line + "\nPrivate notes", title: title,
                                      provider: .codex, cwd: "/example", project: "sample", rexSession: "example",
                                      state: .working, headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 2))
        }
        XCTAssertEqual(display("").title, shortened)
        XCTAssertEqual(display("").titleSource, line)
        XCTAssertEqual(display(shortened).titleSource, shortened)
        XCTAssertEqual(display("Another name").titleSource, "Another name")
    }

    // spec[verify session.title.automatic] spec[verify markdown.link.target-shown]
    func testPromptTitlesStopAtEveryNewlineAndKeepTheIntactSource() {
        let prefix = String(repeating: "e\u{301}", count: 79) + "👩🏽‍💻"
        let line = prefix + " [Guide](https://example.invalid/private)"
        let unrelated = String(repeating: "Unrelated text", count: 1_200)
        for newline in ["\n", "\r\n", "\r", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}"] {
            let blank = "\t\u{A0}" + newline
            let prompt = blank + " " + line + "\t" + newline + unrelated
            let result = TaskPresentation.sessionTitle(" ", prompt: prompt, project: "example")
            XCTAssertEqual(result.display, prefix)
            XCTAssertEqual(Array(result.source.utf8), Array(line.utf8))
            XCTAssertEqual(TaskPresentation.sessionTitle("", prompt: blank, project: "example").display, "example")
        }
    }
}

class SessionSummaryFixture: XCTestCase {
    fileprivate let features = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-chapters-v1"], host: "studio")
    fileprivate func task(_ id: String = "build", host: String? = nil, session: String? = "wrapper",
                          headline: String = "Reading files", provider: ProviderKind = .codex,
                          account: String? = nil, created: UInt64 = 1, attention: TaskAttention? = nil, title: String = "") -> TaskRecord {
        bound(TaskRecord(id: id, prompt: "Build the editor", title: title, provider: provider, cwd: "/example",
                         project: "sample", rexSession: "example", accountId: account, sessionId: session,
                         state: .working, headline: headline, createdAtSecs: created, updatedAtSecs: 2, hostId: host, attention: attention))
    }

    fileprivate let row: [String: Any] = [
        "task_id": "build", "session_id": "wrapper", "source": "supplied_digests",
        "trail_session_id": "codex:22635b11502532f4bbc60355",
        "chapter": ["first_turn": 2, "last_turn": 3, "title": "Editor layout", "summary": "The editor keeps the cursor in view."],
        "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": "The resize tests passed."],
        "pending_from": 4, "pending_turn": ["turn": 4, "exchange_id": "e4", "request": "Try again", "response": "Test run"]
    ]

    fileprivate func response(_ rows: [[String: Any]], host: String = "studio") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["host_id": host, "sessions": rows])
    }

    fileprivate func bound(_ task: TaskRecord, id: String = "11111111-1111-1111-1111-111111111111",
                           account: String = "work", provider: String = "codex") -> TaskRecord {
        var value = task
        value.facets["vapor.native_session"] = .object([
            "provider": .string(provider), "id": .string(id), "account_id": .string(account)
        ])
        return value
    }
}

final class SessionSummaryTests: SessionSummaryFixture {
    // spec[verify session.grid.activity] spec[verify session.summary.one]
    func testPullRequestsLeaveRoomForTheTurnAndLiveActivity() throws {
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        let summary = try XCTUnwrap(request.read(response([row])).first)
        for phase in ["merged", "merging", "advisory", "checking"] {
            var active = task()
            active.facets[TaskLanding.facetKey] = .object(["pr": .int(23), "phase": .string(phase)])
            let finished = SessionDisplay(active, summary: summary.withoutPreview())
            XCTAssertEqual(finished.status, summary.latest.summary)
            XCTAssertTrue(finished.statusIsProse)
            XCTAssertEqual(finished.activity, "Reading files")
            XCTAssertEqual(finished.supplement?.text, TaskPresentation.landingStatus(active))
            XCTAssertFalse(finished.reportsLanding)
            XCTAssertTrue(SessionDisplay(active).reportsLanding)
            let during = SessionDisplay(active, summary: summary)
            XCTAssertEqual(during.latestTurn, summary.latest.summary)
            XCTAssertTrue(during.showingPreview)
            XCTAssertEqual(during.supplement, .turn(summary.latest.summary))
            XCTAssertEqual(during.progress, "Reading files")
            XCTAssertEqual(SessionDisplay(active).status, TaskPresentation.landingStatus(active))
        }
    }

    // spec[verify summary.final.fallback] spec[verify session.timeline.from-trail]
    func testPreparedRowsStillRequireTheSameLocalHostAndCurrentPermissions() throws {
        let modern = DaemonFeatures(version: nil, features: features.features + ["history-reply-excerpt-v1"], host: "studio")
        let remote = DaemonFeatures(version: nil, features: modern.features, host: "away")
        let legacy = DaemonFeatures(version: nil, features: ["history-session-summaries-v1"], host: "studio")
        let a = task("a")
        let b = task("b", host: "studio")
        let first = try XCTUnwrap(SessionSummaryRequest.Row(a, host: "studio", visible: true))
        let second = try XCTUnwrap(SessionSummaryRequest.Row(b, host: "studio", visible: false))
        let rows = [first, second]
        let request = try XCTUnwrap(SessionSummaryRequest(rows: rows[...], features: modern, local: true))
        XCTAssertEqual(request, SessionSummaryRequest(tasks: [a, b], features: modern, local: true, visible: [a.hostIdentity]))
        XCTAssertEqual(request.replyIDs, ["a"])
        let reduced = try XCTUnwrap(SessionSummaryRequest(rows: rows[...], features: features, local: true))
        XCTAssertTrue(reduced.replyIDs.isEmpty)
        XCTAssertNil(SessionSummaryRequest.Row(b, host: "away", visible: true))
        XCTAssertNil(SessionSummaryRequest(rows: rows[...], features: modern, local: false))
        XCTAssertNil(SessionSummaryRequest(rows: [first], features: remote, local: true))
        XCTAssertNil(SessionSummaryRequest(rows: rows[...], features: legacy, local: true))
        XCTAssertNil(SessionSummaryRequest(rows: [first, first], features: modern, local: true))
        XCTAssertNil(SessionSummaryRequest(rows: [], features: modern, local: true))
        let away = try XCTUnwrap(SessionSummaryRequest.Row(task("c"), host: "away", visible: true))
        XCTAssertNil(SessionSummaryRequest(rows: [first, away], features: modern, local: true))

        let oversized = try (0...SessionSummaryRequest.limit).map { index in
            try XCTUnwrap(SessionSummaryRequest.Row(task("row-\(index)"), host: "studio", visible: true))
        }
        XCTAssertNil(SessionSummaryRequest(rows: oversized[...], features: modern, local: true))
        XCTAssertNotNil(SessionSummaryRequest(rows: oversized.dropFirst(), features: modern, local: true))
    }

    // spec[verify summary.final.fallback] spec[verify session.timeline.from-trail]
    func testLocalExcerptNeedsAnAdvertisedFeatureAndExactTurn() throws {
        let modern = DaemonFeatures(version: nil, features: features.features + ["history-reply-excerpt-v1"], host: "studio")
        let current = task()
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [current], features: modern, local: true))
        let older = try XCTUnwrap(SessionSummaryRequest(tasks: [current], features: features, local: true))
        let query = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        let selection = try XCTUnwrap((query["tasks"] as? [[String: Any]])?.first)
        XCTAssertEqual(selection["reply_excerpt"] as? Bool, true)
        var fallback = row
        fallback["source"] = "indexed_activity"
        fallback["chapter"] = ["first_turn": 1, "last_turn": 3, "summary": "Three turns."]
        fallback["latest_turn"] = ["turn": 3, "exchange_id": "e3", "summary": "Completed."]
        fallback["pending_turn"] = nil
        func excerpt(_ summary: String, turn: Int = 3, exchange: String = "e3") -> [String: Any] {
            ["turn": turn, "exchange_id": exchange, "summary": summary]
        }
        fallback["reply_excerpt"] = excerpt("The dashboard test passed.")
        let reply = try response([fallback])
        let summary = try XCTUnwrap(request.read(reply).first)
        let display = SessionDisplay(current, summary: summary)
        XCTAssertNil(display.latestTurn)
        XCTAssertFalse(display.showingPreview)
        XCTAssertTrue(display.statusIsProse)
        XCTAssertTrue(display.status?.contains("dashboard test passed") == true)
        XCTAssertNil(SessionDisplay(task(session: "other"), summary: summary).status)
        XCTAssertThrowsError(try older.read(reply))
        for bad in ["", "e2", "e3\n", String(repeating: "e", count: 257)] {
            var invalid = fallback
            invalid["reply_excerpt"] = excerpt("Wrong exchange", exchange: bad)
            XCTAssertThrowsError(try request.read(response([invalid])))
        }
        var later = row
        later["pending_turn"] = nil
        later["reply_excerpt"] = excerpt("The retry passed.", turn: 5, exchange: "e5")
        let hybrid = try XCTUnwrap(request.read(response([later])).first)
        let full = DaemonFeatures(version: nil, features: modern.features + ["history-turn-original-v1"], host: "studio")
        let reader = try XCTUnwrap(SessionChapterRequest(task: current, features: full, local: true))
        let original = try XCTUnwrap(reader.originalReply(hybrid))
        XCTAssertEqual(original.exchange, "e5")
        XCTAssertEqual(original.turn, 5)
        XCTAssertNil(SessionChapterRequest(task: task("other"), features: full, local: true)?.originalReply(hybrid))
        XCTAssertNil(SessionChapterRequest(task: current, features: modern, local: true)?.originalReply(hybrid))
        XCTAssertNil(SessionChapterRequest(task: current, features: full, local: false)?.originalReply(hybrid))
        XCTAssertNil(reader.originalReply(try XCTUnwrap(request.read(response([row])).first)))
        let displayAfterRetry = SessionDisplay(current, summary: hybrid)
        XCTAssertEqual(displayAfterRetry.title, "Build the editor")
        XCTAssertEqual(displayAfterRetry.status, "Reply · The retry passed.")
        XCTAssertEqual(hybrid.latest.summary, "The resize tests passed.")
        XCTAssertNil(displayAfterRetry.latestTurn)
        later["reply_excerpt"] = excerpt("Out of range", turn: Int(UInt32.max) + 1, exchange: "e6")
        XCTAssertThrowsError(try request.read(response([later])))
        later["reply_excerpt"] = excerpt("Old turn")
        XCTAssertThrowsError(try request.read(response([later])))
        later["reply_excerpt"] = excerpt("Reused exchange", turn: 4)
        XCTAssertThrowsError(try request.read(response([later])))
        later["reply_excerpt"] = excerpt("New exchange", turn: 4, exchange: "e4")
        later["pending_from"] = nil
        XCTAssertThrowsError(try request.read(response([later])))
        for pending in [1, 2, 3, 5] {
            var invalid = fallback
            invalid["pending_from"] = pending
            XCTAssertThrowsError(try request.read(response([invalid])))
        }
        for bad in ["", "a\nb", String(repeating: "a ", count: 41), String(repeating: "字", count: 141)] {
            fallback["reply_excerpt"] = excerpt(bad)
            XCTAssertThrowsError(try request.read(response([fallback])))
        }
        for kind in ["supplied_digests", "indexed_activity"] {
            var invalid = row
            invalid["source"] = kind
            invalid["reply_excerpt"] = excerpt("Old reply")
            XCTAssertThrowsError(try request.read(response([invalid])))
        }
    }

    // spec[verify session.summary.one] spec[verify markdown.rich.shared]
    func testMissingSummaryStaysAStatusBesideANewQuestionAndInTheRow() throws {
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        for message in ["Summary unavailable. Turn failed.", "Summary unavailable. Turn interrupted.",
                        "Summary unavailable. Turn exceeds the size limit.",
                        "Summary unavailable. Open the original reply."] {
            var finished = row
            finished["pending_from"] = nil
            finished["pending_turn"] = nil
            finished["latest_turn"] = ["turn": 3, "exchange_id": "e3", "summary": message]
            let summary = try XCTUnwrap(request.read(response([finished])).first)
            let current = SessionDisplay(task(), summary: summary)
            XCTAssertEqual(current.status, message)
            XCTAssertNil(current.prose)
            let ask = TaskAttention(kind: .question, message: "Read **this**?", sinceSecs: 2)
            let waiting = SessionDisplay(task(attention: ask), summary: summary)
            XCTAssertEqual(waiting.supplement, .report(message))
            XCTAssertEqual(waiting.prose?.source, ask.message)
        }
    }

    // spec[verify markdown.rich.shared] spec[verify session.summary.one]
    func testProseInCompactRowsNeverInterpretsAPermissionOrAReplacedSession() throws {
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        var finished = row
        finished["pending_from"] = nil
        finished["pending_turn"] = nil
        finished["latest_turn"] = ["turn": 3, "exchange_id": "e3", "summary": "Run **tests**"]
        let summary = try XCTUnwrap(request.read(response([finished])).first)
        let current = SessionDisplay(task(), summary: summary)
        XCTAssertTrue(current.statusIsProse)
        XCTAssertEqual(current.status, "Run **tests**")
        XCTAssertEqual(current.prose?.prefix, "✦ ")
        let excerpt = SessionDisplay.Prose.turn("Excerpt · ## Reply")
        XCTAssertEqual(excerpt.prefix, "Excerpt · ")
        XCTAssertEqual(excerpt.source, "## Reply")
        XCTAssertFalse(SessionDisplay(task(session: "other"), summary: summary).statusIsProse)
        let pending = try XCTUnwrap(request.read(response([row])).first)
        XCTAssertTrue(SessionDisplay(task(), summary: pending).statusIsProse)
        for kind in [AttentionKind.question, .permission] {
            let attention = TaskAttention(kind: kind, message: "Run **tests**", sinceSecs: 2)
            let display = SessionDisplay(task(attention: attention), summary: summary)
            XCTAssertEqual(display.statusIsProse, kind == .question)
            XCTAssertEqual(display.status, "\(kind.label): Run **tests**")
        }
    }
}

final class SessionSummaryChapterTests: SessionSummaryFixture {
    // spec[verify session.timeline.from-trail] spec[verify naming.compat.features]
    func testCompactReadRequiresTheObservedConversationOnTheFirstReply() throws {
        let modern = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v1",
                                                           "history-session-summaries-v2"], host: "studio")
        let legacy = DaemonFeatures(version: "0.7.34", features: ["history-chapters-v1", "history-session-summaries-v1"], host: "studio")
        let source = task()
        XCTAssertNil(SessionSummaryRequest(tasks: [source], features: legacy, local: true))
        XCTAssertFalse(try XCTUnwrap(SessionChapterRequest(task: source, features: legacy, local: true)).tracksSummary)
        XCTAssertTrue(try XCTUnwrap(SessionChapterRequest(task: source, features: modern, local: true)).tracksSummary)
        let query = try XCTUnwrap(SessionSummaryRequest(tasks: [source], features: modern, local: true))
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(query)) as? [String: Any])
        let trail = "codex:22635b11502532f4bbc60355"
        XCTAssertEqual(wire["tasks"] as? [[String: String]], [["task_id": "build", "session_id": "wrapper", "trail_session_id": trail]])
        var reply = row
        reply["trail_session_id"] = trail
        XCTAssertEqual(try query.read(response([reply])).first?.chapter.title, "Editor layout")
        for other in [nil, "", "codex:be091036101ef54cb90cfb22", "claude:82ad9c90e8efc1122ff0194a", trail.uppercased()] {
            reply["trail_session_id"] = other
            XCTAssertThrowsError(try query.read(response([reply])))
        }
        XCTAssertTrue(try query.read(response([])).isEmpty)
    }

    // spec[verify session.timeline.from-trail] spec[verify session.summary.older-daemon]
    func testOnlyAMissionWithLocalReceiptsCanRequestAnUnboundBatch() throws {
        let wrapper = "mission-" + String(repeating: "a", count: 32)
        var mission = task(session: wrapper)
        mission.facets.removeValue(forKey: "vapor.native_session")
        var ordinary = task()
        ordinary.facets.removeValue(forKey: "vapor.native_session")
        // Health can follow a wrapper before it has a native conversation.
        let localKey = try XCTUnwrap(SessionSummaryRequest.Selection(ordinary, host: "studio"))
        XCTAssertThrowsError(try JSONEncoder().encode(localKey))
        XCTAssertNil(SessionChapterRequest(task: ordinary, features: features, local: true))
        for names in [["history-session-summaries-v1"], ["history-session-summaries-v2"]] {
            let host = DaemonFeatures(version: nil, features: names, host: "studio")
            XCTAssertNil(SessionSummaryRequest(tasks: [ordinary], features: host, local: true))
            XCTAssertNil(SessionSummaryRequest(tasks: [bound(mission, id: "bad")], features: host, local: true))
            XCTAssertNil(SessionSummaryRequest(tasks: [mission], features: host, local: false))
            let query = try XCTUnwrap(SessionSummaryRequest(tasks: [mission], features: host, local: true))
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(query)) as? [String: Any])
            XCTAssertEqual(wire["tasks"] as? [[String: String]], [["task_id": "build", "session_id": wrapper]])
            var reply = row
            reply["session_id"] = wrapper
            reply["trail_session_id"] = nil
            XCTAssertEqual(try query.read(response([reply])).count, 1)
            reply["trail_session_id"] = "codex:22635b11502532f4bbc60355"
            XCTAssertThrowsError(try query.read(response([reply])))
        }
    }

    // The wrapper can re-register on another harness in the same second.
    func testPrivateSummaryAndChapterIdentityFollowTheNativeConversationWithoutSendingIt() throws {
        let original = task(account: "work")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [original], features: features, local: true))
        let details = try XCTUnwrap(SessionChapterRequest(task: original, features: features, local: true))
        let summary = try XCTUnwrap(batch.read(response([row])).first)
        XCTAssertNotNil(summary.pendingTurn)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var missing = original
        missing.facets.removeValue(forKey: "vapor.native_session")
        let unbound = [missing, bound(original, provider: "claude"), task(provider: .claude, account: "work")]
        let moved = bound(original, id: "22222222-2222-2222-2222-222222222222")
        for next in unbound + [
            moved, bound(original, account: "personal"), task(account: "personal"), task(account: "work", created: 2)
        ] {
            let batchRequest = SessionSummaryRequest(tasks: [next], features: features, local: true)
            let chapter = SessionChapterRequest(task: next, features: features, local: true)
            if unbound.contains(next) {
                XCTAssertNil(batchRequest)
                XCTAssertNil(chapter)
            } else {
                let query = try XCTUnwrap(batchRequest)
                XCTAssertNotEqual(batch, query)
                XCTAssertEqual(try encoder.encode(batch) != encoder.encode(query), next == moved)
                let request = try XCTUnwrap(chapter)
                XCTAssertNotEqual(details, request)
                XCTAssertEqual(try encoder.encode(details), try encoder.encode(request))
            }
            let display = SessionDisplay(next, summary: summary)
            XCTAssertEqual(display.title, "Build the editor")
            XCTAssertNil(display.pending)
            XCTAssertNil(display.latestTurn)
        }
        let a = bound(original, account: "café")
        let b = bound(original, account: "cafe\u{301}")
        let first = try XCTUnwrap(SessionSummaryRequest(tasks: [a], features: features, local: true))
        let second = try XCTUnwrap(SessionSummaryRequest(tasks: [b], features: features, local: true))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(try XCTUnwrap(first.read(response([row])).first).matches(b))
        XCTAssertEqual(try encoder.encode(first), try encoder.encode(second))
        for id in ["café", "cafe\u{301}"] {
            XCTAssertNil(SessionSummaryRequest(tasks: [bound(original, id: id)], features: features, local: true))
        }
        var unrelated = original
        unrelated.facets["session-art"] = .string("new icon")
        XCTAssertTrue(summary.matches(unrelated))
        XCTAssertEqual(try encoder.encode(details), Data(#"{"host_id":"studio","session_id":"wrapper","task_id":"build"}"#.utf8))
    }

    func testSameNumberWithANewSourceOrExchangeInvalidatesTheDisplayedChapter() throws {
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        func head(_ value: [String: Any]) throws -> SessionSummary.Head {
            try XCTUnwrap(batch.read(response([value])).first?.head)
        }
        let original = try head(row)
        var indexed = row
        indexed["source"] = "indexed_activity"
        XCTAssertNotEqual(try head(indexed), original)
        var newer = row
        newer["latest_turn"] = ["turn": 3, "exchange_id": "replacement", "summary": "A new reply."]
        XCTAssertNotEqual(try head(newer), original)
        newer = row
        newer["pending_turn"] = ["turn": 4, "exchange_id": "new", "request": "Other request", "response": "Other reply"]
        XCTAssertNotEqual(try head(newer), original)
        newer["pending_turn"] = nil
        XCTAssertNotEqual(try head(newer), original)
    }

    // spec[verify session.summary.one]
    func testChapterReadFollowsCorrectionsAndWithdrawalsWithUnchangedExchangeIDs() throws {
        let query = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        func head(_ value: [String: Any]) throws -> SessionSummary.Head {
            try XCTUnwrap(query.read(response([value])).first?.head)
        }
        let original = try head(row)
        XCTAssertEqual(try head(row), original)
        for (field, key, value) in [
            ("chapter", "title", "Corrected title"),
            ("chapter", "summary", "Corrected chapter."),
            ("latest_turn", "summary", "Redacted turn."),
            ("pending_turn", "request", "Revised request"),
            ("pending_turn", "response", "")
        ] {
            var changed = row
            var object = try XCTUnwrap(row[field] as? [String: Any])
            object[key] = value
            changed[field] = object
            XCTAssertNotEqual(try head(changed), original, "\(field).\(key)")
        }
        var withdrawn = row
        withdrawn["pending_turn"] = nil
        XCTAssertNotEqual(try head(withdrawn), original)
        XCTAssertNil(try query.read(response([])).first?.head)
    }

    // spec[verify markdown.source.utf8] spec[verify session.timeline.live-history]
    func testChapterReaderRetiresCanonicallyEquivalentTextAndExchangeIDs() throws {
        let modern = DaemonFeatures(version: nil, features: features.features + [
            "history-reply-excerpt-v1", "history-turn-original-v1"
        ], host: "studio")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: modern, local: true))
        let reader = try XCTUnwrap(SessionChapterRequest(task: task(), features: modern, local: true))
        let before = "Caf\u{e9}", after = "Cafe\u{301}"
        XCTAssertEqual(before, after)
        for (field, key) in [
            ("chapter", "title"), ("chapter", "summary"), ("latest_turn", "exchange_id"), ("latest_turn", "summary"),
            ("pending_turn", "exchange_id"), ("pending_turn", "request"), ("pending_turn", "response"),
            ("reply_excerpt", "exchange_id"), ("reply_excerpt", "summary")
        ] {
            let name = "\(field).\(key)"
            func read(_ text: String) throws -> (SessionSummary, SessionChapters) {
                var value = row
                if field == "reply_excerpt" {
                    value["pending_turn"] = nil
                    value[field] = ["turn": 5, "exchange_id": "e5", "summary": "Finished the check."]
                }
                var object = try XCTUnwrap(value[field] as? [String: Any])
                object[key] = text
                value[field] = object
                let summary = try XCTUnwrap(batch.read(response([value])).first)
                value["host_id"] = "studio"
                value["state"] = "ready"
                value["reply_excerpt"] = nil
                var query = reader
                var chapter = try XCTUnwrap(value["chapter"] as? [String: Any])
                if key == "summary" || field == "pending_turn" {
                    query.expand = 2
                    let last = try XCTUnwrap(value.removeValue(forKey: "latest_turn"))
                    chapter["turns"] = [["turn": 2, "exchange_id": "e2", "summary": "Second."], last]
                }
                value["chapters"] = [["first_turn": 1, "last_turn": 1, "summary": "First."], chapter]
                return (summary, try XCTUnwrap(query.read(JSONSerialization.data(withJSONObject: value))))
            }
            let (old, delayed) = try read(before)
            let (fresh, page) = try read(after)
            XCTAssertNotEqual(old.head, fresh.head, name)
            XCTAssertNil(SessionChapterDisplay(summary: fresh, history: delayed, displayedHead: old.head).history, name)
            let late = SessionChapterDisplay(summary: fresh, history: delayed, displayedHead: fresh.head)
            if field == "chapter" || field == "latest_turn" {
                XCTAssertNil(late.history, name)
            } else if field == "pending_turn" {
                XCTAssertEqual(late.history?.current?.turns?.count, 2, name)
                XCTAssertNil(late.preview, name)
                let expired = fresh.withoutPreview()
                let kept = SessionChapterDisplay(summary: expired, history: page, displayedHead: expired.head)
                XCTAssertNotNil(kept.history, name)
                XCTAssertNil(kept.preview, name)
            }
            let current = SessionChapterDisplay(summary: fresh, history: page, displayedHead: fresh.head)
            XCTAssertNotNil(current.history, name)
            XCTAssertEqual(current.preview, fresh.pendingTurn, name)
            if field == "latest_turn", key == "exchange_id" {
                let latest = try XCTUnwrap(current.history?.latestTurn)
                XCTAssertEqual(Array(try XCTUnwrap(reader.original(latest)).exchange.utf8), Array(after.utf8))
            } else if field == "reply_excerpt", key == "exchange_id" {
                XCTAssertEqual(Array(try XCTUnwrap(reader.originalReply(fresh)).exchange.utf8), Array(after.utf8))
            }
        }
    }

    // spec[verify session.timeline.live-history]
    func testEarlierChapterRetryKeepsOnlyTheNumberWhenHistoryIsBehind() throws {
        let task = bound(task())
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [task], features: features, local: true))
        let summary = try XCTUnwrap(batch.read(response([row])).first)
        var read = try XCTUnwrap(SessionChapterRequest(task: task, features: features, local: true))
        read.expand = 1
        var previous = row
        previous["state"] = "ready"
        previous["host_id"] = "studio"
        previous["pending_from"] = nil
        previous["pending_turn"] = nil
        previous["latest_turn"] = ["turn": 2, "exchange_id": "e2", "summary": "First change."]
        previous["chapters"] = [
            ["first_turn": 1, "last_turn": 1, "summary": "Initial layout.",
             "turns": [["turn": 1, "exchange_id": "e1", "summary": "Checked the baseline."]]],
            ["first_turn": 2, "last_turn": 2, "summary": "Changed the layout."]
        ]
        func readPage() throws -> SessionChapters {
            try XCTUnwrap(read.read(JSONSerialization.data(withJSONObject: previous)))
        }
        let old = try readPage()
        let display = SessionChapterDisplay(summary: summary, history: old, displayedHead: summary.head, request: read)
        XCTAssertNil(display.history)
        XCTAssertEqual(display.latest, summary.latest)
        XCTAssertEqual(summary.earlierChapterToRetry(1, from: old), 1)
        XCTAssertNil(summary.earlierChapterToRetry(nil, from: old))
        XCTAssertNil(summary.earlierChapterToRetry(2, from: old))
        XCTAssertNil(summary.earlierChapterToRetry(1, from: nil))
        previous["source"] = "indexed_activity"
        XCTAssertNil(summary.earlierChapterToRetry(1, from: try readPage()))
    }

    // spec[verify session.summary.one] spec[verify summary.pending.original]
    func testChapterReaderKeepsTheAuthorizedBatchWhenHistoryIsMissingOrStale() throws {
        let query = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        let summary = try XCTUnwrap(query.read(response([row])).first)
        let unavailable = SessionChapterDisplay(summary: summary, history: nil, displayedHead: summary.head)
        XCTAssertNil(unavailable.history)
        XCTAssertEqual(unavailable.chapter, summary.chapter)
        XCTAssertEqual(unavailable.latest, summary.latest)
        XCTAssertEqual(unavailable.preview, summary.pendingTurn)

        var indexed = row
        indexed["source"] = "indexed_activity"
        let first = try XCTUnwrap(query.read(response([indexed])).first)
        let batchOnly = SessionChapterDisplay(summary: first)
        XCTAssertNil(batchOnly.chapter)
        XCTAssertNil(batchOnly.latest)
        XCTAssertEqual(batchOnly.preview, summary.pendingTurn)

        let request = try XCTUnwrap(SessionChapterRequest(task: bound(task()), features: features, local: true))
        var response = row
        response["state"] = "ready"
        response["host_id"] = "studio"
        response["trail_session_id"] = "codex:22635b11502532f4bbc60355"
        let current = try XCTUnwrap(row["chapter"] as? [String: Any])
        response["chapters"] = [["first_turn": 1, "last_turn": 1, "summary": "First turn."], current]
        let page = try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: response)))
        let loaded = SessionChapterDisplay(summary: summary, history: page, displayedHead: summary.head)
        XCTAssertNotNil(loaded.history)
        XCTAssertNil(loaded.chapter)
        XCTAssertNil(loaded.latest)
        let changed = SessionChapterDisplay(summary: first, history: page, displayedHead: summary.head)
        XCTAssertNil(changed.history)
        XCTAssertNil(changed.chapter)
        XCTAssertEqual(changed.preview, first.pendingTurn)
        let withdrawn = SessionChapterDisplay(summary: nil, history: page, displayedHead: summary.head)
        XCTAssertNil(withdrawn.history)
        XCTAssertNil(withdrawn.preview)

        // A delayed detail reply can arrive after the first batch returned no row.
        let missed = SessionChapterDisplay(summary: nil, history: page, displayedHead: nil, request: request)
        XCTAssertNil(missed.history)
        let activityOnly = SessionChapterDisplay(summary: first, history: page, displayedHead: first.head)
        XCTAssertNil(activityOnly.history)

        // The host may replace text without changing the turn or its exchange.
        var corrected = row
        corrected["chapter"] = current.merging(["summary": "Revised chapter."]) { _, new in new }
        let replacement = try XCTUnwrap(query.read(self.response([corrected])).first)
        let stale = SessionChapterDisplay(summary: replacement, history: page, displayedHead: replacement.head)
        XCTAssertNil(stale.history)
        XCTAssertEqual(stale.chapter, replacement.chapter)

        var expanded = request
        expanded.expand = 2
        var detail = response
        var chapters = try XCTUnwrap(detail["chapters"] as? [[String: Any]])
        let last = try XCTUnwrap(detail.removeValue(forKey: "latest_turn"))
        chapters[1]["turns"] = [["turn": 2, "exchange_id": "e2", "summary": "A second test."], last]
        detail["chapters"] = chapters
        let full = try XCTUnwrap(expanded.read(JSONSerialization.data(withJSONObject: detail)))
        XCTAssertNotNil(SessionChapterDisplay(summary: summary, history: full, displayedHead: summary.head).history)

        let old = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "studio")
        let legacy = try XCTUnwrap(SessionChapterRequest(task: bound(task()), features: old, local: true))
        XCTAssertNotNil(SessionChapterDisplay(summary: nil, history: page, request: legacy).history)
        response["source"] = "indexed_activity"
        let activity = try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: response)))
        XCTAssertNotNil(SessionChapterDisplay(summary: nil, history: activity, request: request).history)
    }
}

final class SessionSummaryWireTests: SessionSummaryFixture {
    // spec[verify session.summary.older-daemon]
    func testNegotiatesOnlyTheSelectedLocalHostAndOnlySendsIdentifiers() throws {
        XCTAssertNil(SessionSummaryRequest(tasks: [task()], features: features, local: false))
        XCTAssertNil(SessionSummaryRequest(tasks: [task()], features: nil, local: true))
        XCTAssertNil(SessionSummaryRequest(tasks: [task()], features: .init(version: "99", features: [], host: "studio"), local: true))
        XCTAssertNil(SessionSummaryRequest(tasks: [task(host: "laptop")], features: features, local: true))
        XCTAssertNil(SessionSummaryRequest(tasks: [task(), task(session: "new")], features: features, local: true))
        XCTAssertNil(SessionSummaryRequest(tasks: [], features: features, local: true))
        func batch(_ count: Int) -> SessionSummaryRequest? {
            SessionSummaryRequest(tasks: (0..<count).map { task("id-\($0)") }, features: features, local: true)
        }
        XCTAssertNotNil(batch(32))
        XCTAssertNil(batch(33))
        for value in ["", "a/b", "a\nb", "café", String(repeating: "a", count: 257)] {
            XCTAssertNil(SessionSummaryRequest(tasks: [task(value)], features: features, local: true))
            XCTAssertNil(SessionSummaryRequest(tasks: [task(session: value)], features: features, local: true))
        }
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["host_id", "tasks"])
        XCTAssertEqual(json["host_id"] as? String, "studio")
        XCTAssertEqual(json["tasks"] as? [[String: String]], [["session_id": "wrapper", "task_id": "build",
                                                            "trail_session_id": "codex:22635b11502532f4bbc60355"]])
    }

    func testResponseOmitsUnavailableRowsButNeverSubstitutesIdentities() throws {
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task(), task("docs", session: nil)], features: features, local: true))
        XCTAssertTrue(try request.read(response([])).isEmpty)
        XCTAssertEqual(try request.read(response([row])).count, 1)
        XCTAssertThrowsError(try request.read(response([row], host: "other")))
        XCTAssertThrowsError(try request.read(response([row, row])))
        var bad = row
        bad["task_id"] = "other"
        XCTAssertThrowsError(try request.read(response([bad])))
        bad["task_id"] = "docs"
        XCTAssertThrowsError(try request.read(response([bad])))
        bad["session_id"] = NSNull()
        XCTAssertEqual(try request.read(response([bad, row])).count, 2)
        bad["task_id"] = "build"
        XCTAssertThrowsError(try request.read(response([bad])))
        let chapter = try XCTUnwrap(SessionChapterRequest(task: bound(task(session: nil)), features: features, local: true))
        var details = row
        details["state"] = "ready"
        details["host_id"] = "studio"
        details["trail_session_id"] = "codex:22635b11502532f4bbc60355"
        details["chapters"] = [["first_turn": 1, "last_turn": 3, "title": "Editor layout", "summary": "The editor fits."]]
        XCTAssertThrowsError(try chapter.read(JSONSerialization.data(withJSONObject: details)))
        details["session_id"] = NSNull()
        let valid = try XCTUnwrap(chapter.read(JSONSerialization.data(withJSONObject: details)))
        XCTAssertEqual(valid.chapters.first?.title, "Editor layout")
        XCTAssertEqual(valid.pendingTurn?.response, "Test run")
    }

    // spec[verify session.grid.identity] spec[verify session.summary.one]
    func testNewChaptersUpdateTheSummaryWithoutRenamingTheSession() throws {
        let current = task(title: "Repair scrolling")
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [current], features: features, local: true))
        let summary = try XCTUnwrap(request.read(response([row])).first)
        XCTAssertEqual(SessionDisplay(current).title, current.title)
        let display = SessionDisplay(current, summary: summary)
        XCTAssertEqual(display.title, current.title)
        XCTAssertEqual(display.titleSource, current.title)
        XCTAssertEqual(display.latestTurn, "The resize tests passed.")
        XCTAssertEqual(summary.chapter.title, "Editor layout")
        XCTAssertEqual(SessionDisplay(current, summary: nil).title, current.title)
    }

    func testLegacySessionKeepsItsFallbackWhileTheChapterAppearsAndDisappears() throws {
        let current = task(title: "  ")
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [current], features: features, local: true))
        let summary = try XCTUnwrap(request.read(response([row])).first)
        for batch in [nil, summary, nil] {
            let display = SessionDisplay(current, summary: batch)
            XCTAssertEqual(display.title, "Build the editor")
            let chapter = SessionChapterDisplay(summary: batch)
            XCTAssertEqual(chapter.currentTitle(excluding: display.title), batch == nil ? nil : "Editor layout")
            XCTAssertNil(chapter.currentTitle(excluding: "Editor layout"))
        }
    }

    func testAccessCheckedPreviewIsBoundedAndDoesNotReplaceTheLastSummary() throws {
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        let summary = try XCTUnwrap(request.read(response([row])).first)
        let display = SessionDisplay(task(), summary: summary)
        XCTAssertEqual(display.title, "Build the editor")
        XCTAssertEqual(display.latestTurn, "The resize tests passed.")
        XCTAssertEqual(display.activity, "Reading files")
        XCTAssertEqual(display.pending?.request, "Try again")
        XCTAssertEqual(display.pending?.response, "Test run")
        XCTAssertEqual(display.progress, "Reading files")
        XCTAssertEqual(display.status, "Summarizing · Test run")
        let switched = SessionDisplay(task(session: "new"), summary: summary)
        XCTAssertEqual(switched.title, "Build the editor")
        XCTAssertNil(switched.latestTurn)
        XCTAssertNil(switched.pending)
        for (key, value) in [("title", String(repeating: "t", count: 97)), ("summary", ""), ("summary", String(repeating: "a", count: 2049))] {
            var bad = row
            var chapter = try XCTUnwrap(row["chapter"] as? [String: Any])
            chapter[key] = value
            bad["chapter"] = chapter
            XCTAssertThrowsError(try request.read(response([bad])))
        }
        var bad = row
        bad["pending_from"] = 3
        XCTAssertThrowsError(try request.read(response([bad])))
        bad["pending_from"] = 4
        bad["pending_turn"] = ["turn": 4, "exchange_id": "e4", "request": "Check", "response": String(repeating: "a", count: 2049)]
        XCTAssertThrowsError(try request.read(response([bad])))
        bad["pending_turn"] = nil
        XCTAssertNil(try request.read(response([bad])).first?.pendingTurn)
        bad["latest_turn"] = ["turn": 1, "exchange_id": "e1", "summary": "Wrong turn"]
        XCTAssertThrowsError(try request.read(response([bad])))
    }

    func testIndexedActivityShowsOnlyVerifiedRawTurnAndPublicLiveLabels() throws {
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task()], features: features, local: true))
        var activity = row
        activity["source"] = "indexed_activity"
        activity["chapter"] = ["first_turn": 1, "last_turn": 4, "summary": "Recorded 4 usage records"]
        activity["latest_turn"] = ["turn": 4, "exchange_id": "e4", "summary": "Recorded usage"]
        let summary = try XCTUnwrap(request.read(response([activity])).first)
        let display = SessionDisplay(task(), summary: summary)
        XCTAssertEqual(display.title, "Build the editor")
        XCTAssertNil(display.latestTurn)
        XCTAssertEqual(display.pending?.request, "Try again")
        XCTAssertEqual(display.activity, "Reading files")
        XCTAssertEqual(SessionDisplay(task(headline: "unverified text")).activity, "Working")
        XCTAssertEqual(SessionDisplay(task(), current: false).activity, "Updates paused")
        XCTAssertNil(SessionDisplay(task(), current: false).status)
        for label in ["Thinking", "Reading files", "Editing files", "Running commands", "Searching", "Calling tools", "Working", "Waiting for client status"] {
            XCTAssertEqual(SessionDisplay(task(headline: label)).activity, label)
            XCTAssertNil(SessionDisplay(task(headline: label)).status)
        }
    }

    // spec[verify session.grid.activity] spec[verify session.summary.older-daemon]
    func testResumingWithoutNewActivityDoesNotRepeatAnAnsweredQuestion() throws {
        // A wrapper that reports working without detail can leave its last question in the headline.
        for headline in ["Allow running tests?", "Ready", "Reading files /private/example", "Running on codex:other"] {
            let resumed = task(headline: headline, account: "codex:work")
            XCTAssertEqual(SessionDisplay(resumed).activity, "Working")
            XCTAssertNil(SessionDisplay(resumed).status)
            XCTAssertNil(TaskPresentation.statusText(resumed))
        }
        for headline in ["Running on codex:work", "Continued on codex:work"] {
            XCTAssertEqual(SessionDisplay(task(headline: headline, account: "codex:work")).status, headline)
            XCTAssertEqual(SessionDisplay(task(headline: headline)).status, headline)
        }
        for headline in ["Running on codex:", "Running on claude:work", "Continued on codex:work?", "Running on codex:work with changes"] {
            XCTAssertNil(SessionDisplay(task(headline: headline)).status)
        }
        for headline in ["Switching harness: limit reached", "Looking for a login with room"] {
            let switching = task(headline: headline)
            let display = SessionDisplay(switching)
            XCTAssertTrue(display.isSwitching)
            XCTAssertEqual(display.progress, "Looking for a login with room")
            XCTAssertEqual(TaskPresentation.statusText(switching), display.progress)
            XCTAssertNil(display.status)
            XCTAssertFalse(SessionDisplay(switching, current: false).isSwitching)
            XCTAssertFalse(ActivitySweepState(task: switching, active: true).active)
        }
        let compacting = task(headline: "Compacting the conversation")
        XCTAssertEqual(SessionDisplay(compacting).activity, "Compacting the conversation")
        XCTAssertFalse(SessionDisplay(compacting).isSwitching)
        XCTAssertFalse(ActivitySweepState(task: compacting, active: true).active)

        let resumed = task(headline: "Which branch?")
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [resumed], features: features, local: true))
        let summary = try XCTUnwrap(request.read(response([row])).first)
        XCTAssertEqual(SessionDisplay(resumed, summary: summary).status, "Summarizing · Test run")
        XCTAssertEqual(SessionDisplay(resumed, summary: summary.withoutPreview()).status, summary.latest.summary)
    }
}
