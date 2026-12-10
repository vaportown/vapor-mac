// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import VaporMacCore

/// A person's Claim Reset is marked `by=person` and names no session; an unattended claim
/// carries no mark, so the daemon can refuse a second unattended claim on one limit window.
final class ClaimResetRequestTests: XCTestCase {
    private func query(_ request: URLRequest) -> [String: String] {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    func testAPersonsClaimIsMarkedAndNamesNoSession() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture"))
        let request = try client.buildClaimResetRequest(accountId: "claude:work", hostId: nil, requester: .person)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/accounts/claude:work/claim-reset")
        XCTAssertEqual(query(request), ["by": "person"])

        let pinned = try client.buildClaimResetRequest(accountId: "claude:work", hostId: "host-a", requester: .person)
        XCTAssertEqual(query(pinned), ["host_id": "host-a", "by": "person"])
        XCTAssertNil(query(pinned)["session"])
    }

    func testAnUnattendedClaimCarriesNoMark() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture"))
        let request = try client.buildClaimResetRequest(accountId: "codex:a", hostId: nil, requester: .unattended)
        XCTAssertEqual(request.url?.path, "/v1/accounts/codex:a/claim-reset")
        XCTAssertNil(request.url?.query)
        let pinned = try client.buildClaimResetRequest(accountId: "codex:a", hostId: "host-a", requester: .unattended)
        XCTAssertEqual(query(pinned), ["host_id": "host-a"])
    }

    #if os(macOS) || os(iOS)
    func testTheClaimCallSendsTheBuiltRequest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ClaimResetRecorder.self]
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture"),
                                 session: URLSession(configuration: config))
        ClaimResetRecorder.store.reset()
        let response = try await client.claimReset(accountId: "claude:work", requester: .person)
        _ = try await client.claimReset(accountId: "claude:work", requester: .unattended)
        XCTAssertEqual(response.status, "not_claimed")
        XCTAssertEqual(response.reason, "an earned reset was redeemed for this limit window already")
        XCTAssertEqual(ClaimResetRecorder.store.urls().map { $0.query }, ["by=person", nil])
    }
    #endif
}

#if os(macOS) || os(iOS)
private final class ClaimResetRecorder: URLProtocol, @unchecked Sendable {
    final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URL] = []
        func reset() { lock.lock(); seen = []; lock.unlock() }
        func record(_ url: URL) { lock.lock(); seen.append(url); lock.unlock() }
        func urls() -> [URL] { lock.lock(); defer { lock.unlock() }; return seen }
    }
    static let store = Store()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.store.record(url)
        let body = Data(#"{"account_id":"claude:work","provider":"claude","status":"not_claimed","reason":"an earned reset was redeemed for this limit window already","source":"daemon"}"#.utf8)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif
