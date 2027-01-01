// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import VaporMacCore
@testable import VaporUI
import XCTest

@MainActor final class CompanionForumDraftsTests: XCTestCase {
    private let reply = ForumDrafts.Destination(.reply, project: "docs", id: "one")
    private let answer = ForumDrafts.Destination(.answer(Data("Run?".utf8)), project: "docs", id: "one")
    private let a = "café", b = "cafe\u{301}"

    private func observe(_ drafts: CompanionForumDrafts, _ ids: [String], selected: String? = nil,
                         previous: String? = nil, restricted: Bool = false) {
        let hosts = ids.map { HostSummary(hostId: $0, name: "Mac", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0) }
        drafts.observe(PoolState(hosts: hosts, selectedHostId: selected, subscriptionRequired: restricted),
                       previousSelection: previous)
    }

    // spec[verify writing.body.exact] spec[verify compose.send.observed-revision]
    func testTheAccountReplicaKeepsItsOwnDraftsWhenMacsComeAndGo() {
        let drafts = CompanionForumDrafts()
        observe(drafts, [a])
        drafts.replica[reply].text = "    Code\n"
        drafts.replica[answer].text = "Yes"
        drafts.replica[answer].keepDecision = true
        drafts.opening.showing = true
        drafts.opening.title = "Topic"
        drafts.opening.body = "Opening post"
        for hosts in [[a, b], [], [b], [a]] {
            observe(drafts, hosts)
            XCTAssertEqual(drafts.replica[reply].text, "    Code\n")
            XCTAssertEqual(drafts.replica[answer].text, "Yes")
            XCTAssertTrue(drafts.replica[answer].keepDecision)
            XCTAssertTrue(drafts.opening.showing)
            XCTAssertEqual(drafts.opening.title, "Topic")
            XCTAssertEqual(drafts.opening.body, "Opening post")
            XCTAssertEqual(drafts.host?[reply].text, "")
        }
    }

    func testOnlyTheOriginalMacCanRestoreAReplyAndAnInterruptedAnswer() throws {
        for explicit in [false, true] {
            let drafts = CompanionForumDrafts()
            observe(drafts, [a])
            let origin = try XCTUnwrap(drafts.host)
            origin[reply].text = "Mac only"
            origin[answer].text = "First"
            let send = try XCTUnwrap(origin.begin(answer))
            origin[answer].text = "Revision"
            origin[answer].keepDecision = true
            let visit = drafts.selection.visit
            observe(drafts, [a, b])
            XCTAssertNotEqual(drafts.selection.visit, visit)
            XCTAssertNil(drafts.host)
            XCTAssertEqual(drafts.replica[reply].text, "")
            drafts.confirm(host: a)
            XCTAssertNil(drafts.host)
            observe(drafts, [a])
            observe(drafts, [a, b])
            observe(drafts, explicit ? [a, b] : [a], selected: explicit ? a : nil)
            drafts.confirm(host: b)
            XCTAssertNil(drafts.host)
            drafts.confirm(host: a)
            origin.finish(send, confirmed: false)
            XCTAssertEqual(drafts.host?[reply].text, "Mac only")
            XCTAssertEqual(drafts.host?[answer].text, "Revision")
            XCTAssertTrue(drafts.host?[answer].keepDecision == true)
            XCTAssertTrue(drafts.host?.unconfirmed.contains(answer) == true)
        }
    }

    func testAHostThatLeavesTheListCannotRecoverByReappearingWithTheSameName() throws {
        for hosts in [[b, "third"], [a, a], [], [b]] {
            let drafts = CompanionForumDrafts()
            observe(drafts, [a])
            let origin = try XCTUnwrap(drafts.host)
            origin[reply].text = "Private"
            observe(drafts, [a, b])
            observe(drafts, hosts)
            observe(drafts, [a])
            drafts.confirm(host: a)
            XCTAssertEqual(drafts.host?[reply].text, "")
        }
    }

    // spec[verify writing.body.exact] spec[verify compose.send.observed-revision]
    func testARepeatedJoinKeepsTheOriginalEditorUntilTheSelectedIDBecomesAmbiguous() throws {
        let drafts = CompanionForumDrafts()
        observe(drafts, [a])
        let original = try XCTUnwrap(drafts.host)
        original[reply].text = "Private"
        original[answer].text = "Yes"
        original[answer].keepDecision = true
        observe(drafts, [a, b])
        observe(drafts, [a]) // The automatic read has not succeeded.
        observe(drafts, [a, "third"])
        XCTAssertNil(drafts.host)
        observe(drafts, [a, "third"], selected: a)
        drafts.confirm(host: a)
        XCTAssertTrue(drafts.host === original)

        let visit = drafts.selection.visit
        observe(drafts, [a, b, b], selected: a, previous: a)
        XCTAssertEqual(drafts.selection.visit, visit)
        XCTAssertTrue(drafts.host === original)
        observe(drafts, [a, a, b], selected: a, previous: a)
        XCTAssertNotEqual(drafts.selection.visit, visit)
        XCTAssertNil(drafts.selection.remoteHost)
        XCTAssertFalse(drafts.retains(original))
        observe(drafts, [a, b], selected: a, previous: a)
        drafts.confirm(host: a)
        XCTAssertEqual(drafts.host?[reply].text, "")
        XCTAssertEqual(drafts.host?[answer].text, "")
        XCTAssertFalse(drafts.host?[answer].keepDecision == true)
    }

