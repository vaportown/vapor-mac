// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest
@testable import VaporMacCore

final class ForumDestinationTests: XCTestCase {
    // spec[verify field.forum.discussions] spec[verify ui.action.primary]
    func testOnlyAForumWithAnAnswerEditorOffersToAnswer() throws {
        let question = ForumQuestion(id: "q", project: "paper", responder: "owner", question: "Publish?",
                                     author: "Agent", answer: nil, answeredBy: nil, keptDecisionId: nil,
                                     createdAt: 1, updatedAt: 1)
        let snapshot = ForumSnapshot(questions: [question])
        for editable in [false, true] {
            let page = VaporAppCoreBridge.shared.projectForumPage(snapshot: snapshot, canAnswer: editable)
            guard case .sectionList(let sections) = page,
                  case .statusBanner(_, _, _, let label, let action) = try XCTUnwrap(sections.flatMap(\.rows).first) else {
                return XCTFail("Expected an open question")
            }
            XCTAssertEqual(action, "forum.question.q")
            XCTAssertEqual(label, editable ? "Answer" : "View question")
        }
    }

    // spec[verify ui.empty.next-action]
    func testFilteringAnEmptyForumOffersSearchRecoveryWithoutAddingAQuestion() {
        let bridge = VaporAppCoreBridge.shared
        let snapshot = ForumSnapshot()
        guard case .statusBanner(_, let empty, _, nil, nil) = bridge.projectForumPage(snapshot: snapshot),
              case .statusBanner(_, let filtered, _, nil, nil) = bridge.projectForumPage(snapshot: snapshot, filter: "unlisted")
        else { return XCTFail("An empty Forum must not suggest an unrelated action") }
        XCTAssertNotEqual(filtered, empty)
        XCTAssertTrue(filtered.contains("unlisted"))
    }

    // spec[verify field.forum.discussions]
    func testAThreadDoesNotCollectTheProjectsQuestionsOrAnotherProjectsPosts() throws {
        let thread = ForumThread(id: "t", project: "café", title: "Build", status: "open",
                                 authorLabel: "Agent", createdAt: 1, updatedAt: 1)
        let other = ForumPost(id: "p", threadId: "t", project: "cafe\u{301}", authorLabel: "Agent",
                              bodyMd: "Elsewhere", createdAt: 1)
        let question = ForumQuestion(id: "q", project: thread.project, responder: "owner", question: "Publish?",
                                     author: "Agent", answer: nil, answeredBy: nil, keptDecisionId: nil,
                                     createdAt: 1, updatedAt: 1)
        let snapshot = ForumSnapshot(threads: [thread], posts: [other], questions: [question])
        let bridge = VaporAppCoreBridge.shared
        guard case .threadView(_, let posts, let questions, _) = bridge.projectForumPage(snapshot: snapshot, selectedThreadId: "t")
        else { return XCTFail("Missing thread") }
        XCTAssertTrue(posts.isEmpty)
        XCTAssertTrue(questions.isEmpty)

        let first = ForumPost(id: "a", threadId: "t", project: "café", authorLabel: "Agent",
                              bodyMd: "Started build", createdAt: 1)
        let last = ForumPost(id: "b", threadId: "t", project: "café", authorLabel: "Agent",
                             bodyMd: "Finished **tests**.", createdAt: 2)
        let listing = ForumSnapshot(threads: [thread], posts: [last, other, first], questions: [question])
        guard case .sectionList(let sections) = bridge.projectForumPage(snapshot: listing, filter: "started"),
              case .threadView(_, let visible, let attached, _) = try XCTUnwrap(sections.flatMap(\.rows).first)
        else { return XCTFail("A search result should include its conversation preview.") }
        XCTAssertEqual(visible, [first, last])
        XCTAssertTrue(attached.isEmpty)
        guard case .statusBanner = bridge.projectForumPage(snapshot: listing, filter: "Elsewhere")
        else { return XCTFail("A post from another project should not match.") }
    }

