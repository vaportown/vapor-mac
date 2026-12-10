// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// Answers billing checks with a scripted sequence of HTTP statuses.
private final class CloudExpiryProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var statuses: [Int] = []
        private var count = 0
        func reset(_ statuses: [Int]) { lock.withLock { self.statuses = statuses; count = 0 } }
        func next() -> Int { lock.withLock { count += 1; return statuses.isEmpty ? 200 : statuses.removeFirst() } }
        var requests: Int { lock.withLock { count } }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status = Self.fixture.next()
        let body = status == 200
            ? (try? JSONEncoder().encode(CloudBillingStatus(plan: "pro", active: true))) ?? Data()
            : Data(#"{"error":"unauthorized"}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class CloudExpiryTests: XCTestCase {
    @MainActor
    func testOneUnauthorizedResponseDoesNotSignOut() async throws {
        CloudExpiryProtocol.fixture.reset([401, 200])
        var unlinks = 0
        let (store, session) = makeStore(unlink: { unlinks += 1 })
        defer { session.invalidateAndCancel() }
        await store.refreshCloudBilling()
        try await waitForRequests(2)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.cloudToken, "fixture-token", "A single 401 can be an edge glitch.")
        XCTAssertGreaterThan(CloudExpiryProtocol.fixture.requests, 2, "A token that checks out again refreshes the stale lists.")
        XCTAssertEqual(unlinks, 0)
    }

    @MainActor
    func testConfirmedExpirySignsOutWithoutUnlinkingTheDaemon() async throws {
        CloudExpiryProtocol.fixture.reset([401, 401])
        var unlinks = 0
        var cleared = 0
        // A copy of a file with rows that could not be read may hold the relay's prompts.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vapor-expiry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(PendingDispatchFile.fileName)
        let aside = PendingDispatchFile.asideURL(for: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a prompt sent through the relay".utf8).write(to: aside)
        let (store, session) = makeStore(unlink: { unlinks += 1 }, clear: { cleared += 1 }, file: file)
        defer { session.invalidateAndCancel() }
        store.pendingDispatches = unanswered(relay: store.connectionMode.connectionKey)
        await store.refreshCloudBilling()
        let deadline = Date().addingTimeInterval(2)
        while store.cloudToken != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(store.cloudToken)
        XCTAssertEqual(store.pendingDispatches.pending.map(\.id), ["dispatch-local"],
                       "the relay's prompts go with the sign-in; one sent to a local daemon stays")
        store.flushPendingDispatches()
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path), "and so does the copy set aside")
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(unlinks, 0, "Expiry must not unlink or restart the local daemon and its sessions.")
        XCTAssertEqual(store.notice?.tone, .error)
    }

    @MainActor
    func testAnUnauthorizedFrameKeepsQueuedPromptsWhileTheSignInIsChecked() async throws {
        CloudExpiryProtocol.fixture.reset([200])
        let (store, session) = makeStore(unlink: {})
        defer { session.invalidateAndCancel() }
        store.pendingDispatches = unanswered(relay: store.connectionMode.connectionKey)
        XCTAssertTrue(store.connectionMode.connectionKey.hasPrefix(RelayConnectionMode.relayKeyPrefix))

        let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(
            #"{"kind":"http","sequence":1,"status":401,"resource":"tasks","body":{"error":"unauthorized"}}"#.utf8))
        store.receive(frame)
        XCTAssertEqual(store.pendingDispatches.pending.map(\.id), ["dispatch-local", "dispatch-relay"],
                       "a 401 can be a passing error: nothing is erased before the sign-in is confirmed expired")
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), ["dispatch-relay"])

        try await waitForRequests(1)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.cloudToken, "fixture-token")
        XCTAssertEqual(store.pendingDispatches.pending.count, 2)
    }

    /// One unanswered prompt sent through the relay and one sent to a local daemon.
    private func unanswered(relay: String) -> PendingDispatchLedger {
        var ledger = PendingDispatchLedger()
        for (id, connection) in [("dispatch-relay", relay), ("dispatch-local", "local:http://127.0.0.1:7845")] {
            ledger.enqueue(PendingDispatch(id: id, prompt: "prompt \(id)", composerText: "prompt \(id)", project: nil,
                                           provider: .claude, hostId: nil, connection: connection, createdAtSecs: 1_765_000_000))
            ledger.fail(id, message: "no answer", cause: .timedOut)
        }
        return ledger
    }

    @MainActor
    private func makeStore(unlink: @escaping () -> Void, clear: @escaping () -> Void = {}, file: URL? = nil) -> (PoolStore, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudExpiryProtocol.self]
        let session = URLSession(configuration: configuration)
        let mode = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture-token")
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, storeCloudToken: { _ in },
            clearCloudToken: clear, unlinkCloudHost: { _, _ in unlink() }, connectionModeOverride: mode,
            pendingDispatchesURL: file)
        store.cloudToken = "fixture-token"
        store.useCloudRelay = true
        store.cloudExpiryConfirmDelay = .milliseconds(10)
        return (store, session)
    }

    @MainActor
    private func waitForRequests(_ count: Int) async throws {
        let deadline = Date().addingTimeInterval(2)
        while CloudExpiryProtocol.fixture.requests < count, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(CloudExpiryProtocol.fixture.requests, count)
    }
}
