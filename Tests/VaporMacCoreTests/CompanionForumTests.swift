// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class CompanionForumTests: XCTestCase {
    func testReadsAndWritesStayOnTheChosenOrOnlyMacEvenAfterAVisitBack() {
        func host(_ id: String) -> HostSummary {
            .init(hostId: id, name: "Mac", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
        }
        var state = PoolState()
        var selection = CompanionForumSelection()
        let first = host("café"), second = host("cafe\u{301}")
        state.hosts = [first]
        selection.observe(state)
        XCTAssertTrue(SessionIdentity.same(selection.remoteHost, first.hostId))
        let old = selection.scope(mode: .local(.defaultLocal))
        state.hosts = [second]
        selection.observe(state)
        state.hosts = [first]
        selection.observe(state)
        XCTAssertNotEqual(selection.scope(mode: .local(.defaultLocal)), old)
        state.hosts = [first, second]
        selection.observe(state)
        XCTAssertNil(selection.remoteHost)
        state.selectedHostId = second.hostId
        selection.observe(state)
        XCTAssertTrue(SessionIdentity.same(selection.remoteHost, second.hostId))
        let chosen = selection.scope(mode: .local(.defaultLocal))
        state.hosts.reverse()
        selection.observe(state)
        XCTAssertEqual(selection.scope(mode: .local(.defaultLocal)), chosen)
        state.hosts = [first]
        selection.observe(state)
        XCTAssertNil(selection.remoteHost)
        state.hosts = [second]
        state.subscriptionRequired = true
        selection.observe(state)
        XCTAssertNil(selection.remoteHost)
        state.subscriptionRequired = false
        selection.observe(state)
        XCTAssertNotEqual(selection.scope(mode: .local(.defaultLocal)), chosen)
        state.hosts = [host(" B ")]
        state.selectedHostId = " B "
        selection.observe(state)
        XCTAssertNil(selection.remoteHost)
    }

    #if os(macOS) || os(iOS)
    // spec[verify forum.compat.v1-routes]
    @MainActor
    func testTheSelectedMacGetsTheProjectAndOnlyMatchingReceiptsCount() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PhoneForumWire.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://mock.invalid")!, token: "fixture"),
                                 session: session, useNativeTransport: false)
        let thread = ForumThread(id: "t", project: "c++&café", title: "Plan", status: "open",
                                 authorLabel: "Owner", createdAt: 1, updatedAt: 2)
        let question = ForumQuestion(id: "q", project: thread.project, responder: "owner", question: "Run?", author: "Agent",
                                     answer: nil, answeredBy: nil, keptDecisionId: nil, createdAt: 1, updatedAt: 1)
        let reply = CompanionForumWrite.reply(thread, "Run")
        let answer = CompanionForumWrite.answer(question, ForumAnswerRequest(answer: "Yes"))
        let confirmed = try await reply.send(using: client, host: "A")
        XCTAssertTrue(confirmed?.needsNotice(in: thread, visible: []) == true)
        XCTAssertFalse(confirmed?.needsNotice(in: thread, visible: ["p"]) == true)
        _ = try await answer.send(using: client, host: "A")
        for operation in [reply, answer] {
            for host in ["wrong-project", "wrong-record"] {
                do {
                    _ = try await operation.send(using: client, host: host)
                    XCTFail("An unrelated receipt must leave the draft intact")
                } catch VaporClientError.invalidResponse {}
            }
        }
    }
    #endif

    func testSelectedMacRejectsOtherProjectRepliesAndChangedQuestionsFromTheReplica() {
        let thread = ForumThread(id: "t", project: "café", title: "Plan", status: "open",
                                 authorLabel: "Agent", createdAt: 1, updatedAt: 1)
        func post(_ id: String, _ project: String) -> ForumPost {
            .init(id: id, threadId: "t", project: project, authorLabel: "Owner", bodyMd: "Reply", createdAt: 2)
        }
        func question(_ id: String, _ project: String, text: String = "Run?", answered: Bool = false) -> ForumQuestion {
            .init(id: id, project: project, responder: "owner", question: text, author: "Agent",
                  answer: answered ? "Yes" : nil, answeredBy: nil, keptDecisionId: answered ? "kept" : nil,
                  createdAt: 1, updatedAt: answered ? 2 : 1)
        }
        let original = ForumSnapshot(threads: [thread], questions: [question("q", "café"), question("x", "café")])
        let local = ForumSnapshot(posts: [post("p", "café"), post("other", "elsewhere"), post("alias", "cafe\u{301}")],
            questions: [question("q", "cafe\u{301}", answered: true), question("x", "café", text: "Delete?", answered: true)],
            decisions: [.init(id: "kept", project: "elsewhere", title: "Private", rationale: "", status: .kept,
                              author: "Owner", createdAt: 2, updatedAt: 2)])
        let merged = original.mergingPairedForum(local)
        XCTAssertEqual(merged.posts.map(\.id), ["p"])
        XCTAssertEqual(merged.questions, original.questions)
        XCTAssertTrue(merged.decisions.isEmpty)
        let answered = original.mergingPairedForum(.init(questions: [question("q", "café", answered: true)],
                                                          decisions: local.decisions))
        XCTAssertEqual(answered.questions.first?.answer, "Yes")
        XCTAssertTrue(answered.decisions.isEmpty)
    }
}

#if os(macOS) || os(iOS)
private final class PhoneForumWire: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "POST",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let host = items.first(where: { $0.name == "host_id" })?.value else {
            XCTFail("Missing Forum host")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        XCTAssertTrue(["A", "wrong-project", "wrong-record"].contains(host))
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(url.absoluteString.contains("project=c%2B%2B%26caf%C3%A9"))
        let project = host == "wrong-project" ? "c++&cafe\u{301}" : "c++&café"
        let reply: [String: Any]
        if url.path.hasSuffix("/v1/forum/posts") {
            reply = ["project": project, "thread_id": host == "wrong-record" ? "other" : "t", "id": "p",
                     "author": "owner", "body": "Redacted", "created_at_secs": 3]
        } else {
            XCTAssertTrue(url.path.hasSuffix("/v1/forum/questions/q/answer"))
            reply = ["project": project, "id": "q", "question": host == "wrong-record" ? "Delete?" : "Run?",
                     "audience": "owner", "author": "Agent", "answer": "Yes", "created_at_secs": 1, "updated_at_secs": 3]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
