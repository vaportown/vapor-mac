// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class FieldForumTests: XCTestCase {
    private let subject = FieldSubject(kind: .session, id: "s", host: "east", project: "paper")
    private let relay = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")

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

    func testFieldFitsBesideDetailOnlyInWideWindows() {
        XCTAssertFalse(FieldPanelLayout.needsCompactSheet(window: 390, height: 800))
        XCTAssertTrue(FieldPanelLayout.needsCompactSheet(window: 390, height: 360))
        XCTAssertFalse(FieldPanelLayout.needsCompactSheet(window: 620, height: 360))
        XCTAssertFalse(FieldPanelLayout.beside(window: 1179, detail: 900))
        XCTAssertTrue(FieldPanelLayout.beside(window: 1180, detail: 780))
        XCTAssertFalse(FieldPanelLayout.beside(window: 1180, detail: 680))
    }
}
