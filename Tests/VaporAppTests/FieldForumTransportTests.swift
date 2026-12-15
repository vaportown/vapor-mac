// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporUI

private final class FieldForumReader: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return XCTFail("Expected a URL") }
        let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let bound = request.httpMethod == "GET" && url.path == "/v1/forum/snapshot"
            && request.value(forHTTPHeaderField: "Authorization") == "Bearer demo"
            && fields.count == 2 && fields.contains(URLQueryItem(name: "project", value: "paper"))
            && fields.contains(URLQueryItem(name: "host_id", value: "east"))
        let project = url.host == "mixed.example" ? "foreign" : "paper"
        let rows: [String: Any] = ["threads": [["id": "t", "project": project, "title": "Example",
                                                "status": "open", "created_by": "person",
                                                "created_at_secs": 1, "updated_at_secs": 1]],
                                   "tasks": [], "posts": [], "decisions": [], "questions": []]
        let data = try! JSONSerialization.data(withJSONObject: rows)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: bound ? 200 : 403,
                                                              httpVersion: "HTTP/1.1", headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class FieldForumTransportTests: XCTestCase {
    // spec[verify field.forum.discussions]
    @MainActor func testSameReaderKeepsItsPageAcrossACompactSheetRoundTrip() {
        let subject = FieldSubject(kind: .mission, id: "m", host: "east", project: "paper")
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://scoped.example")!, token: "demo")
        let reading = FieldForumReading(subject, mode: mode)
        reading.filter = "draft"
        reading.snapshot = ForumSnapshot()
        for sheet in [true, false] {
            reading.question = "question"
            reading.expandedSheet = sheet
            XCTAssertTrue(reading.matches(subject, mode: mode))
            XCTAssertEqual(reading.question, "question")
            XCTAssertNil(reading.thread)
            // Opening a thread from Saved passages must replace the question.
            reading.thread = "thread"
            reading.expandedSheet = !sheet
            XCTAssertEqual(reading.thread, "thread")
            XCTAssertNil(reading.question)
            XCTAssertEqual(reading.filter, "draft")
            XCTAssertEqual(reading.snapshot, ForumSnapshot())
            XCTAssertEqual(reading.refresh, 0)
        }
        reading.thread = nil
        XCTAssertNil(reading.thread)
        XCTAssertNil(reading.question)
        XCTAssertFalse(reading.matches(subject, mode: nil))
        XCTAssertFalse(reading.matches(.init(kind: .session, id: "m", host: "east", project: "paper"), mode: mode))
    }

    @MainActor func testPairedReaderBindsAccountHostAndProjectAndRejectsUnscopedReply() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FieldForumReader.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let subject = FieldSubject(kind: .session, id: "s", host: "east", project: "paper")
        let projects = [ProjectInfo(name: "paper", path: "/fixture/paper", activeRexSession: false, hostId: "east")]
        func client(_ host: String) -> VaporClient {
            VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://" + host)!, token: "demo"), session: session)
        }
        let result = try await subject.read(using: client("scoped.example"), projects: projects)
        XCTAssertEqual(result.threads.map(\.project), ["paper"])
        do {
            _ = try await subject.read(using: client("mixed.example"), projects: projects)
            XCTFail("An unscoped reply reached the Field")
        } catch VaporClientError.invalidResponse { }
    }
}
