// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
@testable import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class HostFilterTests: XCTestCase {
    private let a = "caf\u{e9}", b = "cafe\u{301}"

    private func host(_ id: String, _ name: String, online: Bool = true) -> HostSummary {
        HostSummary(hostId: id, name: name, online: online, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
    }

    private func fixture() -> PoolStore {
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null", "VAPOR_MAC_STATE_PATH": "/dev/null"],
                              allowConnections: false, connectionModeOverride: mode)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true),
                                hosts: [host(a, "First"), host(b, "Second", online: false), host("all", "Home")],
                                selectedHostId: b)
        return store
    }

    // spec[verify ui.action.primary]
    func testFilterAndCommandsUseOneExactMacEvenWhenItIsOffline() {
        let store = fixture()
        var destinations: [String?] = []
        store.onNavigate = { if case .host(let id) = $0 { destinations.append(id) } }
        let filter = MacHostFilter(store.state)
        let items = filter.items(in: store)
        XCTAssertEqual(filter.title, "Second")
        XCTAssertEqual(filter.status, "2 online")
        XCTAssertEqual(items.map(\.title), ["All Macs", "First", "Second", "Home"])
        XCTAssertEqual(items.filter(\.isSelected).map(\.title), ["Second"])
        XCTAssertEqual(Set(items.map(\.id)).count, 4)
        items.first { $0.title == "Second" }?.action()
        XCTAssertEqual(destinations.count, 1)
        XCTAssertTrue(SessionIdentity.same(destinations.first ?? nil, b))

        store.state.hosts.append(host(a, "Duplicate"))
        store.state.hosts.append(host("", "Invalid"))
        let filtered = MacHostFilter(store.state).items(in: store)
        XCTAssertEqual(filtered.map(\.title), ["All Macs", "Second", "Home"])
        XCTAssertFalse(store.canSelectHost(a))
        XCTAssertFalse(store.canSelectHost(""))
        items.first { $0.title == "First" }?.action()
        XCTAssertEqual(destinations.count, 1)

        store.state.connection = .connected(hasInitialSnapshot: false)
        let waiting = MacHostFilter(store.state)
        XCTAssertFalse(waiting.status.contains("online"))
        XCTAssertEqual(waiting.items(in: store).map(\.title), ["All Macs"])
        XCTAssertFalse(store.canSelectHost(b))
        items.first { $0.title == "Home" }?.action()
        XCTAssertEqual(destinations.count, 1)
        waiting.items(in: store).first?.action()
        XCTAssertEqual(destinations.count, 2)
        XCTAssertNil(destinations.last ?? nil)
    }

    func testMissingSelectedMacHasAnEscapeAndSavedActionsExpireAcrossAnAccountSwitch() {
        let store = fixture()
        store.state.hosts = [host(a, "First")]
        let filter = MacHostFilter(store.state)
        XCTAssertTrue(filter.showsFilter)
        XCTAssertNotEqual(filter.title, "First")
        XCTAssertNotEqual(filter.title, "All Macs")
        XCTAssertTrue(filter.items(in: store).allSatisfy { !$0.isSelected })
        store.onNavigate = { _ in XCTFail("A saved menu item moved to another connection") }
        let items = filter.items(in: store)
        let origin = store.connectionMode
        store.connectionModeOverride = .local(.defaultLocal)
        store.connectionModeOverride = origin
        for item in items { item.action() }
    }

    func testOfflineOwnerCanUseAnOnlinePeerButReconnectCannotAuthorizeACachedReset() {
        let store = fixture()
        func row(_ id: String) -> AccountRecord {
            AccountRecord(id: "claude:fixture", label: "Work", provider: .claude, hostId: id,
                          readiness: .limited(resetsAtSecs: 2000, reason: "Weekly limit"),
                          usage: UsageSnapshot(observedAtSecs: 999, weekly: QuotaWindow(used: 10_000, resetsAtSecs: 2_000, windowSecs: 604_800)))
        }
        let owner = row(b), peer = row(a)
        store.nowSecs = 1_000
        store.state.accounts = [owner, peer]
        let origin = store.connectionMode
        let target = AccountActionTarget(row: owner, origin: origin, hosts: store.state.hosts)
        let via = AccountActionTarget(row: peer, origin: origin, hosts: store.state.hosts)
        let selection = PoolStore.HarnessSelection(target: target, peer: via)
        let direct = PoolStore.HarnessSelection(target: target, peer: nil)
        func commands() -> [String] { HarnessMenu.items(for: target, in: store) { _ in }.map(\.title) }
        XCTAssertEqual(commands(), ["Check reset via First"])
        XCTAssertTrue(selection.current(in: store.state, mode: origin))
        XCTAssertFalse(direct.current(in: store.state, mode: origin))
        store.state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
        XCTAssertNil(store.state.resetSibling(for: owner))
        XCTAssertTrue(commands().isEmpty)
        XCTAssertFalse(selection.current(in: store.state, mode: origin))
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.subscriptionRequired = true
        XCTAssertTrue(commands().isEmpty)
        XCTAssertFalse(selection.current(in: store.state, mode: origin))
        store.state.subscriptionRequired = false
        store.state.hosts.append(host(a, "Duplicate"))
        XCTAssertTrue(commands().isEmpty)
        XCTAssertFalse(selection.current(in: store.state, mode: origin))
    }

    func testSignInAndVerificationRecheckTheDirectMacWhenTheListGoesStale() {
        let store = fixture()
        store.connectionModeOverride = .local(.defaultLocal)
        store.daemonVersion = "0.6.6"
        let claude = AccountRecord(id: "work", label: "Work", provider: .claude, pinnedHost: "local", readiness: .ready)
        let codex = AccountRecord(id: "codex:managed:" + String(repeating: "a", count: 64), label: "Work",
                                  provider: .codex, hostId: a,
                                  readiness: .limited(resetsAtSecs: nil, reason: "Managed profile: qualification_expired"))
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true),
                                accounts: [claude, codex], hosts: [host(a, "Studio")])
        XCTAssertTrue(store.offersBrowserSetup(for: claude))
        XCTAssertTrue(store.canQualifyAccount(codex))
        store.state.hosts = [host(a, "Studio", online: false)]
        XCTAssertFalse(store.offersBrowserSetup(for: claude))
        XCTAssertFalse(store.canQualifyAccount(codex))
        store.state.hosts = [host(a, "Studio")]
        store.state.awaitingHosts = true
        XCTAssertFalse(store.offersBrowserSetup(for: claude))
        XCTAssertFalse(store.canQualifyAccount(codex))
        store.state.awaitingHosts = false
        store.state.subscriptionRequired = true
        XCTAssertFalse(store.offersBrowserSetup(for: claude))
        XCTAssertFalse(store.canQualifyAccount(codex))
    }
}
