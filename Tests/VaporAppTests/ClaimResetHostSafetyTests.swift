// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

private final class ClaimResetProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        private var statuses: [(String, String?)] = []
        func reset(_ statuses: [(String, String?)]) { lock.withLock { requests = []; self.statuses = statuses } }
        func recordedRequests() -> [URLRequest] { lock.withLock { requests } }
        func response(for request: URLRequest) throws -> Data {
            try lock.withLock {
                requests.append(request)
                guard !statuses.isEmpty else { throw URLError(.badServerResponse) }
                let (status, reason) = statuses.removeFirst()
                return try JSONEncoder().encode(ClaimResetResponse(accountId: "claude:fixture", provider: .claude,
                    status: status, reason: reason, claimUrl: nil, source: "fixture"))
            }
        }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let data = try Self.fixture.response(for: request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class ClaimResetHostSafetyTests: XCTestCase {
    @MainActor
    func testCloudAccountSetupCannotImportOrRegisterLocalCredentials() async {
        ClaimResetProtocol.fixture.reset([])
        let actions = PoolStore.LocalResetActions(configure: { _ in XCTFail("Remote repair"); return false },
            restart: { XCTFail("Remote restart"); return 1 }, signIn: { _ in XCTFail("Remote sign-in") })
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://vapor.town/api/relay")!, token: "fixture-token")
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        XCTAssertTrue(store.endpoint.isLocalLoopback, "The saved local endpoint must not authorize cloud setup.")
        await store.importLocalAccounts()
        XCTAssertEqual(store.errorMessage, "Sync harnesses on the Mac that owns them.")
        let added = await store.addAccount(record: AccountRecord(id: "claude:fixture", label: "Fixture",
            provider: .claude, configDir: "/fixture/local-only-profile", readiness: .ready))
        XCTAssertFalse(added)
        XCTAssertEqual(store.errorMessage, "Add harnesses on the Mac that owns them.")
        await store.startLocalDaemon()
        store.installLocalDaemon()
        XCTAssertTrue(ClaimResetProtocol.fixture.recordedRequests().isEmpty,
                      "No local credentials, paths, or service actions may be sent through Cloud Relay.")
    }

    @MainActor
    func testCloudMissingHandlerCannotRestartLocalDaemon() async {
        await assertRemoteResponseHasNoLocalEffects(status: "unavailable", reason: "No claim_reset handler loaded")
    }

    @MainActor
    func testCloudSignInResponseCannotLaunchLocalLogin() async {
        await assertRemoteResponseHasNoLocalEffects(status: "not_claimed", reason: "Claude sign-in required")
    }

    @MainActor
    func testRemoteRetryNoticeRetainsHostAfterSelectionChanges() async throws {
        ClaimResetProtocol.fixture.reset([("unavailable", "No claim_reset handler loaded"), ("unavailable", "No claim_reset handler loaded")])
        let actions = PoolStore.LocalResetActions(configure: { _ in XCTFail("Remote repair"); return false },
            restart: { XCTFail("Remote restart"); return 1 }, signIn: { _ in XCTFail("Remote sign-in") })
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://vapor.town/api/relay")!, token: "fixture-token")
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        await store.claimReset(accountId: "claude:fixture", hostId: "original-host")
        XCTAssertNil(store.notice?.primaryAction, "Remote failures cannot offer a local daemon action.")
        let retry = try XCTUnwrap(store.notice?.secondaryAction)
        store.state.selectedHostId = "different-host"
        retry.perform()
        let deadline = Date().addingTimeInterval(2)
        while ClaimResetProtocol.fixture.recordedRequests().count < 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let requests = ClaimResetProtocol.fixture.recordedRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy {
            URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "host_id", value: "original-host"), URLQueryItem(name: "by", value: "person")]
        })
    }

    @MainActor
    func testLocalSignInNoticeRevalidatesAccountHostBeforeLaunch() async throws {
        ClaimResetProtocol.fixture.reset([("not_claimed", "Claude sign-in required")])
        var signs = 0
        let actions = PoolStore.LocalResetActions(configure: { _ in true }, restart: { 0 }, signIn: { _ in signs += 1 })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        store.localClaudeResetPath = "/fixture/helper"
        store.state.hosts = [HostSummary(hostId: "local-host", name: "Fixture Mac", online: true,
            lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
        await store.claimReset(accountId: "claude:fixture", hostId: "local-host")
        XCTAssertEqual(signs, 1)
        let openSignIn = try XCTUnwrap(store.notice?.primaryAction)
        store.state.hosts = []
        openSignIn.perform()
        XCTAssertEqual(signs, 1, "A stale notice cannot launch sign-in for an unverified host.")
    }

    @MainActor
    private func assertRemoteResponseHasNoLocalEffects(status: String, reason: String) async {
        ClaimResetProtocol.fixture.reset([(status, reason)])
        var localEffects: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { _ in localEffects.append("configure"); return true },
            restart: { localEffects.append("restart"); return 0 }, signIn: { _ in localEffects.append("signIn") })
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://vapor.town/api/relay")!, token: "fixture-token")
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        store.localClaudeResetPath = "/fixture/helper"
        store.state.selectedHostId = "remote-host"
        XCTAssertTrue(store.endpoint.isLocalLoopback, "The saved local endpoint is the regression trigger.")
        await store.claimReset(accountId: "claude:fixture", hostId: "remote-host")
        store.launchClaudeResetLogin(accountId: "claude:fixture", hostId: "remote-host")
        XCTAssertFalse(store.ensureBuiltInPluginsConfigured(restartDaemonIfInstalled: true))
        XCTAssertTrue(localEffects.isEmpty)
        let requests = ClaimResetProtocol.fixture.recordedRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "host_id", value: "remote-host"), URLQueryItem(name: "by", value: "person")])
    }

    @MainActor
    func testLocalRecoveryRetainsTargetHostOnRetry() async {
        ClaimResetProtocol.fixture.reset([("unavailable", "No claim_reset handler loaded"), ("restored", nil)])
        var localEffects: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { _ in localEffects.append("configure"); return true },
            restart: { localEffects.append("restart"); return 0 }, signIn: { _ in localEffects.append("signIn") })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        store.state.hosts = [HostSummary(hostId: "local-host", name: "Fixture Mac", online: true, lastSeenSecs: 1,
                                       projectCount: 0, activeTasks: 0)]
        await store.claimReset(accountId: "claude:fixture", hostId: "local-host")
        XCTAssertEqual(localEffects, ["configure", "restart"])
        let requests = ClaimResetProtocol.fixture.recordedRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy {
            URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "host_id", value: "local-host"), URLQueryItem(name: "by", value: "person")]
        })
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testLocalEndpointStillRejectsAnotherHostTarget() async {
        ClaimResetProtocol.fixture.reset([("unavailable", "No claim_reset handler loaded")])
        var localEffects: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { _ in localEffects.append("configure"); return true },
            restart: { localEffects.append("restart"); return 0 }, signIn: { _ in localEffects.append("signIn") })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        store.state.hosts = [HostSummary(hostId: "local-host", name: "Fixture Mac", online: true, lastSeenSecs: 1,
                                       projectCount: 0, activeTasks: 0)]
        await store.claimReset(accountId: "claude:fixture", hostId: "other-host")
        store.launchClaudeResetLogin(accountId: "claude:fixture", hostId: "other-host")
        XCTAssertTrue(localEffects.isEmpty)
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().count, 1)
    }

    @MainActor
    private func makeStore(mode: RelayConnectionMode, actions: PoolStore.LocalResetActions) -> (PoolStore, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ClaimResetProtocol.self]
        let session = URLSession(configuration: configuration)
        return (PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: mode,
            localResetActions: actions), session)
    }
}
