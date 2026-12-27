// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

private final class CloudRecoveryProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        private var billing = CloudBillingStatus(plan: "free", active: false)
        private var status = 200
        func reset(active: Bool, status: Int = 200) {
            lock.withLock {
                requests = []
                self.status = status
                billing = CloudBillingStatus(plan: active ? "pro" : "free", active: active,
                                             subscriptionRequired: !active, free: true)
            }
        }
        func response(for request: URLRequest) throws -> (Int, Data) {
            try lock.withLock { requests.append(request); return (status, try JSONEncoder().encode(billing)) }
        }
        func recordedRequests() -> [URLRequest] { lock.withLock { requests } }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.fixture.response(for: request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class CloudRecoveryTests: XCTestCase {
    // spec[verify identity.hosted.free]
    @MainActor
    func testDeviceManagementReturnRefreshesOnceFromTheService() async {
        CloudRecoveryProtocol.fixture.reset(active: true)
        let (store, session) = makeStore(cloud: true)
        defer { session.invalidateAndCancel() }
        PoolReducer.markSubscriptionRequired(state: &store.state)
        await store.refreshAfterPortal()
        XCTAssertTrue(CloudRecoveryProtocol.fixture.recordedRequests().isEmpty)
        store.openAccountPortal { url in
            XCTAssertEqual(url.absoluteString, "https://vapor.town/account")
            return true
        }
        XCTAssertTrue(store.state.subscriptionRequired)
        await store.refreshAfterPortal()
        await store.refreshAfterPortal()
        XCTAssertFalse(store.state.subscriptionRequired)
        XCTAssertEqual(CloudRecoveryProtocol.fixture.recordedRequests().count, 1)
    }

    @MainActor
    func testDeviceManagementFromLocalModeDoesNotSignInOrChangeConnections() async {
        CloudRecoveryProtocol.fixture.reset(active: false)
        let (store, session) = makeStore(cloud: false)
        defer { session.invalidateAndCancel() }
        store.cloudToken = nil
        store.openAccountPortal { _ in true }
        await store.refreshAfterPortal()
        XCTAssertTrue(CloudRecoveryProtocol.fixture.recordedRequests().isEmpty)
        XCTAssertFalse(store.isSignedInToCloud)
        XCTAssertTrue(store.connectionMode.isLocalLoopback)
    }

    @MainActor
    func testRelayProtocolVersionDoesNotOfferAHostInstaller() {
        let (store, session) = makeStore(cloud: true)
        defer { session.invalidateAndCancel() }
        store.daemonVersion = "1"
        XCTAssertNil(store.daemonUpdateMessage)
    }

    @MainActor
    func testCloudRetryChecksActualCloudBillingDespiteSavedLoopbackEndpoint() async throws {
        CloudRecoveryProtocol.fixture.reset(active: false)
        let (store, session) = makeStore(cloud: true)
        defer { session.invalidateAndCancel() }
        XCTAssertTrue(store.endpoint.isLocalLoopback)
        XCTAssertTrue(store.connectionMode.isCloudRelay)
        await store.retryCloudConnection()
        XCTAssertTrue(store.state.subscriptionRequired)
        let request = try XCTUnwrap(CloudRecoveryProtocol.fixture.recordedRequests().first)
        XCTAssertEqual(request.url?.host, "vapor.town")
        XCTAssertEqual(request.url?.path, "/api/billing/status")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
    }

    @MainActor
    func testCloudRetryRestoresAccessAfterConfirmation() async {
        CloudRecoveryProtocol.fixture.reset(active: true)
        let (store, session) = makeStore(cloud: true)
        defer { session.invalidateAndCancel() }
        PoolReducer.markSubscriptionRequired(state: &store.state)
        await store.retryCloudConnection()
        XCTAssertFalse(store.state.subscriptionRequired)
        XCTAssertTrue(store.cloudBilling?.hasRelayAccess == true)
        XCTAssertEqual(CloudRecoveryProtocol.fixture.recordedRequests().count, 1)
    }

    // spec[verify identity.hosted.free]
    @MainActor
    func testLegacyHTTPRefusalTakesPriorityOverCachedAccess() async {
        CloudRecoveryProtocol.fixture.reset(active: true)
        let (store, session) = makeStore(cloud: true)
        defer { session.invalidateAndCancel() }
        await store.refreshCloudBilling()
        XCTAssertTrue(store.cloudBilling?.hasRelayAccess == true)
        CloudRecoveryProtocol.fixture.reset(active: true, status: 402)
        await store.refreshCloudBilling()
        XCTAssertTrue(store.state.subscriptionRequired)
        XCTAssertNil(store.cloudBilling)
    }

    @MainActor
    func testLocalRetryDoesNotContactCloudBilling() async {
        CloudRecoveryProtocol.fixture.reset(active: true)
        let (store, session) = makeStore(cloud: false)
        defer { session.invalidateAndCancel() }
        await store.retryCloudConnection()
        XCTAssertTrue(CloudRecoveryProtocol.fixture.recordedRequests().isEmpty)
    }

    @MainActor
    private func makeStore(cloud: Bool) -> (PoolStore, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudRecoveryProtocol.self]
        let session = URLSession(configuration: configuration)
        let mode = cloud ? RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL,
                                                          token: "fixture-token") : .local(.defaultLocal)
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: mode)
        store.cloudToken = "fixture-token"
        store.useCloudRelay = cloud
        return (store, session)
    }
}
