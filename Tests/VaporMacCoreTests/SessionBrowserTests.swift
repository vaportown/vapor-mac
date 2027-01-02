// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SessionBrowserTests: XCTestCase {
    #if os(macOS)
    func testShippedApplePackageLinksRustSurface() {
        XCTAssertTrue(VaporAppCoreBridge.shared.isNativeRustCoreLoaded)
    }
    #endif

    private func task(
        _ id: String,
        state: TaskState = .working,
        title: String = "",
        prompt: String = "",
        project: String = "acme-api",
        headline: String = "",
        attention: TaskAttention? = nil,
        rexSession: String = "acme-api",
        origin: TaskOrigin? = nil,
        created: UInt64 = 900,
        updated: UInt64 = 1_000
    ) -> TaskRecord {
        TaskRecord(
            id: id,
            prompt: prompt,
            title: title,
            provider: .claude,
            cwd: "/home/dev/src/\(project)",
            project: project,
            rexSession: rexSession,
            state: state,
            headline: headline,
            createdAtSecs: created,
            updatedAtSecs: updated,
            attention: attention,
            origin: origin
        )
    }

    func testRepeatedTitlesKeepTheShortestFolderContextInAnyOrder() {
        let a = task("one", title: "Review", project: "café/tools/")
        let b = task("two", title: "Review", project: "play/tools")
        let c = task("three", title: "Review", project: "play/art")
        let d = task("four", title: "Separate", project: "play/art")
        let expected = [a.hostIdentity: "café/tools", b.hostIdentity: "play/tools", c.hostIdentity: "art"]
        XCTAssertEqual(SessionBrowser.rowContexts([a, b, c, d]), expected)
        XCTAssertEqual(SessionBrowser.rowContexts([c, a, d, b]), expected)
        XCTAssertTrue(SessionBrowser.rowContexts([a, d]).isEmpty)
        let e = task("five", title: "Review", project: "older/play/tools")
        XCTAssertEqual(SessionBrowser.rowContexts([e, b])[e.hostIdentity], "older/play/tools")
    }

    func testRecoveredMissionChatsKeepTheVisibleSuffix() {
        let a = task("m-01234567-chat", title: "Review", project: "notes")
        let b = task("m-01234567-chat-2", title: "Review", project: "notes")
        let labels = SessionBrowser.rowContexts([a, b])
        XCTAssertTrue(labels[a.hostIdentity]?.hasSuffix(a.id) == true)
        XCTAssertTrue(labels[b.hostIdentity]?.hasSuffix(b.id) == true)
        XCTAssertEqual(labels, SessionBrowser.rowContexts([b, a]))
    }

    func testIdenticalFoldersAndRepeatedIDsKeepSeparateVoiceOverNames() {
        var a = task("same-key-one", title: "Review", project: "client")
        var b = a
        let c = task("same-key-two", title: "Review", project: "client")
        a.hostId = "computer-one"
        b.hostId = "computer-two"
        let labels = SessionBrowser.rowContexts([a, b, c])
        XCTAssertEqual(Set(labels.values).count, 3)
        XCTAssertTrue(labels.values.allSatisfy { $0.contains("client") && !$0.contains("computer-") })
        XCTAssertEqual(labels, SessionBrowser.rowContexts([b, c, a]))
    }

    func testDetailOnlyRepeatsAHeadingWhenTheActualPromptDiffers() {
        let named = task("named", title: "Review relay", prompt: "Review relay")
        let fallback = task("fallback", prompt: "Run the tests")
        let longer = task("long", prompt: "Run the tests\nThen capture the first failure")
        for row in [named, fallback, task("empty", prompt: "  ")] {
            XCTAssertNil(SessionFacts.distinctPrompt(row, title: SessionDisplay(row).title))
        }
        XCTAssertEqual(SessionFacts.distinctPrompt(longer, title: SessionDisplay(longer).title), longer.prompt)
        XCTAssertEqual(SessionFacts.distinctPrompt(named, title: "Reconnect after a timeout"), named.prompt)
        let source = "    **Cafe\u{301}**\n\n- item \n"
        let code = task("code", prompt: source)
        XCTAssertTrue(SessionFacts.hasPrompt(code))
        XCTAssertFalse(SessionFacts.hasPrompt(task("blank", prompt: "  \t\n")))
        let shown = SessionFacts.distinctPrompt(code, title: source.precomposedStringWithCanonicalMapping)
        XCTAssertTrue(shown?.utf8.elementsEqual(source.utf8) == true)
        XCTAssertTrue(ComposerPrompt.aimed(code.prompt, at: "app").utf8.elementsEqual(("@app " + source).utf8))
    }

    func testRexActionsRequireAPaneOrSessionAndIgnoreAnOrphanWindow() {
        let external = task("terminal", rexSession: "", origin: .terminal)
        XCTAssertNil(SessionFacts.rexPath(external))
        XCTAssertFalse(SessionFacts.hasRex(external))
        func row(session: String = "", block: String? = nil) -> TaskRecord {
            TaskRecord(id: "row", prompt: "", title: "", provider: .claude, cwd: "/sample",
                       project: "sample", rexSession: session, rexWindow: "review", rexBlock: block,
                       state: .working, headline: "", createdAtSecs: 5, updatedAtSecs: 10)
        }
        XCTAssertNil(SessionFacts.rexPath(row()))
        XCTAssertNil(SessionFacts.rexPath(row(session: "  ", block: "\n")))
        XCTAssertEqual(SessionFacts.rexPath(row(block: "pane")), "review / pane")
        XCTAssertEqual(SessionFacts.rexPath(row(session: "sample", block: "pane")), "sample / review / pane")
        XCTAssertNil(SessionFacts.rowLocation(row(), showingProject: true))
        XCTAssertNil(SessionFacts.rowLocation(task("bare"), showingProject: true))
        XCTAssertNil(SessionFacts.rowLocation(task("opaque", rexSession: "session:opaque"), showingProject: true))
        XCTAssertEqual(SessionFacts.rowLocation(row(session: "sample"), showingProject: true), "review")
        XCTAssertEqual(SessionFacts.rowLocation(row(session: "sample"), showingProject: false), "sample / review")
        XCTAssertEqual(SessionFacts.rowLocation(row(session: "build"), showingProject: true), "build / review")
        XCTAssertEqual(SessionFacts.rowLocation(task("opaque", rexSession: "session:opaque"), showingProject: false), "acme-api")
    }

    func testRepeatedTaskIDsOnTwoHostsKeepTheirOwnSelectionAndProjection() {
        var a = task("same", state: .working)
        var b = task("same", state: .waiting)
        a.hostId = "studio"
        b.hostId = "laptop"
        let groups = VaporAppCoreBridge.shared.sessionGroups([a, b], query: "")
        XCTAssertEqual(Set(groups.working.map(\.hostIdentity)), Set(["studio:same", "laptop:same"]))
        XCTAssertEqual(SessionBrowser.resolveSelection(current: a.hostIdentity, previousOrder: [], ordered: [b, a]), a.hostIdentity)
        XCTAssertEqual(SessionBrowser.move(selection: b.hostIdentity, by: 1, in: [b, a]), a.hostIdentity)
    }

    func testListOrderIsNeedsYouThenWorkingThenReadyThenRecent() {
        let tasks = [
            task("done", state: .exited),
            task("ready", state: .idle),
            task("work", state: .working),
            task("ask", state: .working, attention: TaskAttention(kind: .question, message: "Which?", sinceSecs: 950)),
        ]
        let ordered = SessionBrowser.ordered(TaskPresentation.groups(tasks))
        XCTAssertEqual(ordered.map(\.id), ["ask", "work", "ready", "done"])
    }

    func testSearchMatchesEveryWordAcrossTitlePromptProjectAndRequest() {
        let tasks = [
            task("a", title: "fix-login-redirect", prompt: "Fix the login redirect loop", project: "web"),
            task("b", title: "migrate-store", prompt: "Move sessions to sqlite", project: "api",
                 attention: TaskAttention(kind: .permission, message: "Allow Bash: cargo test", sinceSecs: 1)),
            task("c", title: "docs", prompt: "Update the README", project: "web", headline: "Editing README.md"),
        ]
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "").map(\.id), ["a", "b", "c"])
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "  ").map(\.id), ["a", "b", "c"])
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "web").map(\.id), ["a", "c"])
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "WEB login").map(\.id), ["a"])
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "cargo").map(\.id), ["b"])
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "permission").map(\.id), ["b"])
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "readme editing").map(\.id), ["c"])
        XCTAssertEqual(SessionBrowser.filter(tasks, query: "nothing-like-this").map(\.id), [])
    }

    func testArrowKeysMoveTheSelectionAndStopAtTheEnds() {
        let ordered = [task("a"), task("b"), task("c")]
        XCTAssertEqual(SessionBrowser.move(selection: nil, by: 1, in: ordered), "a")
        XCTAssertEqual(SessionBrowser.move(selection: nil, by: -1, in: ordered), "c")
        XCTAssertEqual(SessionBrowser.move(selection: "a", by: 1, in: ordered), "b")
        XCTAssertEqual(SessionBrowser.move(selection: "c", by: 1, in: ordered), "c")
        XCTAssertEqual(SessionBrowser.move(selection: "a", by: -1, in: ordered), "a")
        XCTAssertEqual(SessionBrowser.move(selection: "gone", by: 1, in: ordered), "a")
        XCTAssertNil(SessionBrowser.move(selection: "a", by: 1, in: []))

        // The same walk over row keys, for a grid that also draws prompts with no session.
        let keys = ["dispatch-1", "a", "b"]
        XCTAssertEqual(SessionBrowser.move(selection: nil, by: 1, among: keys), "dispatch-1")
        XCTAssertEqual(SessionBrowser.move(selection: "dispatch-1", by: 2, among: keys), "b")
        XCTAssertEqual(SessionBrowser.move(selection: "b", by: -5, among: keys), "dispatch-1")
        XCTAssertNil(SessionBrowser.move(selection: "a", by: 1, among: []))
    }

    func testASelectedSessionStaysSelectedWhenItChangesSection() {
        let ordered = [task("b"), task("a"), task("c")]
        XCTAssertEqual(
            SessionBrowser.resolveSelection(current: "a", previousOrder: ["a", "b", "c"], ordered: ordered),
            "a"
        )
    }

    func testWhenTheSelectedSessionGoesTheRowInItsPlaceIsSelected() {
        let ordered = [task("a"), task("c"), task("d")]
        XCTAssertEqual(
            SessionBrowser.resolveSelection(current: "b", previousOrder: ["a", "b", "c", "d"], ordered: ordered),
            "c"
        )
        // The last row went: the new last row.
        XCTAssertEqual(
            SessionBrowser.resolveSelection(current: "d", previousOrder: ["a", "c", "d"], ordered: [task("a"), task("c")]),
            "c"
        )
        // Nothing known about the old place: the first row. Nothing listed: nothing.
        XCTAssertEqual(SessionBrowser.resolveSelection(current: nil, previousOrder: [], ordered: ordered), "a")
        XCTAssertNil(SessionBrowser.resolveSelection(current: "a", previousOrder: ["a"], ordered: []))
    }

    func testAFilterThatHidesTheSelectionSelectsTheFirstMatch() {
        // Row 6 was selected; the query leaves rows 1, 3 and 9. Return must open row 1.
        let previous = (1...9).map { "t\($0)" }
        let matches = [task("t1"), task("t3"), task("t9")]
        XCTAssertEqual(
            SessionBrowser.resolveSelection(current: "t6", previousOrder: previous, ordered: matches, queryChanged: true),
            "t1"
        )
        // A selection the query keeps stays where it is.
        XCTAssertEqual(
            SessionBrowser.resolveSelection(current: "t3", previousOrder: previous, ordered: matches, queryChanged: true),
            "t3"
        )
    }

    func testVersionGateParsesMajorMinorAndReleaseCandidates() {
        XCTAssertFalse(DaemonCapabilities.isAtLeast(nil, major: 0, minor: 5))
        XCTAssertFalse(DaemonCapabilities.isAtLeast("0.4.0", major: 0, minor: 5))
        XCTAssertFalse(DaemonCapabilities.isAtLeast("0.3.1-scenario", major: 0, minor: 5))
        XCTAssertFalse(DaemonCapabilities.isAtLeast("garbage", major: 0, minor: 5))
        XCTAssertTrue(DaemonCapabilities.isAtLeast("0.5.0", major: 0, minor: 5))
        XCTAssertTrue(DaemonCapabilities.isAtLeast("0.5.0-rc1", major: 0, minor: 5))
        XCTAssertTrue(DaemonCapabilities.isAtLeast("0.10.2", major: 0, minor: 5))
        XCTAssertTrue(DaemonCapabilities.isAtLeast("1.0.0", major: 0, minor: 5))
    }

    func testFactsLeaveOutWhatIsEmptyAndShortenTheHomeFolder() {
        let t = task("a", project: "acme-api", created: 1_000, updated: 1_000)
        let facts = SessionFacts.facts(
            task: t,
            accountLabel: "work",
            modelLabel: "Opus",
            hostName: nil,
            homeDirectory: "/home/dev",
            nowSecs: 1_000 + 125
        )
        XCTAssertEqual(facts.map(\.label), ["Project", "Folder", "Client", "Harness", "Runs in", "Started"])
        XCTAssertEqual(facts.first { $0.label == "Folder" }?.value, "~/src/acme-api")
        XCTAssertEqual(facts.first { $0.label == "Folder" }?.detail, "/home/dev/src/acme-api")
        XCTAssertEqual(facts.first { $0.label == "Client" }?.value, "Claude · Opus")
        XCTAssertEqual(facts.first { $0.label == "Runs in" }?.value, "Rex")
        XCTAssertEqual(facts.first { $0.label == "Started" }?.value, "2m ago")
    }

    func testASessionStartedByHandSaysItRunsOutsideRex() {
        let t = task("a", rexSession: "", origin: .terminal)
        XCTAssertEqual(SessionFacts.location(t), "A terminal outside Rex")
        XCTAssertEqual(SessionFacts.abbreviate(path: "/home/dev", home: "/home/dev"), "~")
        XCTAssertEqual(SessionFacts.abbreviate(path: "/home/developer/x", home: "/home/dev"), "/home/developer/x")
        XCTAssertEqual(SessionFacts.abbreviate(path: "/srv/x", home: nil), "/srv/x")
    }

    func testAccountsFoldIntoOneLine() {
        func account(_ id: String, ready: Bool, fiveHour: UInt16? = nil, reset: Bool = false) -> AccountRecord {
            AccountRecord(
                id: id,
                label: id,
                provider: .claude,
                readiness: ready ? .ready : .held(reason: "paused"),
                usage: fiveHour.map {
                    UsageSnapshot(
                        observedAtSecs: 1,
                        fiveHour: QuotaWindow(used: $0, resetsAtSecs: nil, windowSecs: 18_000),
                        weekly: nil,
                        groups: [],
                        earnedResetAvailable: reset
                    )
                }
            )
        }
        XCTAssertEqual(AccountsSummary.line(accounts: []), "No harnesses yet")
        XCTAssertTrue(AccountsSummary.wantsAttention(accounts: []))
        let all = [account("a", ready: true, fiveHour: 4_400), account("b", ready: true, fiveHour: 8_210)]
        XCTAssertEqual(AccountsSummary.line(accounts: all), "2 ready")
        XCTAssertFalse(AccountsSummary.wantsAttention(accounts: all))
        let mixed = [account("a", ready: true, fiveHour: 1_000), account("b", ready: false, fiveHour: 9_900)]
        XCTAssertEqual(AccountsSummary.line(accounts: mixed), "1 of 2 ready")
        let reset = [account("a", ready: true, fiveHour: 1_000, reset: true)]
        XCTAssertEqual(AccountsSummary.line(accounts: reset), "1 ready · reset available")
        XCTAssertEqual(AccountsSummary.line(accounts: reset, mentionsReset: false), "1 ready")
        XCTAssertTrue(AccountsSummary.wantsAttention(accounts: reset))
        XCTAssertTrue(AccountsSummary.wantsAttention(accounts: [account("a", ready: false)]))
    }
}
