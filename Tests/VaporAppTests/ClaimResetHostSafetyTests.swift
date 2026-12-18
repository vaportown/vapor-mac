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
        private var provider = ProviderKind.claude
        private var claimURL: String?
        func reset(_ statuses: [(String, String?)], provider: ProviderKind = .claude, claimURL: String? = nil) {
            lock.withLock {
                requests = []
                self.statuses = statuses
                self.provider = provider
                self.claimURL = claimURL
            }
        }
        func recordedRequests() -> [URLRequest] { lock.withLock { requests } }
        func response(for request: URLRequest) throws -> (Int, Data) {
            try lock.withLock {
                requests.append(request)
                if request.url?.path == "/v1/accounts/new" {
                    return (405, Data())
                }
                if request.httpMethod == "DELETE" {
                    if request.url?.query?.contains("force=true") == true {
                        return (200, try JSONEncoder().encode(DeleteAccountResponse(removed: true, revokedLeases: 2)))
                    }
                    return (409, try JSONEncoder().encode(DeleteAccountConflict(error: "active", activeSessions: 2)))
                }
                guard !statuses.isEmpty else { throw URLError(.badServerResponse) }
                let (status, reason) = statuses.removeFirst()
                return (200, try JSONEncoder().encode(ClaimResetResponse(accountId: "claude:fixture", provider: provider,
                    status: status, reason: reason, claimUrl: claimURL, source: "fixture")))
            }
        }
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