    // spec[verify forum.page.search]
    func testFilteredPreviewUsesOnlyTheCurrentSnapshotAndKeepsTheWholeConversation() throws {
        let thread = ForumThread(id: "t", project: "app", title: "Build", status: "open",
                                 authorLabel: "Agent", createdAt: 1, updatedAt: 1)
        func post(_ id: String, _ body: String) -> ForumPost {
            ForumPost(id: id, threadId: "t", project: "app", authorLabel: "Agent", bodyMd: body, createdAt: 1)
        }
        let first = post("a", "Build started")
        for body in ["Tests pending", "Tests complete"] {
            let last = post("b", body)
            let snapshot = ForumSnapshot(threads: [thread], posts: [last, first])
            let page = VaporAppCoreBridge.shared.projectForumPage(snapshot: snapshot, filter: "started tests")
            guard case .sectionList(let sections) = page,
                  case .threadView(_, let visible, _, _) = try XCTUnwrap(sections.flatMap(\.rows).first)
            else { return XCTFail("Expected the thread that matched both words") }
            XCTAssertEqual(visible, [first, last])
        }
    }

    func testHostIdentityUsesTheBytesSentToTheDaemon() {
        let first = ForumConnection(mode: .local(.defaultLocal), hostId: "café")
        let other = ForumConnection(mode: .local(.defaultLocal), hostId: "cafe\u{301}")
        XCTAssertNotEqual(first, other)
        XCTAssertEqual(Set([first, other]).count, 2)
    }

    func testTheReceiptFollowsTheExactThreadAndIsSilentOnThePageContainingThePost() {
        let thread = ForumThread(id: "t", project: "café", title: "Build", status: "open",
                                 authorLabel: "Owner", createdAt: 1, updatedAt: 13)
        let posts = (1...13).map { ForumPost(id: "p\($0)", threadId: "t", project: "café",
                                           authorLabel: "Owner", bodyMd: "Run", createdAt: UInt64($0)) }
        let pages = ForumSnapshot(threads: [thread], posts: posts).postPages(for: thread)
        let receipt = ForumReplyReceipt(posts[12])
        XCTAssertEqual(pages.count, 2)
        XCTAssertTrue(receipt.needsNotice(in: thread, visible: pages[0].map(\.id)))
        XCTAssertFalse(receipt.needsNotice(in: thread, visible: pages[1].map(\.id)))
        let other = ForumThread(id: "t", project: "cafe\u{301}", title: "Build", status: "open",
                                authorLabel: "Owner", createdAt: 1, updatedAt: 13)
        XCTAssertFalse(receipt.needsNotice(in: other, visible: []))
    }

    func testAReusedIdentifierCannotRedirectAReplyOrAnswer() {
        func thread(_ project: String) -> ForumThread {
            ForumThread(id: "t", project: project, title: "Next steps", status: "open", authorLabel: "Owner",
                        createdAt: 1, updatedAt: 2)
        }
        func question(_ project: String, text: String = "Publish?", answer: String? = nil) -> ForumQuestion {
            ForumQuestion(id: "q", project: project, responder: "owner", question: text, author: "Agent",
                          answer: answer, answeredBy: nil, keptDecisionId: nil, createdAt: 1, updatedAt: 2)
        }
        let snapshot = ForumSnapshot(threads: [thread("café")], questions: [question("café")])
        XCTAssertTrue(snapshot.containsThread(thread("café")))
        XCTAssertTrue(snapshot.containsOpenQuestion(question("café")))
        XCTAssertFalse(snapshot.containsThread(thread("cafe\u{301}")))
        XCTAssertFalse(snapshot.containsOpenQuestion(question("archive")))
        XCTAssertFalse(snapshot.containsOpenQuestion(question("café", text: "Remove?")))
        let answered = ForumSnapshot(questions: [question("café", answer: "Wait")])
        XCTAssertFalse(answered.containsOpenQuestion(question("café")))
        XCTAssertFalse(ForumSnapshot().containsThread(thread("café")))
    }
}
