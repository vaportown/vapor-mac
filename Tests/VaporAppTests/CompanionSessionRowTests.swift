// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import VaporMacCore
@testable import VaporApp
@testable import VaporUI
import XCTest

@MainActor
final class CompanionSessionRowTests: XCTestCase {
    @Observable fileprivate final class Clock {
        var value: UInt64 = 10
        @ObservationIgnored var reads = 0

        func read() -> UInt64 {
            reads += 1
            return value
        }
    }

    private func task(_ state: TaskState, _ headline: String = "", attention: TaskAttention? = nil) -> TaskRecord {
        TaskRecord(id: "fixture", prompt: "Review the release", title: "Check the release",
                   provider: .codex, cwd: "", project: "fixture", rexSession: "",
                   state: state, headline: headline, createdAtSecs: 1, updatedAtSecs: 2, attention: attention)
    }

    // spec[verify markdown.rich.shared] spec[verify session.grid.activity]
    func testCompanionRowFormatsOnlyTheQuestionWhenTheRequestChanges() throws {
        let message = "## Checks\n\n- Run **tests** and `lint`?"
        func row(_ kind: AttentionKind) -> some View {
            let record = task(.waiting, attention: .init(kind: kind, message: message, sinceSecs: 2))
            let display = SessionDisplay(record)
            return VStack {
                VaporTaskRowContent(task: record, nowSecs: 3)
                display.rowText(display.status ?? "", task: record)
            }.environment(\.accessibilityEnabled, true)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: row(.question))
        host.sizingOptions = []
        host.frame = window.contentLayoutRect
        window.contentView = host
        defer { window.contentView = nil }
        _ = try SnapshotRenderer.element(in: host, text: "Checks • Run tests and lint?")
        _ = try SnapshotRenderer.element(in: host, text: "Question: Checks • Run tests and lint?")
        host.rootView = row(.permission)
        let literal = TaskPresentation.oneLine(message)
        _ = try SnapshotRenderer.element(in: host, text: literal)
        _ = try SnapshotRenderer.element(in: host, text: "Permission: " + literal)
    }

    // spec[verify session.grid.activity]
    func testAPausedHostCannotLeaveAnOldRequestOrActivityInTheList() {
        for record in [
            task(.working, "Editing files"),
            task(.waiting, attention: .init(kind: .question, message: "Continue?", sinceSecs: 4)),
            task(.waiting, attention: .init(kind: .permission, message: "Allow?", sinceSecs: 4)),
        ] {
            let display = SessionDisplay(record)
            let live = VaporTaskRowContent(task: record, clock: { 5 })
            let paused = VaporTaskRowContent(task: record, clock: { 5 }, activityIsCurrent: false)
            XCTAssertNotNil(live.callout(for: display))
            XCTAssertNil(paused.callout(for: display))
        }
    }

    // spec[verify session.grid.activity]
    func testOnlyTheSessionTimestampReadsTheClock() {
        let clock = Clock()
        let row = VaporTaskRowContent(task: task(.working, "Reading files"), clock: { clock.read() })
        XCTAssertEqual(clock.reads, 0, "Building the session list must not observe the one-second tick")
        _ = row.body
        XCTAssertEqual(clock.reads, 0, "The title and activity do not depend on elapsed time")

        let host = NSHostingView(rootView: row.frame(width: 360))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.frame.height, 0)
        let first = clock.reads
        XCTAssertGreaterThan(first, 0, "The timestamp reads the shared clock when displayed")
        clock.value = 70
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(clock.reads, first)
        XCTAssertEqual(row.nowSecs, 70)
    }

    // spec[verify session.live.freshness]
    func testRowsDropOldActivityWhenOnlyTheStateChanges() throws {
        func row(_ state: TaskState, _ headline: String) -> (label: String, body: String, color: Color)? {
            let record = task(state, headline)
            return VaporTaskRowContent(task: record, nowSecs: 3).callout(for: SessionDisplay(record))
        }

        // Each fixture keeps the same session, headline and update time as the state changes.
        for label in ["Thinking", "Reading files", "Editing files", "Running commands", "Searching",
                      "Calling tools", "Working", "Waiting for client status"] {
            XCTAssertEqual(row(.working, label)?.label, label)
            let wait = try XCTUnwrap(row(.waiting, label))
            XCTAssertEqual(wait.label, "Waiting for client status")
            XCTAssertTrue(wait.body.isEmpty)
            let failure = try XCTUnwrap(row(.failed, label))
            XCTAssertEqual(failure.label, "Session failed")
            XCTAssertTrue(failure.body.isEmpty)
            XCTAssertNil(row(.launching, label))
        }

        for state: TaskState in [.waiting, .failed, .launching] {
            let result = "Reading files finished."
            XCTAssertEqual(row(state, result)?.body, result)
        }
        XCTAssertEqual(row(.waiting, "")?.body, task(.waiting).prompt)
        XCTAssertEqual(row(.failed, "")?.body, task(.failed).prompt)
    }

    // spec[verify session.grid.activity] spec[verify session.summary.older-daemon]
    func testRowKeepsActivityAndFailurePriorityWhenTheHostHasNoSummary() {
        func projection(_ state: TaskState, _ headline: String = "", landing: Bool = false)
            -> (label: String, body: String, color: Color)? {
            var record = task(state, headline)
            if landing {
                record.facets[TaskLanding.facetKey] = .object(["pr": .int(42), "phase": .string("merged")])
            }
            let row = VaporTaskRowContent(task: record, nowSecs: 240)
            XCTAssertEqual(row.nowSecs, 240)
            return row.callout(for: SessionDisplay(record))
        }
        let working = projection(.working, "Reading files")
        XCTAssertEqual(working?.label, "Reading files")
        XCTAssertEqual(working?.body, "")
        let landed = projection(.working, "Reading files", landing: true)
        XCTAssertEqual(landed?.label, "Pull request")
        XCTAssertEqual(landed?.body, "Merged #42")
        let waiting = projection(.waiting, "  Check the changes  ", landing: true)
        XCTAssertEqual(waiting?.label, "Waiting for input")
        XCTAssertEqual(waiting?.body, "Check the changes")
        let failed = projection(.failed, landing: true)
        XCTAssertEqual(failed?.label, "Session failed")
        XCTAssertEqual(failed?.body, task(.failed).prompt)
        XCTAssertNil(projection(.launching))
        XCTAssertNil(projection(.idle))
    }

    // spec[verify session.grid.activity] spec[verify session.summary.older-daemon]
    func testOnlyAnActiveQuestionOutranksTheLatestHeadline() throws {
        let question = TaskAttention(kind: .question, message: "Which branch?", sinceSecs: 2)
        for headline in ["", "Reading files"] {
            let asking = task(.waiting, headline, attention: question)
            let row = VaporTaskRowContent(task: asking, nowSecs: 3)
            let display = SessionDisplay(asking)
            let callout = try XCTUnwrap(row.callout(for: display))
            XCTAssertEqual(callout.label, question.kind.label)
            XCTAssertEqual(callout.body, question.message)
            XCTAssertEqual(display.status, "Question: Which branch?")
        }
        let resumed = task(.working, question.message)
        let row = VaporTaskRowContent(task: resumed, nowSecs: 4)
        let working = try XCTUnwrap(row.callout(for: SessionDisplay(resumed)))
        XCTAssertEqual(working.label, "Working")
        XCTAssertEqual(working.body, "")

        let permission = task(.working, "Searching", attention: .init(kind: .permission, message: "Run tests?", sinceSecs: 4))
        let approval = VaporTaskRowContent(task: permission, nowSecs: 5)
        let display = SessionDisplay(permission)
        XCTAssertNil(display.activity)
        XCTAssertEqual(approval.callout(for: display)?.label, "Permission")
        XCTAssertEqual(approval.callout(for: display)?.body, "Run tests?")

        var failed = task(.failed, "Couldn’t start the session", attention: question)
        failed.facets[TaskLanding.facetKey] = .object(["pr": .int(42), "phase": .string("merged")])
        let failure = VaporTaskRowContent(task: failed, nowSecs: 5)
        XCTAssertEqual(failure.callout(for: SessionDisplay(failed))?.body, failed.headline)
        XCTAssertEqual(SessionDisplay(failed).status, failed.headline)
    }
}
