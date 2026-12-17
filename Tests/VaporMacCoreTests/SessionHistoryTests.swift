// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SessionHistoryTests: XCTestCase, @unchecked Sendable {
    // spec[verify session.title.automatic]
    func testHistoryDropsManualTitlesFromOlderHostsAndKeepsAutomaticOnes() throws {
        let raw = Data(#"""
        {"tasks":[
          {"id":"a","updated_at_secs":3,"title":"Manual label","title_pinned":true,"project":"paint","prompt":"Fix the swatch"},
          {"id":"b","updated_at_secs":2,"title":"Palette preview","title_pinned":false,"project":"paint","prompt":"Compare"},
          {"id":"c","updated_at_secs":1,"title":"Session on another computer","project":"","prompt":""}
        ]}
        """#.utf8)
        let page = try JSONDecoder().decode(SessionHistoryPage.self, from: raw)
        XCTAssertEqual(page.tasks.map(\.title), ["", "Palette preview", "Session on another computer"])
        let encoded = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        XCTAssertFalse(encoded.contains("Manual label"))
        XCTAssertFalse(encoded.contains("title_pinned"))
        XCTAssertEqual(page.tasks.first?.prompt, "Fix the swatch")
        XCTAssertEqual(page.tasks.map(\.displayTitle), ["Fix the swatch", "Palette preview", "Session on another computer"])
        let wrongType = String(decoding: raw, as: UTF8.self).replacingOccurrences(of: "true", with: "1")
        XCTAssertThrowsError(try JSONDecoder().decode(SessionHistoryPage.self, from: Data(wrongType.utf8)))
    }

    func testMissingSessionFieldsNeverNameTheReceivingFolder() {
        func name(_ path: String) -> String {
            TaskPresentation.title(TaskRecord(
                id: "a", prompt: "", title: "", provider: .codex, cwd: path, project: "",
                rexSession: "", state: .idle, headline: "", createdAtSecs: 1, updatedAtSecs: 2))
        }
        XCTAssertEqual(name(""), "Untitled session")
        XCTAssertEqual(name("   "), "Untitled session")
        XCTAssertEqual(name("/work/paint/"), "paint")
    }

    func testArchiveRequestPinsTheHostAndKeepsTheCursorExact() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture"))
        let cursor = SessionHistoryCursor(updatedAtSecs: "9223372036854775807", id: "session a&b+1")
        let request = try client.buildSessionHistoryRequest(hostId: "studio", query: "prompt / build", before: cursor)
        let url = try XCTUnwrap(request.url)
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        XCTAssertTrue(url.path.hasSuffix("/history/tasks"))
        let fields = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value) })
        XCTAssertEqual(fields["host_id"], "studio")
        XCTAssertEqual(fields["before_id"], "session a&b+1")
        XCTAssertEqual(fields["before_updated_at"], "9223372036854775807")
        XCTAssertThrowsError(try client.buildSessionHistoryRequest(hostId: nil, query: "", before: nil))
        XCTAssertThrowsError(try client.buildSessionHistoryRequest(hostId: "studio", query: String(repeating: "界", count: 86), before: nil))
        XCTAssertTrue(SessionHistoryCursor(updatedAtSecs: cursor.updatedAtSecs, id: "earlier").precedes(cursor))
        XCTAssertFalse(cursor.precedes(cursor))
        XCTAssertFalse(SessionHistoryCursor(updatedAtSecs: "+1", id: "old").isValid)
    }

    func testAccountSwitchDiscardsOversizedDraftAndLateHistoricalResult() throws {
        var browser = SessionHistoryBrowser(hostID: "old")
        let oldRevision = browser.revision
        let raw = Data(#"{"tasks":[{"id":"private","updated_at_secs":99,"title":"Old","project":"one","prompt":"earlier"}],"next_cursor":null}"#.utf8)
        let earlier = try JSONDecoder().decode(SessionHistoryPage.self, from: raw)
        XCTAssertEqual(earlier.previewIds, [])
        browser.complete(.success(earlier), revision: oldRevision)
        browser.displayed = earlier.tasks.first
        browser.cursors = [SessionHistoryCursor(updatedAtSecs: "99", id: "private")]
        browser.query = String(repeating: "界", count: 200)
        browser.selectHost("new")
        browser.complete(.success(earlier), revision: oldRevision)
        browser.complete(.failure(URLError(.cancelled)), revision: oldRevision)
        XCTAssertNil(browser.page)
        XCTAssertNil(browser.displayed)
        XCTAssertNil(browser.error)
        XCTAssertEqual(browser.query, "")
        XCTAssertTrue(browser.cursors.isEmpty)
        XCTAssertEqual(browser.hostID, "new")
    }

    func testStaleReleaseCannotDropDifferentOwnerOfSameHostToken() {
        let lease = Lease(token: 9, sessionId: "current", hostId: "studio", accountId: "work", provider: .codex,
                          tier: .frontier, acquiredAtSecs: 11, expiresAtSecs: 99)
        var state = PoolState(leases: [lease])
        _ = PoolReducer.reduce(state: &state, event: .leaseReleased(token: 9, sessionId: "old"), nowSecs: 12, hostId: "studio")
        XCTAssertEqual(state.leases, [lease])
    }

    #if canImport(VaporCoreBindings)
    func testNativePoolSnapshotAndWorktreesPreserveHostSeparation() throws {
        let a = AccountRecord(id: "same", label: "One", provider: .codex, hostId: "a", readiness: .ready)
        let b = AccountRecord(id: "same", label: "Two", provider: .codex, hostId: "b", readiness: .ready)
        let input = PoolSnapshot(generatedAtSecs: 5, accounts: [a, b], metadata: ["scope": "confirmed"])
        let result = try PoolReducer.reducedSnapshot(input, event: .limitHit(sessionId: "work", accountId: "same", provider: .codex, reason: "limit"), hostId: "b")
        XCTAssertEqual(result.metadata, input.metadata)
        XCTAssertEqual(result.accounts.first?.readiness, .ready)
        XCTAssertTrue(result.accounts.last?.readiness.isLimited == true)
        let projects = [ProjectInfo(name: "repo", path: "/repo", activeRexSession: true, hostId: "a"),
                        ProjectInfo(name: "tree", path: "/tree", activeRexSession: true, worktreeOf: "repo", hostId: "b")]
        let groups = try ProjectCatalog.foldedProjects(projects)
        XCTAssertEqual(groups.filter { $0.primary.hostId == "a" }.first?.worktrees.count, 0)
        XCTAssertEqual(groups.filter { $0.primary.hostId == "b" }.first?.worktrees.map(\.name), ["tree"])
    }
    #endif
}

#if os(macOS) || os(iOS)
private final class HistoryResponseFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.query?.contains("oversized") == true {
            let block = Data(repeating: 65, count: 64 * 1024)
            for _ in 0..<9 { client?.urlProtocol(self, didLoad: block) }
        } else if url.query?.contains("spelling") == true {
            let data = Data(#"""
            {"tasks":[
             {"id":"café","updated_at_secs":3,"title":"Build","project":"reader","prompt":"first"},
             {"id":"cafe\u0301","updated_at_secs":2,"title":"Review","project":"reader","prompt":"second"}
            ],"preview_ids":["cafe\u0301"]}
            """#.utf8)
            client?.urlProtocol(self, didLoad: data)
        } else {
            let data = Data(#"{"tasks":[{"id":"older","updated_at_secs":3,"title":"Archived build","project":"vapor","prompt":"earlier"}],"next_cursor":null,"preview_ids":["older"]}"#.utf8)
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension SessionHistoryTests {
    // spec[verify session.archive.list]
    func testSessionHistoryReadPreservesByteDistinctIdentitiesAndPreviewLabels() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HistoryResponseFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture"), session: session)
        let page = try await client.fetchSessionHistory(hostId: "studio", query: "spelling", before: nil)
        XCTAssertEqual(page.tasks.map(\.identityKey), ["café", "cafe\u{301}"].map(SessionIdentity.component))
        XCTAssertEqual(page.previewIds.map(SessionIdentity.component), [SessionIdentity.component("cafe\u{301}")])
    }

    func testUnknownLengthHistoryRejectsAnOversizedStreamAndCanRecover() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HistoryResponseFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture"), session: session)
        do {
            _ = try await client.fetchSessionHistory(hostId: "studio", query: "oversized", before: nil)
            XCTFail("An oversized stream must fail before it can be decoded")
        } catch let error as VaporClientError { XCTAssertEqual(error, .invalidResponse) }
        let recovered = try await client.fetchSessionHistory(hostId: "studio", query: "build", before: nil)
        XCTAssertEqual(recovered.tasks.first?.title, "Archived build")
        XCTAssertEqual(recovered.previewIds, ["older"])
    }
}
#endif
