// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class NeedsYouAndProjectsTests: XCTestCase {
    private func task(
        _ id: String,
        state: TaskState,
        title: String = "",
        prompt: String = "",
        project: String = "acme-api",
        headline: String = "",
        updatedAt: UInt64 = 1_000,
        attention: TaskAttention? = nil,
        origin: TaskOrigin? = nil
    ) -> TaskRecord {
        TaskRecord(
            id: id,
            prompt: prompt,
            title: title,
            provider: .claude,
            cwd: "/Users/dev/src/\(project)",
            project: project,
            rexSession: project,
            state: state,
            headline: headline,
            createdAtSecs: 900,
            updatedAtSecs: updatedAt,
            attention: attention,
            origin: origin
        )
    }

    func testProjectedLabelsKeepTheOriginalTaskForSearchAndActions() throws {
        var original = task("receipt", state: .working, project: "Client-North-Workspace")
        original.hostId = "studio"
        let identity = JSONValue.object(["id": .string("receipt"), "host_id": .string("studio")])
        func wire(_ label: String?) -> JSONValue {
            var row: [String: JSONValue] = ["task": identity]
            if let label { row["project_label"] = .string(label) }
            return .object(["sections": .array([.object(["bucket": .string("working"), "rows": .array([.object(row)])])])])
        }
        let projected = try XCTUnwrap(VaporAppCoreBridge.groups(from: wire("north"), tasks: [original]))
        XCTAssertEqual(projected.working, [original])
        XCTAssertEqual(projected.projectLabels, [original.project: "north"])
        XCTAssertEqual(SessionBrowser.filter(projected.working, query: "North-Workspace"), [original])
        let legacy = try XCTUnwrap(VaporAppCoreBridge.groups(from: wire(nil), tasks: [original]))
        XCTAssertEqual(legacy.working, [original])
        XCTAssertTrue(legacy.projectLabels.isEmpty)
        let oldSource = task("receipt", state: .working, project: "Other")
        XCTAssertNil(VaporAppCoreBridge.groups(from: wire("north"), tasks: [oldSource]))
    }

    /// Wire subset from the shared SDK's C projection of the same three projects at both widths.
    func testSplitPaneAndWideProjectLabelsFromTheSharedSDK() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "project-labels", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))
        let names = ["Client-North-Workspace", "Client-South-Workspace", "Portable-Services"]
        let rows = names.enumerated().map { index, name in
            var row = task(String(index), state: .working, project: name)
            row.hostId = "studio"
            return row
        }
        for (width, portable) in [("400", "portab…vices"), ("800", "portable-services")] {
            let groups = try XCTUnwrap(VaporAppCoreBridge.groups(from: fixture[width], tasks: rows))
            XCTAssertEqual(groups.projectLabels, [names[0]: "north", names[1]: "south", names[2]: portable])
            XCTAssertEqual(Set(groups.working.map(\.hostIdentity)), Set(rows.map(\.hostIdentity)))
        }
    }

    #if canImport(CryptoKit)
    func testArchivedProjectSiblingsExcludeOpenAndReusedRows() throws {
        var first = task("north", state: .exited, project: "Client-North-Workspace")
        first.hostId = "studio"
        var second = task("south", state: .exited, project: "Client-South-Workspace")
        second.hostId = "studio"
        var reused = first
        reused.hostId = "another-host"
        let open = task("today", state: .working, project: "Current-Workspace")
        let marks = try [first, second].map { try XCTUnwrap(CompanionArchivedSession(task: $0)) }
        let found = CompanionArchivedSession.records(for: marks, among: [open, reused, second, first])
        XCTAssertEqual(Set(found.values.map(\.project)), [first.project, second.project])
        XCTAssertEqual(found[first.hostIdentity], first)
        XCTAssertEqual(found[second.hostIdentity], second)
    }
    #endif

    func testExtremeSessionTimestampStillAllowsProjectAssignment() {
        let row = task("receipt", state: .working, project: "Studio", updatedAt: .max)
        let sighting = ProjectPalette.sightings([row]).first
        XCTAssertEqual(sighting?.lastActiveAtMs, Int64.max / 1000 * 1000)
    }

    private func connectedState(tasks: [TaskRecord] = []) -> PoolState {
        var state = PoolState()
        _ = PoolReducer.reduce(
            state: &state,
            event: .snapshot(PoolSnapshot(generatedAtSecs: 1_000, accounts: [])),
            nowSecs: 1_000
        )
        for task in tasks {
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(task), nowSecs: task.updatedAtSecs)
        }
        return state
    }

    // MARK: - Row controls

    func testWorkingSessionsStopOpenOnesCloseAndClosedOnesOfferNeither() {
        func inRex(_ state: TaskState) -> TaskRecord {
            TaskRecord(
                id: "a", prompt: "", title: "", provider: .claude, cwd: "/w", project: "w",
                rexSession: "session:1", rexBlock: "block:1", state: state, headline: "",
                createdAtSecs: 900, updatedAtSecs: 1_000
            )
        }
        XCTAssertEqual(TaskRowControl.control(for: inRex(.working)), .stop)
        XCTAssertEqual(TaskRowControl.control(for: inRex(.launching)), .stop)
        XCTAssertEqual(TaskRowControl.control(for: inRex(.idle)), .close)
        XCTAssertEqual(TaskRowControl.control(for: inRex(.waiting)), .close)
        XCTAssertNil(TaskRowControl.control(for: inRex(.exited)))
        XCTAssertNil(TaskRowControl.control(for: inRex(.failed)))
        // Without a Rex pane there is nothing to stop or close from here.
        XCTAssertNil(TaskRowControl.control(for: task("b", state: .working)))
        XCTAssertNil(TaskRowControl.control(for: task("b", state: .idle)))
    }

    func testAClickRightAfterStopTurnsIntoCloseIsIgnored() {
        let changed = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(TaskRowControl.acceptsClick(controlChangedAt: nil))
        XCTAssertFalse(TaskRowControl.acceptsClick(controlChangedAt: changed, now: changed.addingTimeInterval(0.2)))
        XCTAssertTrue(TaskRowControl.acceptsClick(controlChangedAt: changed, now: changed.addingTimeInterval(1)))
    }

    func testMissionSessionsOfferNoRowControl() {
        let mission = TaskRecord(
            id: "mission-run-1", prompt: "", title: "", provider: .claude, cwd: "/w", project: "w",
            rexSession: "session:1", rexBlock: "block:1", state: .idle, headline: "",
            createdAtSecs: 900, updatedAtSecs: 1_000
        )
        XCTAssertNil(TaskRowControl.control(for: mission))
    }

    func testFinishedSessionsAreListedAsClosed() {
        XCTAssertEqual(TaskSection.done.title, "Closed")
        XCTAssertEqual(TaskPresentation.section(for: task("a", state: .exited, headline: "Closed in Rex")), .done)
    }

    // MARK: - Wire

    func testTaskAttentionAndOriginDecodeAndStayOptionalForOlderDaemons() throws {
        let decoder = JSONDecoder()
        let legacy = """
        {"id":"t1","prompt":"p","title":"fix-ci","provider":"claude","cwd":"/w","project":"w",
         "rex_session":"w","rex_window":null,"rex_block":null,"account_id":null,"session_id":null,
         "pid":null,"state":"waiting","headline":"Limit hit: 5h","created_at_secs":1,"updated_at_secs":2}
        """
        let old = try decoder.decode(TaskRecord.self, from: Data(legacy.utf8))
        XCTAssertNil(old.attention)
        XCTAssertNil(old.origin)
        XCTAssertFalse(old.needsYou, "a daemon that gives no reason cannot raise Needs you")
        XCTAssertFalse(old.isTerminalSession)

        let current = """
        {"id":"session-s1","prompt":"","title":"acme-api","provider":"codex","cwd":"/w","project":"acme-api",
         "rex_session":"","rex_window":null,"rex_block":"blk-1","account_id":"codex:a","session_id":"s1",
         "pid":42,"state":"waiting","headline":"trust this folder","created_at_secs":1,"updated_at_secs":2,
         "attention":{"kind":"permission","message":"trust this folder","since_secs":2},"origin":"terminal"}
        """
        let new = try decoder.decode(TaskRecord.self, from: Data(current.utf8))
        XCTAssertEqual(new.attention, TaskAttention(kind: .permission, message: "trust this folder", sinceSecs: 2))
        XCTAssertTrue(new.needsYou)
        XCTAssertTrue(new.isTerminalSession)
        XCTAssertEqual(try decoder.decode(TaskRecord.self, from: JSONEncoder().encode(new)), new)

        // Kinds and origins added later decode instead of failing the whole snapshot.
        let future = current
            .replacingOccurrences(of: "\"permission\"", with: "\"biometric\"")
            .replacingOccurrences(of: "\"terminal\"", with: "\"cloud\"")
        let decoded = try decoder.decode(TaskRecord.self, from: Data(future.utf8))
        XCTAssertEqual(decoded.attention?.kind, .unknown("biometric"))
        XCTAssertEqual(decoded.attention?.kind.label, "Needs you")
        XCTAssertEqual(decoded.origin, .unknown("cloud"))

        let project = try decoder.decode(
            ProjectInfo.self,
            from: Data(#"{"name":"acme-api-fix","path":"/s/acme-api-fix","active_rex_session":false,"worktree_of":"acme-api"}"#.utf8)
        )
        XCTAssertEqual(project.worktreeOf, "acme-api")
        let plain = try decoder.decode(
            ProjectInfo.self,
            from: Data(#"{"name":"acme-api","path":"/s/acme-api","active_rex_session":true}"#.utf8)
        )
        XCTAssertNil(plain.worktreeOf)
    }

    // MARK: - Badge

    // spec[verify session.grid.scale]
    func testRemindersMatchTheSessionPresenterWithoutGroupingUnrelatedRows() {
        let working = (0..<PoolState.maxTrackedTasks).map { task("row-\($0)", state: .working) }
        let ask = TaskAttention(kind: .permission, message: "Read this file?", sinceSecs: 1_012)
        let earlier = TaskAttention(kind: .permission, message: "Read this log?", sinceSecs: 1_010)
        let first = task("first", state: .working, attention: earlier)
        let later = task("later", state: .waiting, attention: ask)
        var remote = later
        remote.hostId = "other"
        let legacy = task("legacy", state: .waiting)
        let ended = task("done", state: .exited, attention: ask)
        func compare(_ rows: [TaskRecord], projects: Bool, line: UInt = #line) {
            let source = SessionProjectionSource(rows: rows)
            let expected = VaporAppCoreBridge.shared.sessionGroups(source, query: "").needsYou
            XCTAssertEqual(source.unambiguousRequests, projects ? nil : expected, line: line)
            XCTAssertEqual(PoolState(tasks: rows, selectedHostId: "other").needsYouTasks, expected, line: line)
        }
        compare(working, projects: false)
        compare([legacy, ended], projects: false)
        compare([later, legacy, ended], projects: false)
        compare([remote, legacy, ended, first], projects: false)
        compare([first, later, remote], projects: true)
        compare([later, task("café", state: .idle, attention: ask),
                 task("cafe\u{301}", state: .waiting, attention: ask)], projects: true)
        compare([task("future", state: .unknown("future"), attention: ask)], projects: true)
        compare([task("future", state: .unknown("working"), attention: ask)], projects: true)
        compare([], projects: true)

        let states: [TaskState] = [.launching, .working, .waiting, .idle, .failed, .exited]
        let mixed = working.indices.map { index in
            let request = TaskAttention(kind: .permission, message: "Review?", sinceSecs: UInt64(working.count - index))
            var row = task("case-\(index)", state: states[index % states.count], attention: request)
            row.hostId = index.isMultiple(of: 3) ? "other" : nil
            return row
        }
        compare(mixed, projects: false)
    }

    func testBadgeCountsOnlySessionsWaitingOnAPerson() {
        let ask = TaskAttention(kind: .permission, message: "Allow Bash: cargo test", sinceSecs: 1_010)
        var state = connectedState(tasks: [
            task("a", state: .working),
            task("b", state: .waiting),  // legacy daemon: waiting with no reason
            task("c", state: .idle),
            task("d", state: .failed),
        ])
        XCTAssertEqual(state.statusBadge, .healthy)

        _ = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(task("a", state: .waiting, updatedAt: 1_010, attention: ask)),
            nowSecs: 1_010
        )
        XCTAssertEqual(state.statusBadge, .needsYou(count: 1))
        XCTAssertEqual(state.needsYouTasks.map(\.id), ["a"])

        // Answering clears it; a finished task that still carries a stale request never counts.
        _ = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(task("a", state: .working, updatedAt: 1_020)),
            nowSecs: 1_020
        )
        XCTAssertEqual(state.statusBadge, .healthy)
        _ = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(task("a", state: .exited, updatedAt: 1_030, attention: ask)),
            nowSecs: 1_030
        )
        XCTAssertEqual(state.statusBadge, .healthy)

        PoolReducer.markDisconnected(state: &state)
        XCTAssertEqual(state.statusBadge, .offline)

        XCTAssertEqual(TaskPresentation.badgeText(count: 1), "1")
        XCTAssertEqual(TaskPresentation.badgeText(count: 12), "9+")
        XCTAssertEqual(TaskPresentation.badgeDescription(.needsYou(count: 1)), "Vapor: 1 session needs you")
        XCTAssertEqual(TaskPresentation.badgeDescription(.needsYou(count: 3)), "Vapor: 3 sessions need you")
    }

    func testNeedsYouNotifiesOncePerRequestAndNeverFromASnapshot() {
        let ask = TaskAttention(kind: .question, message: "Which database\nshould I use?", sinceSecs: 1_010)
        var state = connectedState(tasks: [task("a", state: .working, title: "fix-ci")])

        let first = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(task("a", state: .waiting, title: "fix-ci", updatedAt: 1_010, attention: ask)),
            nowSecs: 1_010
        )
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].identifier, "needs_you:a")
        XCTAssertEqual(first[0].title, "Needs you · fix-ci")
        XCTAssertEqual(first[0].category, NotificationPolicy.needsYouCategory)
        XCTAssertTrue(first[0].body.hasPrefix("Question: Which database"))

        // The same request redrawn (new update time, same `since`) is the same interruption.
        let redraw = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(task("a", state: .waiting, title: "fix-ci", updatedAt: 1_012, attention: ask)),
            nowSecs: 1_012
        )
        XCTAssertTrue(redraw.isEmpty)

        // Flicker out and straight back within the cooldown stays quiet.
        _ = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(task("a", state: .working, title: "fix-ci", updatedAt: 1_013)),
            nowSecs: 1_013
        )
        let flicker = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(
                task(
                    "a", state: .waiting, title: "fix-ci", updatedAt: 1_014,
                    attention: TaskAttention(kind: .question, message: "Which database?", sinceSecs: 1_014)
                )
            ),
            nowSecs: 1_014
        )
        XCTAssertTrue(flicker.isEmpty)

        // A new request after the cooldown notifies again.
        _ = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(task("a", state: .working, title: "fix-ci", updatedAt: 1_050)),
            nowSecs: 1_050
        )
        let later = PoolReducer.reduce(
            state: &state,
            event: .taskUpdated(
                task(
                    "a", state: .waiting, title: "fix-ci", updatedAt: 1_060,
                    attention: TaskAttention(kind: .permission, message: "Allow Bash: rm -rf build", sinceSecs: 1_060)
                )
            ),
            nowSecs: 1_060
        )
        XCTAssertEqual(later.map(\.body), ["Permission: Allow Bash: rm -rf build"])

        // Before the first snapshot nothing notifies: existing requests are a baseline.
        var cold = PoolState()
        let early = PoolReducer.reduce(
            state: &cold,
            event: .taskUpdated(task("z", state: .waiting, updatedAt: 5, attention: ask)),
            nowSecs: 5
        )
        XCTAssertTrue(early.isEmpty)
    }

    // MARK: - Sections and rows

    func testTasksGroupIntoSectionsWithLongestWaitFirst() {
        let groups = TaskPresentation.groups([
            task("w1", state: .working),
            task("n2", state: .waiting, attention: TaskAttention(kind: .auth, message: "Sign in required", sinceSecs: 300)),
            task("l1", state: .launching),
            task("n1", state: .waiting, attention: TaskAttention(kind: .permission, message: "x", sinceSecs: 100)),
            task("legacy", state: .waiting),
            task("r1", state: .idle),
            task("d1", state: .exited),
            task("f1", state: .failed),
            task("u1", state: .unknown("archived")),
        ])
        XCTAssertEqual(groups.needsYou.map(\.id), ["n1", "n2"])
        XCTAssertEqual(groups.working.map(\.id), ["w1", "l1", "legacy"])
        XCTAssertEqual(groups.ready.map(\.id), ["r1"])
        XCTAssertEqual(groups.done.map(\.id), ["d1", "f1", "u1"])
        XCTAssertEqual(groups.activeCount, 6)
        XCTAssertEqual(TaskPresentation.header(for: .needsYou, count: 2), "Needs you · 2")
        XCTAssertEqual(TaskPresentation.header(for: .working, count: 1), "Working")
        XCTAssertEqual(TaskPresentation.mark(for: groups.needsYou[0]), .needsYou)
        XCTAssertEqual(TaskPresentation.mark(for: groups.done[1]), .failed)
        XCTAssertEqual(TaskPresentation.mark(for: groups.working[2]), .working)
    }

    func testTitleAndOneLineSummaryNeverRepeatOrWrap() {
        XCTAssertEqual(TaskPresentation.title(task("a", state: .working, title: "  fix-ci  ")), "fix-ci")
        XCTAssertEqual(
            TaskPresentation.title(task("a", state: .working, prompt: "\n  Fix the flaky login test\nand more")),
            "Fix the flaky login test"
        )
        XCTAssertEqual(TaskPresentation.title(task("a", state: .working, project: "acme-api")), "acme-api")
        XCTAssertEqual(
            TaskPresentation.title(task("a", state: .working, prompt: String(repeating: "x", count: 200))).count,
            80
        )

        // A terminal session is titled by its folder, so the folder is not repeated below it.
        let session = task(
            "session-s1", state: .waiting, title: "acme-api",
            attention: TaskAttention(kind: .permission, message: "trust this\n  folder", sinceSecs: 1),
            origin: .terminal
        )
        XCTAssertEqual(
            TaskPresentation.metaLine(task: session, modelLabel: "Opus"),
            "terminal · Opus · Permission: trust this folder"
        )

        let dispatched = task("t", state: .working, title: "fix-ci", headline: "Running on claude:work")
        XCTAssertEqual(
            TaskPresentation.metaLine(task: dispatched, modelLabel: nil),
            "acme-api · Running on claude:work"
        )
        XCTAssertEqual(
            TaskPresentation.metaLine(task: task("r", state: .idle, title: "fix-ci", headline: "Ready"), modelLabel: nil),
            "acme-api · Waiting for your next message"
        )
        XCTAssertEqual(
            TaskPresentation.statusText(task("d", state: .exited, headline: "Exited with status 0")),
            "Finished"
        )
        XCTAssertEqual(
            TaskPresentation.statusText(task("f", state: .failed, headline: "Exited with status 2")),
            "Exited with status 2"
        )
        XCTAssertNil(TaskPresentation.statusText(task("w", state: .working)))
    }

    // MARK: - Project picker

    private var projects: [ProjectInfo] {
        [
            ProjectInfo(name: "vapor", path: "/Users/dev/src/vapor", activeRexSession: true),
            ProjectInfo(name: "acme-api", path: "/Users/dev/src/acme-api", activeRexSession: false),
            ProjectInfo(name: "zeta-site", path: "/Users/dev/src/zeta-site", activeRexSession: false),
            ProjectInfo(
                name: "acme-api-fix-login-1203", path: "/Users/dev/src/acme-api-fix-login-1203",
                activeRexSession: false, worktreeOf: "acme-api"
            ),
            ProjectInfo(
                name: "acme-api-riff-1202", path: "/Users/dev/src/acme-api-riff-1202",
                activeRexSession: false, worktreeOf: "acme-api"
            ),
            ProjectInfo(
                name: "vapor-live", path: "/Users/dev/src/vapor-live",
                activeRexSession: true, worktreeOf: "vapor"
            ),
        ]
    }

    func testPickerFoldsWorktreesIntoTheirRepository() {
        let choices = ProjectCatalog.choices(projects: projects, homeDirectory: "/Users/dev")
        // Open Rex sessions first (a worktree in use counts), then repositories by name.
        XCTAssertEqual(choices.map(\.name), ["vapor", "vapor-live", "acme-api", "zeta-site"])
        XCTAssertEqual(choices[0].detail, "~/src/vapor")
        XCTAssertEqual(choices[0].worktreeCount, 1)
        XCTAssertEqual(choices[1].detail, "worktree of vapor")
        XCTAssertEqual(choices[2].detail, "~/src/acme-api")
        XCTAssertEqual(choices[2].worktreeCount, 2)
        XCTAssertEqual(choices[3].detail, "~/src/zeta-site")

        // Recently used projects come before the rest; a recent or selected worktree is kept.
        let recent = ProjectCatalog.choices(
            projects: projects,
            recentProjectNames: ["zeta-site", "acme-api-riff-1202"],
            selected: "acme-api-fix-login-1203",
            homeDirectory: "/Users/dev"
        )
        XCTAssertEqual(
            recent.map(\.name),
            ["vapor", "vapor-live", "zeta-site", "acme-api-riff-1202", "acme-api", "acme-api-fix-login-1203"]
        )
    }

    func testPickerSearchFindsWorktreesAndRanksBestMatchFirst() {
        let found = ProjectCatalog.choices(projects: projects, query: "acme", homeDirectory: "/Users/dev")
        XCTAssertEqual(found.map(\.name), ["acme-api", "acme-api-fix-login-1203", "acme-api-riff-1202"])

        XCTAssertEqual(
            ProjectCatalog.choices(projects: projects, query: "login").map(\.name),
            ["acme-api-fix-login-1203"]
        )
        XCTAssertEqual(ProjectCatalog.choices(projects: projects, query: "zs").map(\.name), ["zeta-site"])
        XCTAssertTrue(ProjectCatalog.choices(projects: projects, query: "nothing-like-this").isEmpty)

        XCTAssertEqual(ProjectCatalog.fuzzyScore(query: "Vapor", candidate: "vapor"), 1000)
        XCTAssertEqual(ProjectCatalog.fuzzyScore(query: "vap", candidate: "vapor"), 850)
        XCTAssertEqual(ProjectCatalog.fuzzyScore(query: "por", candidate: "vapor"), 698)
        XCTAssertEqual(ProjectCatalog.fuzzyScore(query: "vpr", candidate: "vapor"), 100)
        XCTAssertNil(ProjectCatalog.fuzzyScore(query: "xyz", candidate: "vapor"))
    }

    func testRecentProjectsAndPathAbbreviation() {
        let tasks = [
            task("a", state: .exited, project: "acme-api", updatedAt: 10),
            task("b", state: .working, project: "vapor", updatedAt: 30),
            task("c", state: .working, project: "Acme-API", updatedAt: 20),
            task("d", state: .working, project: "  ", updatedAt: 40),
        ]
        XCTAssertEqual(ProjectCatalog.recentProjectNames(tasks: tasks), ["vapor", "Acme-API"])
        XCTAssertEqual(ProjectCatalog.recentProjectNames(tasks: tasks, limit: 1), ["vapor"])

        XCTAssertEqual(ProjectCatalog.abbreviatePath("/Users/dev/src/x", homeDirectory: "/Users/dev/"), "~/src/x")
        XCTAssertEqual(ProjectCatalog.abbreviatePath("/Users/dev", homeDirectory: "/Users/dev"), "~")
        XCTAssertEqual(ProjectCatalog.abbreviatePath("/Users/developer/x", homeDirectory: "/Users/dev"), "/Users/developer/x")
        XCTAssertEqual(ProjectCatalog.abbreviatePath("/srv/x", homeDirectory: nil), "/srv/x")
    }
}
