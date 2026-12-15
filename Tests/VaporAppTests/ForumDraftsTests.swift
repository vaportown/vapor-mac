// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporUI

@MainActor final class ForumDraftsTests: XCTestCase {
    private let reply = ForumDrafts.Destination(.reply, project: "docs", id: "one")
    private let answer = ForumDrafts.Destination(.answer(Data("Publish?".utf8)), project: "docs", id: "one")

    func testReturningToAThreadRestoresOnlyThatThreadsReply() throws {
        let drafts = ForumDrafts()
        let other = ForumDrafts.Destination(.reply, project: "docs", id: "two")
        drafts[reply].text = "Reply to one"
        XCTAssertFalse(drafts.canSubmit(other))
        XCTAssertNil(drafts.begin(other))
        drafts[other].text = "Reply to two"
        let send = try XCTUnwrap(drafts.begin(other))
        XCTAssertEqual(send.body.text, "Reply to two")
        XCTAssertFalse(drafts.canSubmit(reply))
        XCTAssertNil(drafts.begin(reply))
        drafts.finish(send, confirmed: true)
        XCTAssertEqual(drafts[other].text, "")
        XCTAssertEqual(drafts.confirmedReply, other)
        drafts[other].text = "A follow-up"
        XCTAssertNil(drafts.confirmedReply)
        XCTAssertEqual(drafts[reply].text, "Reply to one")
        XCTAssertTrue(drafts.canSubmit(reply))
    }

    // spec[verify compose.send.observed-revision]
    func testAConfirmationDoesNotDescribeANewerDraft() throws {
        let drafts = ForumDrafts()
        for text in ["Second", "First"] {
            drafts[reply].text = "First"
            let send = try XCTUnwrap(drafts.begin(reply))
            drafts[reply].text = ""
            drafts[reply].text = text
            drafts.finish(send, confirmed: true)
            XCTAssertNil(drafts.confirmedReply)
            XCTAssertEqual(drafts[reply].text, text)
            XCTAssertTrue(drafts.canSubmit(reply))
        }
    }

    func testQuestionAndProjectHaveIndependentDraftsEvenWithTheSameIdentifier() {
        let drafts = ForumDrafts()
        drafts[answer].text = "Answer"
        drafts[answer].keepDecision = true
        XCTAssertTrue(drafts[reply].text.isEmpty)
        XCTAssertFalse(drafts[reply].keepDecision)
        XCTAssertTrue(drafts[.init(.answer(Data("Publish?".utf8)), project: "build", id: "one")].text.isEmpty)
        let revised = ForumDrafts.Destination(.answer(Data("Remove?".utf8)), project: "docs", id: "one")
        XCTAssertTrue(drafts[revised].text.isEmpty)
        XCTAssertFalse(drafts[revised].keepDecision)
        XCTAssertFalse(drafts.canSubmit(revised))
        XCTAssertTrue(drafts[answer].keepDecision)
        drafts[.init(.reply, project: "café", id: "one")].text = "Review"
        XCTAssertTrue(drafts[.init(.reply, project: "cafe\u{301}", id: "one")].text.isEmpty)
    }

    // spec[verify compose.send.observed-revision]
    func testAnswerCapturesTheDecisionAndKeepsEditsWhileAwaitingConfirmation() throws {
        let drafts = ForumDrafts()
        drafts[answer].text = "First"
        drafts[answer].keepDecision = true
        let first = try XCTUnwrap(drafts.begin(answer))
        drafts[answer].text = "Second"
        drafts[answer].keepDecision = false
        XCTAssertEqual(first.body.text, "First")
        XCTAssertTrue(first.body.keepDecision)
        drafts.finish(first, confirmed: true)
        XCTAssertEqual(drafts[answer].text, "Second")
        XCTAssertFalse(drafts[answer].keepDecision)
        let second = try XCTUnwrap(drafts.begin(answer))
        drafts[answer].text = ""
        drafts[answer].text = "Second"
        drafts.finish(second, confirmed: true)
        XCTAssertEqual(drafts[answer].text, "Second")
    }

    // spec[verify writing.body.exact] spec[verify compose.send.observed-revision]
    func testUnconfirmedPostPreservesMarkdownAndAnOldCallbackCannotClearARetry() throws {
        let source = "    quoted code\n"
        let drafts = ForumDrafts()
        drafts[reply].text = " \n "
        XCTAssertNil(drafts.begin(reply))
        drafts[reply].text = source
        let send = try XCTUnwrap(drafts.begin(reply))
        XCTAssertEqual(send.body.text, source)
        drafts.finish(send, confirmed: false)
        XCTAssertNil(drafts.confirmedReply)
        XCTAssertTrue(drafts.unconfirmed.contains(reply))
        XCTAssertEqual(drafts[reply].text, source)
        let retry = try XCTUnwrap(drafts.begin(reply))
        drafts.finish(send, confirmed: true)
        XCTAssertFalse(drafts.canSubmit(reply))
        XCTAssertEqual(drafts[reply].text, source)
        drafts.finish(retry, confirmed: true)
        XCTAssertFalse(drafts.unconfirmed.contains(reply))
        XCTAssertTrue(drafts[reply].text.isEmpty)
    }
}
