// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif
@testable import VaporMacCore

final class PairedOfflineWorkspaceTests: XCTestCase {
    #if canImport(VaporCoreBindings)
    @MainActor
    func testSelectedHostCannotReadAccountReplicaBlobs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try SurfaceReplica.open(deviceId: "test", path: directory.appendingPathComponent("db").path)
        let replica = PairedOfflineWorkspace(native: source, origin: URL(fileURLWithPath: "/"), bearer: "")
        let digest = String(repeating: "a", count: 64)
        for host in ["studio", "laptop"] {
            let result = try await replica.icon(sha256: digest, hostId: host)
            XCTAssertNil(result)
        }
        // An unconfirmed account scope must go through the native access check.
        do {
            _ = try await replica.icon(sha256: digest, hostId: nil)
            XCTFail("unconfirmed account could access replica blobs")
        } catch {}
    }
    #endif

    func testOfflineProjectionOnlyExtendsDiscussionsConfirmedBySelectedHost() {
        func thread(_ id: String) -> ForumThread {
            .init(id: id, project: "shared", title: id, status: "open", authorLabel: "owner", createdAt: 1, updatedAt: 1)
        }
        func post(_ id: String, _ thread: String) -> ForumPost {
            .init(id: id, threadId: thread, project: "shared", authorLabel: "owner", bodyMd: id, createdAt: 1)
        }
        func question(_ id: String, answer: String? = nil, decision: String? = nil) -> ForumQuestion {
            .init(id: id, project: "shared", responder: "owner", question: id, author: "owner",
                  answer: answer, answeredBy: answer.map { _ in "owner" }, keptDecisionId: decision,
                  createdAt: 1, updatedAt: answer == nil ? 1 : 2)
        }
        func decision(_ id: String) -> ForumDecision {
            .init(id: id, project: "shared", title: id, rationale: "", status: .kept, author: "owner", createdAt: 2, updatedAt: 2)
        }

        let selected = ForumSnapshot(threads: [thread("selected")], posts: [post("original", "selected")], questions: [question("q")])
        let replica = ForumSnapshot(threads: [thread("other")],
            posts: [post("original", "selected"), post("reply", "selected"), post("private", "other")],
            questions: [question("q", answer: "yes", decision: "keep"), question("other", answer: "private", decision: "secret")],
            decisions: [decision("keep"), decision("secret")])
        let view = selected.mergingPairedForum(replica)
        XCTAssertEqual(view.threads.map(\.id), ["selected"])
        XCTAssertEqual(view.posts.map(\.id), ["original", "reply"])
        XCTAssertEqual(view.questions.map(\.answer), ["yes"])
        XCTAssertEqual(view.decisions.map(\.id), ["keep"])
        XCTAssertEqual(view.mergingPairedForum(replica), view)
    }
}
