// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

private final class DeferredAuthProtocol: URLProtocol, @unchecked Sendable {
    final class Requests: @unchecked Sendable {
        let lock = NSLock()
        var items: [DeferredAuthProtocol] = []
        var count: Int { lock.withLock { items.count } }
        func append(_ item: DeferredAuthProtocol) { lock.withLock { items.append(item) } }
        func reset() { lock.withLock { items = [] } }
        func at(_ index: Int) -> DeferredAuthProtocol { lock.withLock { items[index] } }
    }
    static let requests = Requests()
    override class func canInit(with request: URLRequest) -> Bool { ["vapor.town", "127.0.0.1"].contains(request.url?.host ?? "") }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.requests.append(self) }
    override func stopLoading() { }

    func reply(code: String, status: Int = 200, interval: Int = 30) throws {
        let body: [String: Any] = ["deviceCode": code, "userCode": code,
            "verificationUrl": "https://vapor.town/device?code=\(code)",
            "expiresAtMs": UInt64(Date().timeIntervalSince1970 * 1000) + 600_000, "intervalSecs": interval]
        try replyJSON(body, status: status)
    }

    func replyJSON(_ body: Any, status: Int = 200) throws {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class CloudSignInRaceTests: XCTestCase {
    @MainActor
    func testRetryFinishesBeforeSignOutUnlinksAndNextSignInStarts() async throws {
        DeferredAuthProtocol.requests.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAuthProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var finishLink: CheckedContinuation<Void, Never>?
        var events: [String] = []
        var linkedToken: String?
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "https://daemon.example"],
            openVerificationURL: { _ in }, allowConnections: false, storeCloudToken: { _ in },
            linkCloudHost: { token, _ in
                events.append("link_started")
                // Model a subprocess that needs time to exit after cancellation.
                await withCheckedContinuation { finishLink = $0 }
                linkedToken = token
                events.append("link_finished")
            }, clearCloudToken: {}, unlinkCloudHost: { token, _ in
                events.append("unlink")
                if linkedToken == token { linkedToken = nil }
            })
        store.cloudToken = "old-fixture-token"
        let retry = Task { await store.retryCloudHostLink() }
        try await waitUntil { finishLink != nil }
        store.signOutOfCloud()
        let nextSignIn = Task { await store.startCloudSignIn() }
        defer {
            finishLink?.resume()
            finishLink = nil
            store.cancelCloudSignIn()
        }
        // Any revoke already sent by an incorrect implementation must not leave
        // unlink free to run while the old link can still write its credential.
        try await Task.sleep(for: .milliseconds(50))
        if DeferredAuthProtocol.requests.count > 0 {
            XCTAssertEqual(DeferredAuthProtocol.requests.at(0).request.httpMethod, "DELETE")
            try DeferredAuthProtocol.requests.at(0).replyJSON(["ok": true])
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(events, ["link_started"])
        XCTAssertLessThanOrEqual(DeferredAuthProtocol.requests.count, 1)

        finishLink?.resume()
        finishLink = nil
        await retry.value
        try await waitForRequests(1)
        if DeferredAuthProtocol.requests.count == 1 {
            try DeferredAuthProtocol.requests.at(0).replyJSON(["ok": true])
        }
        try await waitUntil { events.contains("unlink") }
        XCTAssertEqual(events, ["link_started", "link_finished", "unlink"])
        XCTAssertNil(linkedToken, "A cancelled retry must not restore the old token after unlink.")
        try await waitForRequests(2)
        XCTAssertEqual(DeferredAuthProtocol.requests.at(1).request.url?.path, "/api/device/start")
        try DeferredAuthProtocol.requests.at(1).reply(code: "NEXT-CODE")
        await nextSignIn.value
        XCTAssertEqual(store.cloudAuthSession?.userCode, "NEXT-CODE")
        XCTAssertFalse(store.isLinkingCloudHost)
    }

    @MainActor
    func testHostLinkFailureSurvivesSuccessfulAuthAndReconnect() async throws {
        DeferredAuthProtocol.requests.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAuthProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845"],
            openVerificationURL: { _ in }, allowConnections: false, storeCloudToken: { _ in },
            linkCloudHost: { _, _ in throw VaporClientError.httpError(statusCode: 0, message: "Fixture CLI unavailable") },
            clearCloudToken: {}, unlinkCloudHost: { _, _ in })
        defer { store.cancelCloudSignIn() }
        let signIn = Task { await store.startCloudSignIn() }
        try await waitForRequests(1)
        try DeferredAuthProtocol.requests.at(0).replyJSON([["host_id": "fixture-host", "name": "Fixture Mac", "online": true,
            "last_seen_secs": 1, "project_count": 1, "active_tasks": 0]])
        try await waitForRequests(2)
        try DeferredAuthProtocol.requests.at(1).reply(code: "NEW-CODE", interval: 2)
        await signIn.value
        try await waitForRequests(3)
        try DeferredAuthProtocol.requests.at(2).replyJSON(["status": "approved", "token": "fixture-token"])
        try await waitForRequests(4)
        try DeferredAuthProtocol.requests.at(3).replyJSON(["plan": "pro", "active": true])
        let deadline = Date().addingTimeInterval(1)
        while store.cloudBilling == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(store.cloudBilling)
        XCTAssertTrue(store.isSignedInToCloud)
        XCTAssertEqual(store.cloudHostLinkError, "Fixture CLI unavailable")
        XCTAssertFalse(store.isLinkingCloudHost)
        store.reconnect()
        XCTAssertEqual(store.cloudHostLinkError, "Fixture CLI unavailable")
    }

    @MainActor
    func testLateSuccessCannotReplaceANewerSignIn() async throws { try await race(oldStatus: 200) }

    @MainActor
    func testLateFailureCannotCancelANewerSignIn() async throws { try await race(oldStatus: 500) }

    @MainActor
    private func race(oldStatus: Int) async throws {
        DeferredAuthProtocol.requests.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAuthProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var opened: [URL] = []
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "https://daemon.example"], openVerificationURL: { opened.append($0) })
        defer { store.cancelCloudSignIn() }
        let first = Task { await store.startCloudSignIn() }
        try await waitForRequests(1)
        let second = Task { await store.startCloudSignIn() }
        try await waitForRequests(2)
        try DeferredAuthProtocol.requests.at(1).reply(code: "NEW-CODE")
        await second.value
        try DeferredAuthProtocol.requests.at(0).reply(code: "OLD-CODE", status: oldStatus)
        await first.value
        XCTAssertEqual(store.cloudAuthSession?.userCode, "NEW-CODE")
        XCTAssertTrue(store.isSigningInToCloud)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened[0].absoluteString.contains("NEW-CODE"))
    }

    @MainActor
    private func waitForRequests(_ count: Int) async throws {
        let deadline = Date().addingTimeInterval(4)
        while DeferredAuthProtocol.requests.count < count && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(DeferredAuthProtocol.requests.count, count)
        if DeferredAuthProtocol.requests.count < count { throw URLError(.timedOut) }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !condition() { throw URLError(.timedOut) }
    }
}