    // spec[verify compose.send.observed-revision]
    func testAConfirmedMacReplyStaysConfirmedIfAnotherMacJoinsDuringRefresh() throws {
        for edited in [false, true] {
            let drafts = CompanionForumDrafts()
            observe(drafts, [a])
            let origin = try XCTUnwrap(drafts.host)
            origin[reply].text = "Sent once"
            let sent = try XCTUnwrap(origin.begin(reply))
            if edited { origin[reply].text = "Next reply" }

            // The host acknowledged the submission before this read started.
            observe(drafts, [a, b])
            XCTAssertNil(drafts.host)
            origin.finish(sent, confirmed: drafts.retains(origin))
            observe(drafts, [a])
            drafts.confirm(host: a)
            XCTAssertTrue(drafts.host === origin)
            XCTAssertFalse(origin.unconfirmed.contains(reply))
            XCTAssertEqual(origin[reply].text, edited ? "Next reply" : "")
            XCTAssertEqual(origin.canSubmit(reply), edited)
            XCTAssertNil(drafts.replica.confirmedReply)
        }
    }

    // spec[verify compose.send.observed-revision]
    func testADeviceSaveAcknowledgesItsOwnRevisionAcrossAChangeOfVisit() throws {
        let drafts = CompanionForumDrafts()
        observe(drafts, [a])
        let local = drafts.replica
        local[reply].text = "First"
        let saved = try XCTUnwrap(local.begin(reply))
        observe(drafts, [a, b])
        local.finish(saved, confirmed: drafts.retains(local))
        XCTAssertEqual(drafts.replica[reply].text, "")
        XCTAssertFalse(local.unconfirmed.contains(reply))
        local[reply].text = "Second"
        let next = try XCTUnwrap(local.begin(reply))
        observe(drafts, [a])
        local[reply].text = "Third"
        local.finish(next, confirmed: drafts.retains(local))
        XCTAssertEqual(drafts.replica[reply].text, "Third")
        XCTAssertNil(local.confirmedReply)
        drafts.invalidate()
        XCTAssertFalse(drafts.retains(local))
    }

    // spec[verify compose.send.observed-revision] spec[verify ui.action.check-before-repeat]
    func testALateReplyAcknowledgementBelongsToOneUneditedSend() throws {
        let drafts = CompanionForumDrafts()
        observe(drafts, [a])
        let editor = try XCTUnwrap(drafts.host)
        let text = "  Cafe\u{301}\n"
        editor[reply].text = text
        func pending() -> (@MainActor () -> Bool)? {
            editor.pendingReply(project: "docs", thread: "one", text: text)
        }
        XCTAssertNil(pending())
        let first = try XCTUnwrap(editor.begin(reply))
        let original = try XCTUnwrap(pending())
        XCTAssertNil(editor.pendingReply(project: "elsewhere", thread: "one", text: text))
        XCTAssertNil(editor.pendingReply(project: "docs", thread: "two", text: text))
        XCTAssertNil(editor.pendingReply(project: "docs", thread: "one", text: "  Caf\u{e9}\n"))
        editor.finish(first, confirmed: false)
        let second = try XCTUnwrap(editor.begin(reply))
        XCTAssertFalse(original())
        let changed = try XCTUnwrap(pending())
        editor[reply].text = "Revised"
        editor[reply].text = text
        XCTAssertFalse(changed())
        XCTAssertNil(pending())
        editor.finish(second, confirmed: false)
        let third = try XCTUnwrap(editor.begin(reply))
        let submitted = try XCTUnwrap(pending())
        observe(drafts, [a, b])
        editor.finish(third, confirmed: drafts.retains(editor) && submitted())
        XCTAssertFalse(submitted())
        observe(drafts, [a])
        drafts.confirm(host: a)
        XCTAssertTrue(drafts.host === editor)
        XCTAssertEqual(editor[reply].text, "")
        XCTAssertFalse(editor.unconfirmed.contains(reply))
    }

    func testInvalidationRestrictionRefusalAndExplicitSwitchRetireBothSources() throws {
        for reset in 0..<4 {
            let drafts = CompanionForumDrafts()
            observe(drafts, [a])
            let origin = try XCTUnwrap(drafts.host)
            origin[reply].text = "Mac"
            drafts.replica[reply].text = "Local"
            drafts.opening.title = "Topic"
            observe(drafts, [a, b])
            switch reset {
            case 0: drafts.invalidate()
            case 1: observe(drafts, [], restricted: true)
            case 2: drafts.clear()
            default: observe(drafts, [a, b], selected: b)
            }
            observe(drafts, [a], previous: reset == 3 ? b : nil)
            drafts.confirm(host: a)
            XCTAssertEqual(drafts.host?[reply].text, "")
            XCTAssertEqual(drafts.replica[reply].text, "")
            XCTAssertEqual(drafts.opening.title, "")
        }
    }

    // spec[verify compose.send.observed-revision]
    func testPostingAnOpeningMessageAcrossAVisitCannotClearNewerTypingOrPostTwice() async throws {
        let drafts = CompanionForumDrafts()
        observe(drafts, [a])
        let opening = drafts.opening
        opening.showing = true
        opening.title = "Topic"
        opening.body = "First"
        try await opening.submit { title, body in
            XCTAssertEqual(title, "Topic")
            XCTAssertEqual(body, "First")
            observe(drafts, [a, b])
            XCTAssertTrue(drafts.opening.creating)
            try await drafts.opening.submit { _, _ in XCTFail("Duplicate post") }
            opening.body = "Later"
        }
        XCTAssertEqual(opening.body, "Later")
        XCTAssertFalse(opening.creating)
        do {
            try await opening.submit { _, _ in throw CancellationError() }
            XCTFail("The interrupted write must report failure")
        } catch is CancellationError {}
        XCTAssertEqual(opening.body, "Later")
        try await opening.submit { _, _ in observe(drafts, [a]) }
        XCTAssertFalse(drafts.opening.showing)
        XCTAssertEqual(drafts.opening.body, "")
    }
}