final class ClaimResetHostSafetyTests: XCTestCase {
    // spec[verify ui.action.primary]
    func testRemovalConfirmationCannotMoveToAnotherAccountOrConnection() {
        let target = AccountRecord(id: "caf\u{e9}", label: "Work", provider: .claude, hostId: "studio", readiness: .ready)
        let other = AccountRecord(id: "cafe\u{301}", label: "Other", provider: .claude, hostId: "studio", readiness: .ready)
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "first")
        let request = AccountActionTarget(row: target, origin: mode, hosts: [])
        var state = PoolState(accounts: [target])
        XCTAssertNotNil(request.current(in: state, mode: mode))
        XCTAssertNil(request.current(in: state, mode: .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "second")))
        state.accounts = [other]
        XCTAssertNil(request.current(in: state, mode: mode))
        state.accounts = [target, target]
        XCTAssertNil(request.current(in: state, mode: mode))
        state.accounts = [AccountRecord(id: target.id, label: "Other", provider: .codex, hostId: "studio", readiness: .ready)]
        XCTAssertNil(request.current(in: state, mode: mode))
        let local = AccountRecord(id: "personal", label: "Personal", provider: .codex, readiness: .ready)
        state.accounts = [local]
        XCTAssertNil(AccountActionTarget(row: local, origin: mode, hosts: []).current(in: state, mode: mode))
        let direct = RelayConnectionMode.local(.defaultLocal)
        XCTAssertNotNil(AccountActionTarget(row: local, origin: direct, hosts: []).current(in: state, mode: direct))
    }

    @MainActor
    func testForcedRemovalRechecksThePinnedMacBeforeSending() async {
        ClaimResetProtocol.fixture.reset([])
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in XCTFail() })
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        let row = AccountRecord(id: "work", label: "Work", provider: .claude, pinnedHost: "studio", readiness: .ready)
        let host = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: [row], hosts: [host])
        let target = AccountActionTarget(row: row, origin: mode, hosts: store.state.hosts)
        let active = await store.removeAccount(target)
        XCTAssertEqual(active, 2)
        store.selectHost("laptop")
        _ = await store.removeAccount(target, force: true)
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().count, 1)
        store.selectHost("studio")
        _ = await store.removeAccount(target, force: true)
        let requests = ClaimResetProtocol.fixture.recordedRequests()
        XCTAssertEqual(requests.map(\.httpMethod), ["DELETE", "DELETE"])
        XCTAssertEqual(requests.map(\.url?.query), ["host_id=studio", "host_id=studio&force=true"])
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testDirectConfirmationBelongsToTheMacThatReportedTheActiveSessions() async {
        ClaimResetProtocol.fixture.reset([])
        let mode = RelayConnectionMode.local(.defaultLocal)
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in XCTFail() })
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        func host(_ id: String) -> HostSummary {
            HostSummary(hostId: id, name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 2)
        }
        let row = AccountRecord(id: "work", label: "Work", provider: .claude, configDir: "/test", readiness: .ready)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [host("studio")]
        store.state.accounts = [row]
        let request = AccountActionTarget(row: row, origin: mode, hosts: store.state.hosts)
        let active = await store.removeAccount(request)
        XCTAssertEqual(active, 2)
        for changed in [[host("laptop")], [], [host("studio"), host("studio")]] {
            store.state.hosts = changed
            _ = await store.removeAccount(request, force: true)
        }
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().map(\.url?.query), ["host_id=studio"])
        store.state.hosts = [host("studio")]
        _ = await store.removeAccount(request, force: true)
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().map(\.url?.query),
                       ["host_id=studio", "host_id=studio&force=true"])

        let tagged = AccountRecord(id: "work", label: "Work", provider: .claude, hostId: "studio", readiness: .ready)
        let target = AccountActionTarget(row: tagged, origin: mode, hosts: store.state.hosts)
        store.state.accounts = [tagged]
        store.state.hosts = [host("studio"), host("studio")]
        XCTAssertNil(target.current(in: store.state, mode: mode))
    }

    @MainActor
    func testStoredResetActionRechecksBothProfilesAndTheUnfilteredSibling() async {
        ClaimResetProtocol.fixture.reset([("not_offered", nil), ("not_offered", nil), ("not_offered", nil)])
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in XCTFail() })
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        func row(_ host: String, _ profile: String) -> AccountRecord {
            AccountRecord(id: "claude:fixture", label: "Work", provider: .claude, hostId: host,
                          configDir: profile, readiness: .ready)
        }
        let source = row("studio", "/original"), peer = row("laptop", "/other")
        let hosts = ["studio", "laptop"].map { HostSummary(hostId: $0, name: $0, online: true,
                                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 0) }
        let target = AccountActionTarget(row: source, origin: mode, hosts: hosts)
        let sibling = AccountActionTarget(row: peer, origin: mode, hosts: hosts)
        store.state.hosts = hosts
        store.selectHost("studio")
        store.state.accounts = [source, peer]
        for connection in [ConnectionState.disconnected, .connecting, .connected(hasInitialSnapshot: false)] {
            store.state.connection = connection
            await store.claimReset(target)
            await store.claimReset(target, via: sibling)
        }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = hosts + [hosts[1]]
        await store.claimReset(target, via: sibling)
        store.state.hosts = hosts
        store.state.accounts = [row("studio", "/replacement"), peer]
        await store.claimReset(target)
        await store.claimReset(target, via: sibling)
        store.state.accounts = [source, row("laptop", "/replacement")]
        await store.claimReset(target, via: sibling)
        store.state.accounts = [source, peer, peer]
        await store.claimReset(target, via: sibling)
        XCTAssertTrue(ClaimResetProtocol.fixture.recordedRequests().isEmpty)
        store.state.accounts = [source, peer]
        await store.claimReset(target, via: sibling)
        await store.claimReset(target)
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().map(\.url?.query),
                       ["host_id=laptop&by=person", "host_id=studio&by=person"])
    }

    func testSiblingResetRequiresTheExactAccountAndAnOnlineMac() {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        func host(_ id: String, _ name: String, online: Bool = true) -> HostSummary {
            HostSummary(hostId: id, name: name, online: online, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        func row(_ id: String, _ machine: String, earned: Bool = false) -> AccountRecord {
            AccountRecord(id: id, label: "Work", provider: .claude, hostId: machine, readiness: .ready,
                          usage: UsageSnapshot(observedAtSecs: 1, earnedResetAvailable: earned))
        }
        let selected = row(composed, "laptop")
        let other = row(composed, decomposed, earned: true)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: [selected, row(decomposed, composed)],
                              hosts: [host(composed, "Office"), host(decomposed, "Studio", online: false)])
        XCTAssertNil(state.resetSibling(for: selected))
        state.accounts = [selected, other]
        XCTAssertNil(state.resetSibling(for: selected))
        state.hosts = [host(composed, "Office"), host(decomposed, "Studio")]
        state.accounts = [selected, row(composed, composed), other]
        XCTAssertEqual(state.resetSibling(for: selected)?.host.name, "Studio")
        XCTAssertEqual(state.resetSibling(for: row(composed, composed))?.host.name, "Studio")
        state.hosts.append(host(decomposed, "Duplicate"))
        XCTAssertEqual(state.resetSibling(for: selected)?.host.name, "Office")
    }

    @MainActor
    func testResetReplyCannotClaimSuccessForAnotherHarness() async {
        ClaimResetProtocol.fixture.reset([("restored", nil)])
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in XCTFail() })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        await store.claimReset(accountId: "claude:other")
        XCTAssertEqual(store.notice?.tone, .error)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().count, 1)
    }

    @MainActor
    // spec[verify ui.action.primary]
    func testResetNoticeOffersOnlyTheSelectedProvidersUsagePage() async {
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in XCTFail() })
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        let host = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        let claude = "https://claude.ai/settings/usage", codex = "https://chatgpt.com/codex/settings/usage"
        for (provider, expected, other) in [(ProviderKind.claude, claude, codex), (.codex, codex, claude)] {
            let row = AccountRecord(id: "claude:fixture", label: "Work", provider: provider, hostId: host.hostId, readiness: .ready)
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: [row], hosts: [host])
            let target = AccountActionTarget(row: row, origin: mode, hosts: store.state.hosts)
            for page in [expected, expected + "/"] {
                ClaimResetProtocol.fixture.reset([("not_offered", nil)], provider: provider, claimURL: page)
                await store.claimReset(target)
                XCTAssertEqual(store.notice?.primaryAction?.label, "Open \(provider.displayName) usage")
                XCTAssertEqual(store.notice?.secondaryAction?.label, "Retry")
            }
            for page in [other, "https://example.invalid/", "http://claude.ai/settings/usage", expected + "?next=other"] {
                ClaimResetProtocol.fixture.reset([("not_offered", nil)], provider: provider, claimURL: page)
                await store.claimReset(target)
                XCTAssertNil(store.notice?.primaryAction)
                XCTAssertEqual(store.notice?.secondaryAction?.label, "Retry")
            }
            ClaimResetProtocol.fixture.reset([("restored", nil)], provider: provider == .claude ? .codex : .claude)
            await store.claimReset(target)
            XCTAssertEqual(store.notice?.tone, .error)
        }
    }

    @MainActor
    func testResetNoticeUsesTheAccountOnTheMacThatAnswered() async {
        let selected = "caf\u{e9}", other = "cafe\u{301}"
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in XCTFail() })
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        let id = "claude:fixture"
        let peer = AccountRecord(id: id, label: "Studio", provider: .claude, hostId: other, readiness: .ready)
        let target = AccountRecord(id: id, label: "Laptop", provider: .claude, pinnedHost: selected, readiness: .ready)
        ClaimResetProtocol.fixture.reset([("restored", nil), ("submitted", nil)])
        store.state.accounts = [peer, target]
        store.selectHost(other)
        await store.claimReset(accountId: id, hostId: selected)
        XCTAssertTrue(store.notice?.message.contains("Laptop") == true)
        XCTAssertFalse(store.notice?.message.contains("Studio") == true)
        store.state.accounts = [peer]
        await store.claimReset(accountId: id, hostId: selected)
        XCTAssertTrue(store.notice?.message.contains(id) == true)
        XCTAssertFalse(store.notice?.message.contains("Studio") == true)
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().count, 2)
    }

    @MainActor
    func testCloudAccountSetupCannotImportOrRegisterLocalCredentials() async {
        ClaimResetProtocol.fixture.reset([])
        let actions = PoolStore.LocalResetActions(configure: { XCTFail("Remote repair"); return false },
            restart: { XCTFail("Remote restart"); return 1 }, signIn: { _ in XCTFail("Remote sign-in") })
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://vapor.town/api/relay")!, token: "fixture-token")
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        XCTAssertTrue(store.endpoint.isLocalLoopback, "The saved local endpoint must not authorize cloud setup.")
        await store.importLocalAccounts()
        XCTAssertEqual(store.errorMessage, "Find logins on the Mac that runs your sessions.")
        let added = await store.addAccount(record: AccountRecord(id: "claude:fixture", label: "Fixture",
            provider: .claude, configDir: "/fixture/local-only-profile", readiness: .ready))
        XCTAssertFalse(added)
        XCTAssertEqual(store.errorMessage, "Add logins on the Mac that runs your sessions.")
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
        let actions = PoolStore.LocalResetActions(configure: { XCTFail("Remote repair"); return false },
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
    func testOlderHostCannotReplaceAnAntigravityLoginDuringEnrollment() async {
        ClaimResetProtocol.fixture.reset([])
        let actions = PoolStore.LocalResetActions(configure: { true }, restart: { 0 }, signIn: { _ in
            XCTFail("Failed enrollment opened a browser.")
        })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        let legacy = AccountRecord(id: "agy:local", label: "Work", provider: .antigravity, readiness: .ready)
        let host = HostSummary(hostId: "original-host", name: "Laptop", online: true,
                               lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: [legacy], hosts: [host])
        let added = await store.addParkedAntigravity(email: "second@example.com")
        XCTAssertFalse(added)
        XCTAssertEqual(store.state.accounts, [legacy])
        XCTAssertTrue(store.errorMessage?.contains("Update Vapor") == true)
        let requests = ClaimResetProtocol.fixture.recordedRequests()
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/accounts/new"])
        XCTAssertEqual(requests.first?.httpMethod, "POST")
    }

    @MainActor
    func testLocalSignInNoticeRevalidatesAccountHostBeforeLaunch() async throws {
        ClaimResetProtocol.fixture.reset([("not_claimed", "Claude sign-in required")])
        var signs = 0
        let actions = PoolStore.LocalResetActions(configure: { true }, restart: { 0 }, signIn: { _ in signs += 1 })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        store.localBrowserPath = "/fixture/browser"
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "claude:fixture", label: "Fixture", provider: .claude, readiness: .ready)]
        store.state.hosts = [HostSummary(hostId: "local-host", name: "Fixture Mac", online: true,
            lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
        let selected = AccountActionTarget(row: store.state.accounts[0], origin: store.connectionMode, hosts: store.state.hosts)
        await store.claimReset(selected)
        XCTAssertEqual(signs, 1)
        let openSignIn = try XCTUnwrap(store.notice?.primaryAction)
        let accounts = store.state.accounts
        store.state.accounts = [AccountRecord(id: accounts[0].id, label: "Replacement", provider: .claude,
                                              configDir: "/replacement", readiness: .ready)]
        openSignIn.perform()
        XCTAssertEqual(signs, 1, "The profile changed while the notice was open.")
        store.openBrowserSignIn(for: accounts[0])
        XCTAssertEqual(signs, 1, "A saved action must match the profile path.")
        store.state.accounts = accounts
        store.state.selectedHostId = "another-mac"
        openSignIn.perform()
        XCTAssertEqual(signs, 1, "The original selection is no longer active.")
        store.state.selectedHostId = nil
        store.state.accounts = []
        openSignIn.perform()
        XCTAssertEqual(signs, 1, "The account was removed after the notice was presented.")
        store.state.accounts = accounts
        store.state.hosts = []
        openSignIn.perform()
        XCTAssertEqual(signs, 1, "A stale notice cannot launch sign-in for an unverified host.")
    }

    @MainActor
    private func assertRemoteResponseHasNoLocalEffects(status: String, reason: String) async {
        ClaimResetProtocol.fixture.reset([(status, reason)])
        var localEffects: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { localEffects.append("configure"); return true },
            restart: { localEffects.append("restart"); return 0 }, signIn: { _ in localEffects.append("signIn") })
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://vapor.town/api/relay")!, token: "fixture-token")
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        store.localClaudeResetPath = "/fixture/helper"
        store.state.selectedHostId = "remote-host"
        XCTAssertTrue(store.endpoint.isLocalLoopback, "The saved local endpoint is the regression trigger.")
        await store.claimReset(accountId: "claude:fixture", hostId: "remote-host")
        let account = AccountRecord(id: "claude:fixture", label: "Fixture", provider: .claude, readiness: .ready)
        store.openBrowserSignIn(for: account, hostId: "remote-host")
        XCTAssertFalse(store.ensureBuiltInPluginsConfigured())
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
        let actions = PoolStore.LocalResetActions(configure: { localEffects.append("configure"); return true },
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
    func testLocalEnrollmentPinsUseTheInstallationIDOnlyOnTheDirectConnection() async {
        let mode = RelayConnectionMode.local(.defaultLocal)
        let relay = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        var signs = 0
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in signs += 1 })
        let (store, session) = makeStore(mode: mode, actions: actions)
        defer { session.invalidateAndCancel() }
        let host = HostSummary(hostId: "host_install", name: "Studio", online: true, lastSeenSecs: 1,
                               projectCount: 0, activeTasks: 0)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [host]
        ClaimResetProtocol.fixture.reset([])
        for pin in ["local", host.name] {
            let account = AccountRecord(id: "work", label: "Claude", provider: .claude, pinnedHost: pin, readiness: .ready)
            store.state.accounts = [account]
            let direct = AccountActionTarget(row: account, origin: mode, hosts: [host])
            XCTAssertEqual(direct.hostID, host.hostId)
            XCTAssertNotNil(direct.current(in: store.state, mode: mode))
            XCTAssertTrue(store.offersBrowserSetup(for: account))
            store.openBrowserSignIn(for: account)
            _ = await store.removeAccount(direct)
            XCTAssertNil(AccountActionTarget(row: account, origin: relay, hosts: [host]).hostID)
            XCTAssertEqual(AccountActionTarget(row: account, origin: relay, hosts: []).hostID, pin)
            XCTAssertNil(AccountActionTarget(row: account, origin: mode, hosts: [host, host]).hostID)
        }
        XCTAssertEqual(signs, 2)
        XCTAssertEqual(ClaimResetProtocol.fixture.recordedRequests().map(\.url?.query),
                       ["host_id=host_install", "host_id=host_install"])
        let wrong = AccountRecord(id: "work", label: "Claude", provider: .claude, pinnedHost: "local",
                                  hostId: "other", readiness: .ready)
        XCTAssertNil(AccountActionTarget(row: wrong, origin: mode, hosts: [host]).hostID)
        XCTAssertFalse(store.offersBrowserSetup(for: wrong))
        let foreign = AccountRecord(id: "work", label: "Claude", provider: .claude, pinnedHost: "other",
                                    hostId: host.hostId, readiness: .ready)
        XCTAssertNil(AccountActionTarget(row: foreign, origin: mode, hosts: [host]).hostID)
        XCTAssertFalse(store.offersBrowserSetup(for: foreign))
    }

    @MainActor
    func testBrowserHandoffRequiresExactHarnessAndHostIDs() {
        let local = "caf\u{e9}", another = "cafe\u{301}"
        var signIns: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { signIns.append($0) })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [HostSummary(hostId: local, name: "Fixture Mac", online: true, lastSeenSecs: 1,
                                        projectCount: 0, activeTasks: 0)]
        let old = AccountRecord(id: "claude:" + local, label: "One", provider: .claude, readiness: .ready)
        let current = AccountRecord(id: "claude:" + another, label: "Two", provider: .claude, readiness: .ready)
        store.state.accounts = [current]
        store.openBrowserSignIn(for: old)
        store.openBrowserSignIn(for: current, hostId: another)
        XCTAssertTrue(signIns.isEmpty)
        store.openBrowserSignIn(for: current)
        XCTAssertEqual(signIns.map { Array($0.utf8) }, [Array(current.id.utf8)])
        var foreign = AccountRecord(id: current.id, label: "Three", provider: .claude, pinnedHost: another, readiness: .ready)
        XCTAssertFalse(store.offersBrowserSetup(for: foreign))
        foreign.hostId = local
        XCTAssertFalse(store.offersBrowserSetup(for: foreign))
    }

    @MainActor
    func testLocalEndpointStillRejectsAnotherHostTarget() async {
        ClaimResetProtocol.fixture.reset([("unavailable", "No claim_reset handler loaded")])
        var localEffects: [String] = []
        let actions = PoolStore.LocalResetActions(configure: { localEffects.append("configure"); return true },
            restart: { localEffects.append("restart"); return 0 }, signIn: { _ in localEffects.append("signIn") })
        let (store, session) = makeStore(mode: .local(.defaultLocal), actions: actions)
        defer { session.invalidateAndCancel() }
        store.state.hosts = [HostSummary(hostId: "local-host", name: "Fixture Mac", online: true, lastSeenSecs: 1,
                                       projectCount: 0, activeTasks: 0)]
        await store.claimReset(accountId: "claude:fixture", hostId: "other-host")
        let account = AccountRecord(id: "claude:fixture", label: "Fixture", provider: .claude, readiness: .ready)
        store.openBrowserSignIn(for: account, hostId: "other-host")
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
