// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import VaporMacCore
@testable import VaporApp

private final class UsageSyncProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        private var status = 200
        private var body = Data()
        private var held: (UsageSyncProtocol, Int, Data)?
        func reply(with data: Data) { lock.withLock { body = data } }
        private var shouldHold = false

        func reset(status: Int = 200, body: Data = Data(), hold: Bool = false) {
            lock.withLock { requests = []; self.status = status; self.body = body; held = nil; shouldHold = hold }
        }
        func recorded() -> [URLRequest] { lock.withLock { requests } }
        func receive(_ handler: UsageSyncProtocol) {
            // These tests pin the version rules: answer the feature probe as a daemon without
            // /v2/meta does, and keep it out of the recorded requests.
            if handler.request.url?.path == "/v2/meta" {
                handler.deliver(status: 404, body: Data())
                return
            }
            let response: (Int, Data)? = lock.withLock {
                requests.append(handler.request)
                if shouldHold { held = (handler, status, body); shouldHold = false; return nil }
                return (status, body)
            }
            if let response { handler.deliver(status: response.0, body: response.1) }
        }
        func release() {
            let response: (UsageSyncProtocol, Int, Data)? = lock.withLock {
                defer { held = nil }
                return held
            }
            if let response { response.0.deliver(status: response.1, body: response.2) }
        }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.fixture.receive(self) }
    override func stopLoading() {}
    private func deliver(status: Int, body: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class UsageSyncTests: XCTestCase {
    @MainActor
    func testTrailReadsOneCachedLoopbackSnapshotAndSkipsRelay() async throws {
        UsageSyncProtocol.fixture.reset(body: Data(#"{"accounts":[]}"#.utf8))
        let (remote, relaySession) = makeStore()
        let (local, localSession) = makeStore(mode: .local(.defaultLocal))
        defer { relaySession.invalidateAndCancel(); localSession.invalidateAndCancel() }
        _ = try await remote.client.fetchLocalTrailRunways()
        XCTAssertTrue(UsageSyncProtocol.fixture.recorded().isEmpty)
        _ = try await local.client.fetchLocalTrailRunways()
        let requests = UsageSyncProtocol.fixture.recorded()
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/snapshot"])
    }

    @MainActor
    func testTrailRecoversWhenForecastFinishesAndRejectsOutOfOrderMeterReplies() async throws {
        let stamp = UInt64(Date().timeIntervalSince1970) - 10
        func current(_ delta: UInt64) -> AccountRecord {
            AccountRecord(id: "same", label: "fixture", provider: .claude, readiness: .ready,
                          usage: UsageSnapshot(observedAtSecs: stamp + delta, weekly: QuotaWindow(used: 100, resetsAtSecs: stamp + 9000, windowSecs: 604800)))
        }
        func payload(_ account: AccountRecord, hours: [Double]?) throws -> Data {
            var row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(account)) as? [String: Any])
            if let hours { row["facets"] = ["vapor-trail-runway": ["bucket": "weekly", "hours": hours,
                "observed_at": account.usage!.observedAtSecs, "resets_at": stamp + 9000, "reset_first": false] as [String: Any]] }
            return try JSONSerialization.data(withJSONObject: ["accounts": [row]])
        }
        let old = current(0), new = current(1)
        let (store, session) = makeStore(mode: .local(.defaultLocal), allowConnections: true)
        defer { session.invalidateAndCancel() }
        store.state.accounts = [old]
        UsageSyncProtocol.fixture.reset(body: try payload(old, hours: nil), hold: true)
        let waiting = Task { await store.refreshTrailRunways(for: TrailRunways.meters(in: [old]), settlingDelay: .milliseconds(5)) }
        try await waitForRequests(1)
        UsageSyncProtocol.fixture.reply(with: try payload(old, hours: [1, 2]))
        UsageSyncProtocol.fixture.release()
        await waiting.value
        XCTAssertNotNil(store.trailRunways.description(for: old, at: stamp + 5))
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().count, 2)

        UsageSyncProtocol.fixture.reset(body: try payload(old, hours: [1, 2]), hold: true)
        let delayed = Task { await store.refreshTrailRunways(for: TrailRunways.meters(in: [old]), settlingDelay: .milliseconds(5)) }
        try await waitForRequests(1)
        store.state.accounts = [new]
        UsageSyncProtocol.fixture.reply(with: try payload(new, hours: [0.5, 0.8]))
        await store.refreshTrailRunways(for: TrailRunways.meters(in: [new]), settlingDelay: .milliseconds(5))
        UsageSyncProtocol.fixture.release()
        await delayed.value
        XCTAssertNotNil(store.trailRunways.description(for: new, at: stamp + 5))
        XCTAssertNil(store.trailRunways.description(for: old, at: stamp + 5))
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().count, 2)
    }

    @MainActor
    func testAntigravitySignInRequiresStatusAndAHostReceiptWithoutASecondProbe() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let agy = home.appendingPathComponent("agy")
        try """
        #!/bin/sh
        echo "$*" >> "$HOME/calls"
        test "$*" = login || { test "$*" = "login --status" && test -f "$HOME/approved"; }
        """.write(to: agy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agy.path)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UsageSyncProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session, environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: false, connectionModeOverride: .local(.defaultLocal))
        defer { store.cancelHarnessSignIn(); session.invalidateAndCancel() }
        store.daemonVersion = "0.7.49"
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "antigravity:local", label: "Local", provider: .antigravity, readiness: .ready)]
        store.clientSetup.start(.init(installed: { $0 == .agy }, install: { _, _ in XCTFail() },
                                      antigravitySignedIn: { XCTFail("Second status probe"); return false }))
        await store.clientSetup.refresh()?.value
        store.harnessLoginConfiguration = .init(shellPath: "/bin/sh", shellArguments: ["-c"],
            environment: ["PATH": home.path, "HOME": home.path], openURL: { _ in XCTFail() })

        func signIn() async throws {
            store.startHarnessSignIn(provider: .antigravity, label: "")
            let until = ContinuousClock.now.advanced(by: .seconds(5))
            while store.harnessLogin.isActive {
                guard ContinuousClock.now < until else { throw CocoaError(.userCancelled) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        UsageSyncProtocol.fixture.reset(body: Data(#"{"imported":[],"skipped":[]}"#.utf8))
        try await signIn()
        guard case .failed(.antigravity, _) = store.harnessLogin else { return XCTFail("Expected failed status") }
        XCTAssertTrue(UsageSyncProtocol.fixture.recorded().isEmpty)
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)

        try Data().write(to: home.appendingPathComponent("approved"))
        try await signIn()
        guard case .failed(.antigravity, _) = store.harnessLogin else { return XCTFail("Expected missing profile") }
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)

        let entry = AccountInventoryEntry(provider: .antigravity, accountId: "antigravity:local",
                                          source: "local", status: "imported", reason: nil)
        let receipt = ImportAccountsResponse(imported: store.state.accounts, skipped: [], inventory: [entry])
        UsageSyncProtocol.fixture.reset(body: try JSONEncoder().encode(receipt))
        try await signIn()
        XCTAssertEqual(store.harnessLogin, .idle)
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), true)
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map { $0.url?.path }, ["/v1/accounts/import"])
        let calls = try String(contentsOf: home.appendingPathComponent("calls"), encoding: .utf8)
        XCTAssertEqual(calls, String(repeating: "login\nlogin --status\n", count: 3))
    }

    @MainActor
    func testManualGoogleCheckConfirmsSignInWithoutAnEmailUntilItExpires() async throws {
        let (store, session) = makeStore(mode: .local(.defaultLocal))
        defer { session.invalidateAndCancel() }
        store.daemonVersion = "0.7.49"
        store.state.connection = .connected(hasInitialSnapshot: true)
        let login = AccountRecord(id: "antigravity:local", label: "Local", provider: .antigravity, readiness: .ready)
        store.state.accounts = [login]
        store.clientSetup.start(.init(installed: { $0 == .agy }, install: { _, _ in XCTFail() },
                                      antigravitySignedIn: { true }))
        await store.clientSetup.refresh()?.value
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        UsageSyncProtocol.fixture.reset(body: Data(#"{"imported":[],"skipped":["antigravity:local"]}"#.utf8))
        await store.recheckAntigravity()
        let now = store.nowSecs
        XCTAssertNil(store.trailRunways.nativeLogin(for: login, at: now))
        XCTAssertNil(store.setupIssue(for: login, at: now))
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), true)
        let sidebar = MainSidebarView.HarnessStatus(store: store, accounts: [login])
        XCTAssertEqual(sidebar.label(at: now), "1 ready")
        XCTAssertTrue(store.needsLoginCheck(login, at: now - 1))
        XCTAssertFalse(store.needsLoginCheck(login, at: now + 900))
        store.nowSecs += 901
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        XCTAssertEqual(sidebar.label(at: store.nowSecs), "None ready")
        XCTAssertEqual(store.state.accounts, [login])

        UsageSyncProtocol.fixture.reset(body: Data(#"{"imported":[],"skipped":[]}"#.utf8))
        await store.recheckAntigravity()
        XCTAssertNil(store.clientSetup.googleCheck)
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
    }

    @MainActor
    func testManualGoogleRecheckStartsOneNewProbeAndReportsDiscoveryFailure() async throws {
        let (store, session) = makeStore(mode: .local(.defaultLocal))
        defer { UsageSyncProtocol.fixture.release(); session.invalidateAndCancel() }
        store.daemonVersion = "0.7.49"
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.accounts = [AccountRecord(id: "antigravity:local", label: "Local", provider: .antigravity, readiness: .ready)]
        store.clientSetup.start(.init(installed: { $0 == .agy }, install: { _, _ in XCTFail() },
                                      antigravitySignedIn: { false }))
        await store.clientSetup.refresh()?.value
        let revision = store.accountDiscoveryRevision
        let reply = Data(#"{"imported":[],"skipped":["antigravity:local"]}"#.utf8)
        UsageSyncProtocol.fixture.reset(body: reply, hold: true)
        let check = Task { await store.recheckAntigravity() }
        try await waitForRequests(1)
        XCTAssertTrue(store.checkingAntigravity)
        XCTAssertFalse(store.canImportLogins)
        await store.recheckAntigravity()
        UsageSyncProtocol.fixture.release()
        await check.value
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map(\.httpMethod), ["POST"])
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map { $0.url?.path }, ["/v1/accounts/import"])
        XCTAssertEqual(store.accountDiscoveryRevision, revision + 1)
        XCTAssertEqual(store.harnessLogin, .idle)
        XCTAssertEqual(store.setupChecklist?.isDone(.harness), false)
        UsageSyncProtocol.fixture.reset(status: 503)
        await store.recheckAntigravity()
        guard case .failed(.antigravity, let message) = store.harnessLogin else { return XCTFail("Missing recovery hint") }
        XCTAssertTrue(message.contains("service"))
        XCTAssertTrue(store.canImportLogins)
        XCTAssertEqual(store.accountDiscoveryRevision, revision + 1)
    }

    @MainActor
    func testDelayedGoogleSignInCheckOnlyReadsTheSnapshotAndNeverReimports() async throws {
        let (store, session) = makeStore(mode: .local(.defaultLocal), allowConnections: true)
        defer { session.invalidateAndCancel() }
        let login = AccountRecord(id: "antigravity:local", label: "Local", provider: .antigravity, readiness: .ready)
        store.state.accounts = [login]
        store.nowSecs = 1
        store.isOnboardingOpen = true
        defer { store.isOnboardingOpen = false }
        XCTAssertGreaterThan(store.nowSecs, 1)
        XCTAssertFalse(store.isMainWindowOpen || store.isPopoverOpen)
        let meters = TrailRunways.meters(in: [login])
        let empty = Data(#"{"accounts":[]}"#.utf8)
        UsageSyncProtocol.fixture.reset(body: empty)
        let checking = Task { await store.refreshTrailRunways(for: meters, settlingDelay: .milliseconds(180)) }
        try await waitForRequests(2)
        XCTAssertTrue(store.checkingAntigravity)
        XCTAssertFalse(store.canImportLogins)
        XCTAssertEqual(store.findLoginsLabel, "Looking…")
        XCTAssertTrue(store.canFindLogins)
        let observed = UInt64(Date().timeIntervalSince1970)
        store.nowSecs = observed - 60
        let payload = """
            {"accounts":[{"id":"antigravity:local","provider":"antigravity","label":"Local","readiness":"ready","active_sessions":0,
            "active_frontier_sessions":0,"supports_images":true,"facets":{"vapor-native-login":{"email":"test@example.test","observed_at_secs":\(observed)}}}]}
            """
        UsageSyncProtocol.fixture.reply(with: Data(payload.utf8))
        await checking.value
        let requests = UsageSyncProtocol.fixture.recorded()
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.path == "/v1/snapshot" })
        XCTAssertFalse(store.checkingAntigravity)
        XCTAssertGreaterThanOrEqual(store.nowSecs, observed)
        XCTAssertTrue(store.canImportLogins)
        XCTAssertNotNil(store.trailRunways.nativeLogin(for: login, at: store.nowSecs))
        store.trailRunways.invalidateAntigravityLogin()
        XCTAssertNil(store.trailRunways.nativeLogin(for: login, at: store.nowSecs))
    }

    @MainActor
    func testCloudSyncTargetsExplicitHostWithoutReplacingAggregatedAccounts() async throws {
        let localReply = PoolSnapshot(generatedAtSecs: 1, accounts: [account("reply", host: nil)])
        UsageSyncProtocol.fixture.reset(body: try JSONEncoder().encode(localReply))
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.accounts = [account("original-a", host: "a"), account("original-b", host: "b")]
        store.state.selectedHostId = "a"
        await store.syncUsage(userInitiated: true, hostId: "b")
        let request = try XCTUnwrap(UsageSyncProtocol.fixture.recorded().first)
        XCTAssertEqual(request.url?.path, "/api/relay/v1/probe")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
        XCTAssertEqual(host(request), "b")
        XCTAssertEqual(request.timeoutInterval, 45)
        XCTAssertEqual(store.state.accounts.map(\.label), ["original-a", "original-b"])
        XCTAssertFalse(store.isSyncingUsage)
    }

    @MainActor
    func testAllHostsSyncUsesExplicitOnlineTargets() async {
        UsageSyncProtocol.fixture.reset(body: Data("{}".utf8))
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.hosts = [hostSummary("a"), hostSummary("b"), hostSummary("offline", online: false)]
        await store.syncUsage()
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map(host), ["a", "b"])
    }

    @MainActor
    func testUsageRequiresOneExactOnlineRelayHostAndANewListAfterReconnect() async {
        UsageSyncProtocol.fixture.reset(body: Data("{}".utf8))
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        let first = "caf\u{e9}", second = "cafe\u{301}"
        store.state.hosts = [hostSummary(first, online: false), hostSummary(second), hostSummary(""),
                             hostSummary("dupe"), hostSummary("dupe", online: false)]
        for id in ["dupe", "", "gone", first] {
            await store.syncUsage(userInitiated: true, hostId: id)
        }
        store.state.awaitingHosts = true
        await store.syncUsage()
        await store.syncUsage(userInitiated: true, hostId: second)
        store.state.awaitingHosts = false
        store.state.subscriptionRequired = true
        await store.syncUsage()
        XCTAssertTrue(UsageSyncProtocol.fixture.recorded().isEmpty)
        store.state.subscriptionRequired = false
        await store.syncUsage()
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().compactMap { host($0).map { Array($0.utf8) } }, [Array(second.utf8)])
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().count, 1)
    }

    @MainActor
    func testAllHostsRefreshRechecksTheRemainingMacsAfterEachReply() async throws {
        UsageSyncProtocol.fixture.reset(body: Data("{}".utf8), hold: true)
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.hosts = [hostSummary("a"), hostSummary("b"), hostSummary("c"), hostSummary("d")]
        let refresh = Task { await store.syncUsage() }
        try await waitForRequests(1)
        store.state.hosts = [hostSummary("a"), hostSummary("b", online: false), hostSummary("c"), hostSummary("c"), hostSummary("d")]
        UsageSyncProtocol.fixture.release()
        await refresh.value
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map(host), ["a", "d"])
        XCTAssertFalse(store.isSyncingUsage)
    }

    @MainActor
    func testSubscriptionFailureUsesCloudRecoveryState() async {
        UsageSyncProtocol.fixture.reset(status: 402, body: Data("{\"error\":\"subscription_required\",\"upgrade_url\":\"https://vapor.town/pricing\"}".utf8))
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.accounts = [account("private", host: "a")]
        await store.syncUsage(userInitiated: true, hostId: "a")
        XCTAssertTrue(store.state.subscriptionRequired)
        XCTAssertTrue(store.state.accounts.isEmpty)
        XCTAssertFalse(store.isSyncingUsage)
    }

    @MainActor
    func testReconnectDiscardsLateLocalSnapshot() async throws {
        let reply = PoolSnapshot(generatedAtSecs: 2, accounts: [account("late", host: nil)])
        UsageSyncProtocol.fixture.reset(body: try JSONEncoder().encode(reply), hold: true)
        let (store, session) = makeStore(mode: .local(.defaultLocal))
        defer { session.invalidateAndCancel() }
        store.state.accounts = [account("current", host: nil)]
        let task = Task { await store.syncUsage(userInitiated: true) }
        try await waitForRequests(1)
        store.reconnect()
        UsageSyncProtocol.fixture.release()
        await task.value
        XCTAssertEqual(store.state.accounts.map(\.label), ["current"])
        XCTAssertFalse(store.isSyncingUsage)
    }

    @MainActor
    func testRetryKeepsOriginalHostAfterSelectionChanges() async throws {
        UsageSyncProtocol.fixture.reset(status: 503, body: Data("{}".utf8))
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.selectedHostId = "a"
        await store.syncUsage(userInitiated: true)
        let retry = try XCTUnwrap(store.notice?.primaryAction)
        store.state.selectedHostId = "b"
        retry.perform()
        try await waitForRequests(2)
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map(host), ["a", "a"])
    }

    @MainActor
    func testAccountSyncCoalescesAnImportAndAppliesOneProbe() async throws {
        let reply = Data(#"{"imported":[],"skipped":[],"inventory":[],"generated_at_secs":5,"accounts":[],"leases":[]}"#.utf8)
        UsageSyncProtocol.fixture.reset(body: reply, hold: true)
        let (store, session) = makeStore(mode: .local(.defaultLocal))
        defer { session.invalidateAndCancel() }
        let work = Task { await store.importLocalAccounts() }
        try await waitForRequests(1)
        XCTAssertFalse(store.canFindLogins)
        XCTAssertEqual(store.findLoginsLabel, "Looking…")
        await store.importLocalAccounts()
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().count, 1)
        UsageSyncProtocol.fixture.release()
        _ = await work.value
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map { $0.url?.path }, ["/v1/accounts/import", "/v1/probe"])
        XCTAssertNotNil(store.accountInventory)
        XCTAssertNil(store.accountSyncOperation)
        XCTAssertTrue(store.canFindLogins)
        XCTAssertEqual(store.findLoginsLabel, "Find on this Mac")
    }

    #if DEBUG
    @MainActor
    func testLateDiscoveryDoesNotCancelAnotherProvidersSignIn() async throws {
        _ = NSApplication.shared
        let reply = Data(#"{"imported":[],"skipped":[],"inventory":[]}"#.utf8)
        UsageSyncProtocol.fixture.reset(body: reply, hold: true)
        let (store, session) = makeStore(mode: .local(.defaultLocal))
        defer { UsageSyncProtocol.fixture.release(); session.invalidateAndCancel() }
        store.daemonVersion = "0.6.6"
        store.isInlineAddExpanded = true
        @Bindable var state = store
        let host = NSHostingView(rootView:
            InlineAddAccountSection(store: store, isExpanded: $state.isInlineAddExpanded)
                .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 396, height: 260),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func press(_ title: String) throws {
            let action = try SnapshotRenderer.element(in: host, text: title, enabled: true)
            XCTAssertEqual(action.accessibilityPerformPress?(), true, title)
        }
        try press("AGY")
        try press("Find on this Mac")
        try await waitForRequests(1)
        try press("Codex")
        store.harnessLogin = .starting(provider: .codex, plan: nil)
        UsageSyncProtocol.fixture.release()
        let deadline = Date().addingTimeInterval(2)
        while store.accountSyncOperation != nil, Date() < deadline { await Task.yield() }
        XCTAssertNotNil(store.accountInventory)
        XCTAssertNil(store.accountSyncOperation)
        XCTAssertEqual(store.harnessLogin.activeProvider, .codex)
        XCTAssertTrue(store.isInlineAddExpanded)
    }
    #endif

    @MainActor
    func testFailedDiscoveryOffersTheSameAction() async {
        UsageSyncProtocol.fixture.reset(status: 503, body: Data("{}".utf8))
        let (store, session) = makeStore(mode: .local(.defaultLocal))
        defer { session.invalidateAndCancel() }
        await store.importLocalAccounts()
        XCTAssertEqual(store.notice?.primaryAction?.label, "Find on this Mac")
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map { $0.url?.path }, ["/v1/accounts/import"])
    }

    @MainActor
    func testModernDiscoveryUsesTheDaemonsScheduledProbe() async throws {
        let reply = Data(#"{"imported":[],"skipped":[],"inventory":[]}"#.utf8)
        UsageSyncProtocol.fixture.reset(body: reply)
        let (store, session) = makeStore(mode: .local(.defaultLocal))
        defer { session.invalidateAndCancel() }
        store.daemonVersion = "0.6.6"
        _ = await store.importLocalAccounts()
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().map { $0.url?.path }, ["/v1/accounts/import"])
    }

    @MainActor
    func testOnlyLocalExpiredManagedSeatCanVerifyAndConflictShowsRecovery() async throws {
        let id = "codex:managed:" + String(repeating: "a", count: 64)
        let account = AccountRecord(id: id, label: "Test", provider: .codex, readiness: .limited(resetsAtSecs: nil, reason: "Managed profile: qualification_expired"))
        let (store, localSession) = makeStore(mode: .local(.defaultLocal))
        let (relay, relaySession) = makeStore()
        defer { localSession.invalidateAndCancel(); relaySession.invalidateAndCancel() }
        store.daemonVersion = "0.6.4"
        XCTAssertFalse(store.canQualifyAccount(account))
        store.daemonVersion = "0.6.6"
        relay.daemonVersion = store.daemonVersion
        XCTAssertTrue(store.canQualifyAccount(account))
        XCTAssertFalse(relay.canQualifyAccount(account))
        var elsewhere = account
        elsewhere.hostId = "another-host"
        XCTAssertFalse(store.canQualifyAccount(elsewhere))
        UsageSyncProtocol.fixture.reset(status: 409, body: Data("{}".utf8), hold: true)
        let verify = Task { await store.qualifyAccount(account) }
        try await waitForRequests(1)
        await store.qualifyAccount(account)
        let request = try XCTUnwrap(UsageSyncProtocol.fixture.recorded().first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/accounts/\(id)/qualify")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        UsageSyncProtocol.fixture.release()
        await verify.value
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().count, 1)
        XCTAssertNil(store.verifyingAccount)
        XCTAssertEqual(store.notice?.primaryAction?.label, "Find on this Mac")
    }

    @MainActor
    private func makeStore(mode: RelayConnectionMode? = nil, allowConnections: Bool = false) -> (PoolStore, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UsageSyncProtocol.self]
        let session = URLSession(configuration: configuration)
        let mode = mode ?? .cloudRelay(baseURL: URL(string: "https://vapor.town/api/relay")!, token: "fixture-token")
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845", "VAPOR_MAC_LOG_PATH": "/dev/null"],
            allowConnections: allowConnections, connectionModeOverride: mode)
        if mode.isCloudRelay {
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [hostSummary("a"), hostSummary("b")])
        }
        return (store, session)
    }

    private func host(_ request: URLRequest) -> String? {
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "host_id" })?.value
    }
    private func account(_ label: String, host: String?) -> AccountRecord {
        AccountRecord(id: "claude:shared", label: label, provider: .claude, hostId: host, readiness: .ready)
    }
    private func hostSummary(_ id: String, online: Bool = true) -> HostSummary {
        HostSummary(hostId: id, name: id, online: online, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
    }
    @MainActor
    private func waitForRequests(_ count: Int) async throws {
        let deadline = Date().addingTimeInterval(2)
        while UsageSyncProtocol.fixture.recorded().count < count, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(UsageSyncProtocol.fixture.recorded().count, count)
    }
}
