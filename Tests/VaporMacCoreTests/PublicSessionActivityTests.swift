// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class PublicSessionActivityTests: XCTestCase {
    private typealias Sample = PublicSessionActivity.Sample

    private func task(_ label: String, phase: TaskState = .working, host: String = "studio",
                      id: String = "build", wrapper: String = "wrapper", account: String = "work",
                      provider: ProviderKind = .codex, at: UInt64 = 12, born: UInt64 = 2) -> TaskRecord {
        TaskRecord(id: id, prompt: "Hidden prompt", title: "Build", provider: provider, cwd: "", project: "vapor",
                   rexSession: "", accountId: account, sessionId: wrapper, state: phase, headline: label,
                   createdAtSecs: born, updatedAtSecs: at, hostId: host)
    }

    // spec[verify session.activity.thinking-first] spec[verify session.activity.tools-summarized]
    func testTheLiveLabelStaysFirstAndRepeatedSnapshotsDoNotCountAsCalls() {
        var tools = PublicSessionActivity()
        for label in ["Reading files", "Reading files", "Running commands", "Running commands"] {
            tools.observe(Sample(task(label), current: true))
        }
        let thinking = task("Thinking")
        let sample = Sample(thinking, current: true)
        XCTAssertEqual(SessionDisplay(thinking).activity, "Thinking")
        XCTAssertEqual(tools.recentTools(for: sample), ["Reading files", "Running commands"])
        tools.observe(sample)
        XCTAssertEqual(tools.recentTools(for: sample), ["Reading files", "Running commands"])
        for label in ["Searching", "Editing files", "Calling tools"] {
            tools.observe(Sample(task(label), current: true))
        }
        XCTAssertEqual(tools.recentTools(for: sample), ["Searching", "Editing files", "Calling tools"])
        XCTAssertEqual(tools.recentTools(for: Sample(task("Calling tools"), current: true)),
                       ["Running commands", "Searching", "Editing files"])
    }

    // spec[verify session.live.freshness] spec[verify session.activity.no-arguments]
    func testUnknownTextAndAnInterruptedOrReplacedWrapperClearPreviousTools() {
        let reading = task("Reading files")
        let thinking = Sample(task("Thinking"), current: true)
        for changed in [task("Running commands /tmp/private"), task("Thinking about a draft"),
                        task("Reading files", phase: .waiting), task("Reading files", phase: .idle),
                        task("Working"), task("Thinking", host: "elsewhere"), task("Thinking", id: "other"),
                        task("Thinking", wrapper: "other"), task("Thinking", account: "other"),
                        task("Thinking", provider: .claude), task("Thinking", at: 11), task("Thinking", born: 3)] {
            var tools = PublicSessionActivity()
            tools.observe(Sample(reading, current: true))
            let sample = Sample(changed, current: true)
            XCTAssertTrue(tools.recentTools(for: sample).isEmpty)
            tools.observe(sample)
            XCTAssertTrue(tools.recentTools(for: thinking).isEmpty)
        }
        var tools = PublicSessionActivity()
        tools.observe(Sample(reading, current: true))
        tools.observe(Sample(reading, current: false))
        XCTAssertTrue(tools.recentTools(for: thinking).isEmpty)
        XCTAssertNil(Sample(task("cat /private/example"), current: true))
    }

    // spec[verify session.timeline.one-across-harnesses]
    func testOnlyConfirmedSwitchesForTheSelectedHostAndWrapperJoinTheSession() {
        let row = task("Thinking")
        let host = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 12, projectCount: 1, activeTasks: 1)
        let accounts = [AccountRecord(id: "prev", label: "Private label", provider: .claude, hostId: "studio", readiness: .ready),
                        AccountRecord(id: "prev", label: "Other", provider: .antigravity, hostId: "other", readiness: .ready),
                        AccountRecord(id: "first", label: "Other", provider: .claude, hostId: "studio", readiness: .ready)]
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: accounts, tasks: [row], hosts: [host])
        func switches(_ current: TaskRecord = row) -> [String] {
            CompanionSessionActivity(state, hasSessionList: true).switches(for: current).map(\.label)
        }
        let last = HandoffReceipt(sessionId: "wrapper", swapEpoch: 2, fromAccount: "prev", toAccount: "work",
                                  toProvider: .codex, committedAtSecs: 11, reason: "Private reason")
        for other: String? in [nil, "other"] {
            _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(last), nowSecs: 11, hostId: other)
            XCTAssertEqual(switches(), [])
        }
        _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(last), nowSecs: 11, hostId: "studio")
        XCTAssertEqual(switches(), ["Switched from Claude to Codex"])
        let earlier = HandoffReceipt(sessionId: "wrapper", swapEpoch: 1, fromAccount: "first", toAccount: "prev",
                                     toProvider: .claude, committedAtSecs: 9)
        for receipt in [earlier, last] {
            _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(receipt), nowSecs: 12, hostId: "studio")
        }
        XCTAssertEqual(switches(), ["Switched from Claude to Codex", "Switched Claude logins"])
        XCTAssertTrue(CompanionSessionActivity(state, hasSessionList: false).switches(for: row).isEmpty)
        state.tasks.append(task("Working", id: "duplicate"))
        XCTAssertEqual(switches(), [])
        for other in [task("Thinking", account: "replaced"), task("Thinking", wrapper: "reused"),
                      task("Thinking", provider: .claude), task("Thinking", born: 12)] {
            state.tasks = [other]
            XCTAssertEqual(switches(other), [])
        }
        state.tasks = [row]
        state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
        XCTAssertEqual(switches(), [])
    }
}
