// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class FieldForumTests: XCTestCase {
    private let subject = FieldSubject(kind: .session, id: "s", host: "east", project: "paper")
    private let relay = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")

    // spec[verify field.forum.discussions]
    func testFieldRequiresTheExactHostProjectAndThread() throws {
        let original = "caf\u{e9}"
        let other = "cafe\u{301}"
        let record = FieldSubject(kind: .session, id: original, host: original, project: original)
        let variants = [record, .init(kind: .session, id: other, host: original, project: original),
                        .init(kind: .session, id: original, host: other, project: original),
                        .init(kind: .session, id: original, host: original, project: other)]
        XCTAssertEqual(Set(variants).count, 4)
        func entry(_ host: String, _ project: String) -> ProjectInfo {
            .init(name: project, path: "/fixture", activeRexSession: false, hostId: host)
        }
        XCTAssertTrue(record.permits(relay, projects: [entry(original, original)]))
        XCTAssertFalse(record.permits(relay, projects: [entry(other, original)]))
        XCTAssertFalse(record.permits(relay, projects: [entry(original, other)]))
        let thread = ForumThread(id: original, project: original, title: "Local", status: "open",
                                 authorLabel: "person", createdAt: 1, updatedAt: 2)
        let orphan = ForumPost(id: "p", threadId: other, project: original, authorLabel: "person", bodyMd: "Draft", createdAt: 1)
        let page = try XCTUnwrap(record.projectPage(.init(threads: [thread], posts: [orphan])))
        XCTAssertTrue(page.posts.isEmpty)
        let otherRecord = variants[3]
        XCTAssertNil(otherRecord.projectPage(.init(threads: [thread])))
        XCTAssertNil(otherRecord.projectPage(.init(posts: [orphan])))
        XCTAssertNil(record.projectPage(.init(tasks: [.init(id: "a", project: other, title: "Task", status: "open", assignee: nil, fence: 1)])))
        XCTAssertNil(record.projectPage(.init(questions: [
            .init(id: "q", project: other, responder: "owner", question: "Run?", author: "person",
                  answer: nil, answeredBy: nil, keptDecisionId: nil, createdAt: 1, updatedAt: 1)
        ])))
        XCTAssertNil(record.projectPage(.init(decisions: [
            .init(id: "d", project: other, title: "Use it", rationale: "Fits", status: .kept, author: "person", createdAt: 1, updatedAt: 1)
        ])))
    }

    #if canImport(CryptoKit)
    func testPassageCannotReuseApprovalForAnotherHostOrProject() throws {
        let original = "caf\u{e9}"
        let other = "cafe\u{301}"
        let record = FieldSubject(kind: .mission, id: "m", host: original, project: original)
        func post(_ project: String) -> ForumPost {
            .init(id: "p", threadId: "t", project: project, authorLabel: "person", bodyMd: "Draft", createdAt: 1)
        }
        let source = try XCTUnwrap(FieldQuoteSource(post: post(original), subject: record))
        let revision = String(repeating: "e", count: 32)
        let selected = NSRange(location: 0, length: 5)
        func capture(_ subject: FieldSubject) -> FieldQuoteSelection? {
            .make(post: post(subject.project), subject: subject, range: selected, comment: "",
                  requestId: UUID(), source: source, revision: revision)
        }
        let saved = SavedForumQuote(selection: try XCTUnwrap(capture(record)), text: "Draft")
        XCTAssertEqual(saved.selectedRange(post: post(original), subject: record, revision: revision), selected)
        for target in [FieldSubject(kind: .mission, id: "m", host: other, project: original),
                       FieldSubject(kind: .mission, id: "m", host: original, project: other)] {
            XCTAssertNil(capture(target))
            XCTAssertNil(saved.selectedRange(post: post(target.project), subject: target, revision: revision))
        }
    }
    #endif

    #if os(macOS)
    private final class DifferentHost: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url, url.path == "/v1/hosts" else {
                XCTFail("Requested the Forum after the local host changed")
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let row = HostSummary(hostId: "cafe\u{301}", name: "Desk", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
            do {
                let data = try JSONEncoder().encode([row])
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
        override func stopLoading() {}
    }

    @MainActor
    func testLocalFieldStopsBeforeSnapshotIfHostSpellingChanges() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DifferentHost.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let source = FieldSubject(kind: .session, id: "s", host: "caf\u{e9}", project: "app")
        let project = ProjectInfo(name: "app", path: "/fixture", activeRexSession: false, hostId: nil)
        XCTAssertTrue(source.permits(client.mode, projects: [project]))
        do {
            _ = try await source.read(using: client, projects: [project])
            XCTFail("Accepted a different host")
        } catch VaporClientError.invalidResponse {}
    }
    #endif

    func testProjectAndHostBindEveryRead() throws {
        func catalog(_ host: String?) -> ProjectInfo {
            ProjectInfo(name: "paper", path: "/fixture/paper", activeRexSession: false, hostId: host)
        }
        XCTAssertTrue(subject.permits(relay, projects: [catalog("east"), catalog("west")]))
        XCTAssertFalse(subject.permits(relay, projects: [catalog("west"), catalog(nil)]))
        XCTAssertFalse(subject.permits(relay, projects: [catalog("east"), catalog("east")]))
        XCTAssertFalse(FieldSubject(kind: .mission, id: "m", host: nil, project: "paper").permits(relay, projects: [catalog(nil)]))
        XCTAssertFalse(FieldSubject(kind: .session, id: "s", host: "east", project: " ").permits(relay, projects: []))
        let wildcard = FieldSubject(kind: .session, id: "s", host: "east", project: "*")
        XCTAssertFalse(wildcard.permits(relay, projects: [.init(name: "*", path: "/fixture", activeRexSession: false, hostId: "east")]))
        XCTAssertNotEqual(subject, FieldSubject(kind: .mission, id: "s", host: "east", project: "paper"))
    }

    func testOnlyScopedJoinedRowsCanBeDrawn() throws {
        let same = ForumThread(id: "thread", project: "paper", title: "Local thread", status: "open",
                               authorLabel: "person", createdAt: 1, updatedAt: 1)
        func post(_ thread: String, _ project: String) -> ForumPost {
            .init(id: "post", threadId: thread, project: project, authorLabel: "person", bodyMd: "Synthetic", createdAt: 1)
        }
        XCTAssertNotNil(subject.projectPage(.init()))
        XCTAssertNotNil(subject.projectPage(.init(threads: [same], posts: [post("thread", "paper")])))
        XCTAssertNil(subject.projectPage(.init(threads: [same], posts: [post("thread", "another")])))
        let partial = subject.projectPage(.init(threads: [same], posts: [post("missing", "paper")]))
        XCTAssertEqual(partial?.threads, [same])
        XCTAssertEqual(partial?.posts, [])
        XCTAssertNil(subject.projectPage(.init(threads: [same, same])))
    }

    // spec[verify field.panel.height]
    func testForumHeightProtectsTheConversationWhileResizing() {
        XCTAssertEqual(FieldPanelLayout.height(available: 800), 320)
        XCTAssertEqual(FieldPanelLayout.height(available: 800, preferred: 460), 460)
        XCTAssertEqual(FieldPanelLayout.height(available: 800, preferred: -10), 140)
        XCTAssertEqual(FieldPanelLayout.height(available: 800, preferred: 800), 560)
        XCTAssertEqual(FieldPanelLayout.height(available: 380, preferred: 460), 140)
        XCTAssertEqual(FieldPanelLayout.height(available: 120), 0)
    }
}
