// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

/// Change the connection after URLSession sends the request, before the reply arrives.
private final class HarnessReply: URLProtocol, @unchecked Sendable {
    @MainActor static var next: (@MainActor (HarnessReply) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    // URLSession owns the protocol instance. Only the main actor delivers the response.
    private struct Delivery: @unchecked Sendable {
        let request: HarnessReply
        @MainActor func send() {
            guard let handle = HarnessReply.next else {
                XCTFail("Unexpected request")
                return request.answer(500)
            }
            HarnessReply.next = nil
            handle(request)
        }
    }

    override func startLoading() {
        let delivery = Delivery(request: self)
        Task { @MainActor in delivery.send() }
    }

    func answer(_ status: Int) {
        let body = switch status {
        case 200: #"{"account_id":"work","provider":"claude","status":"restored","source":"fixture"}"#
        case 409: #"{"error":"active","active_sessions":2}"#
        default: #"{"message":"From relay","upgrade_url":"https://example.invalid/upgrade"}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class HarnessReplyTests: XCTestCase {
    private let relay = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")

    private func fixture(held: Bool = false) -> (PoolStore, URLSession, AccountActionTarget) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HarnessReply.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: relay,
            localResetActions: .init(configure: { XCTFail(); return false }, restart: { XCTFail(); return 1 },
                                    signIn: { _ in XCTFail() }))
        let row = AccountRecord(id: "work", label: "Work", provider: .claude, hostId: "studio",
                                readiness: held ? .held(reason: "test") : .ready)
        Self.publish(row, to: store)
        return (store, session, AccountActionTarget(row: row, origin: relay, hosts: store.state.hosts))
    }

    private static func publish(_ row: AccountRecord, to store: PoolStore) {
        let host = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: [row], hosts: [host])
    }

    // spec[verify writing.send.draft-only] spec[verify ui.button.effect]
    func testTwoReadyLoginsOpenTheSameProviderDraftWithoutSending() throws {
        for provider in DispatchBar.providers {
            let rows = ["work", "personal"].map {
                AccountRecord(id: provider.rawValue + ":" + $0, label: $0, provider: provider, readiness: .ready)
            }
            let store = PoolStore(environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString,
                                                "VAPOR_MAC_LOG_PATH": "/dev/null"],
                                  allowConnections: false, locateRex: { nil })
            let model = MainWindowModel(defaults: nil)
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true), accounts: rows)
            let text = "Review both notes."
            let files = [ComposerAttachment(kind: .file, path: "/fixture/notes.txt")]
            store.dispatchPrompt = text
            store.composerAttachments = files
            let revision = store.currentDraft.revision
            var routes: [PoolStore.PromptRoute] = []
            for row in rows {
                let target = AccountActionTarget(row: row, origin: store.connectionMode, hosts: [])
                let items = HarnessMenu.items(for: target, in: store) { action in
                    guard case .compose = action else { return XCTFail("Expected a draft") }
                    model.request(.compose(target), store: store)
                }
                let command = try XCTUnwrap(items.first { $0.id == "compose." + row.hostIdentity })
                XCTAssertEqual(command.title, "Use any \(provider.displayName) login")
                XCTAssertEqual(command.glyph, .edit)
                model.showPool()
                store.selectedProvider = nil
                let focus = store.promptFocusRequest
                command.action()
                XCTAssertEqual(model.pane, .pool)
                XCTAssertEqual(store.promptFocusRequest, focus + 1)
                XCTAssertEqual(store.selectedProvider, provider)
                XCTAssertEqual(store.dispatchPrompt, text)
                XCTAssertEqual(store.composerAttachments, files)
                XCTAssertEqual(store.currentDraft.revision, revision)
                XCTAssertTrue(store.pendingDispatches.isEmpty)
                XCTAssertEqual(store.state.accounts, rows)
                routes.append(store.promptRoute)
            }
            XCTAssertEqual(routes[0], routes[1])
        }
    }

    // spec[verify ui.action.primary]
    func testHarnessMenuUsesTheSameCommandsInThePanelAndReplay() throws {
        let store = PoolStore(environment: [
            "VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString,
            "VAPOR_BROWSER_URL": "http://127.0.0.1:7846",
            "VAPOR_MAC_LOG_PATH": "/dev/null",
        ], allowConnections: false)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.localBrowserPath = "/fixture/browser"
        var row = AccountRecord(id: "claude:work", label: "Work", provider: .claude, readiness: .ready)
        store.state.accounts = [row]
        let menu = try XCTUnwrap(SnapshotRenderer.harnessMenu(store: store).activeMenu)
        XCTAssertEqual(menu.id, "account.\(row.hostIdentity)")
        XCTAssertEqual(menu.items.map(\.title), ["Use any Claude login", "Sign in to claude.ai…", "Pause routing", "Remove login"])
        XCTAssertTrue(menu.items.allSatisfy { $0.subtitle == nil })
        XCTAssertEqual(menu.items.map(\.detail), [nil, nil, nil, nil])
        XCTAssertEqual(menu.items.filter(\.isDestructive).map(\.title), ["Remove login"])
        XCTAssertEqual(menu.items.filter(\.isDividerBefore).map(\.title), ["Remove login"])

        var actions: [HarnessMenu.Action] = []
        func commands(settings: Bool = false) -> [VaporMenuItem] {
            store.state.accounts = [row]
            let target = AccountActionTarget(row: row, origin: store.connectionMode, hosts: [])
            return HarnessMenu.items(for: target, in: store, showsBrowserSettings: settings) { actions.append($0) }
        }
        let items = commands()
        XCTAssertEqual(items.map(\.id), menu.items.map(\.id))
        XCTAssertEqual(items.map(\.title), menu.items.map(\.title))
        XCTAssertTrue(actions.isEmpty)
        items.forEach { $0.action() }
        guard actions.count == 4, case .compose = actions[0], case .signIn = actions[1],
              case .routing(hold: true) = actions[2], case .remove = actions[3] else {
            return XCTFail("Each menu label must issue its own command once.")
        }
        XCTAssertFalse(commands(settings: true).contains { $0.title == "Sign in to claude.ai…" })
        store.localBrowserPath = nil
        XCTAssertFalse(commands().contains { $0.title == "Sign in to claude.ai…" })
        store.localBrowserPath = "/fixture/browser"
        row.readiness = .held(reason: "Paused")
        let held = commands()
        XCTAssertEqual(held.map(\.title), ["Sign in to claude.ai…", "Resume routing", "Remove login"])
        actions = []
        held.first { $0.title == "Resume routing" }?.action()
        guard actions.count == 1, case .routing(hold: false) = actions.first else {
            return XCTFail("Resume must release the hold.")
        }
        row.readiness = .ready
        store.nowSecs = 1_000
        row.usage = UsageSnapshot(observedAtSecs: 999, fiveHour: nil,
            weekly: QuotaWindow(used: 10_000, resetsAtSecs: 2_000, windowSecs: 604_800))
        actions = []
        let local = commands()
        XCTAssertEqual(local.map(\.title), ["Sign in to claude.ai…", "Check for reset", "Pause routing", "Remove login"])
        local.first { $0.title == "Check for reset" }?.action()
        guard actions.count == 1, case .reset(via: nil) = actions.first else {
            return XCTFail("A local reset must stay on this Mac.")
        }

        row = AccountRecord(id: "other", label: "Other (local)", provider: .codex, readiness: .ready)
        let codex = commands()
        XCTAssertEqual(codex.map(\.title), ["Use any Codex login", "Pause routing", "Remove login"])
        XCTAssertEqual(codex.map(\.subtitle), [nil, nil, "CLI"])
        XCTAssertEqual(codex.map(\.detail), [nil, nil, nil])

        row = AccountRecord(id: "other", label: "Other (local)", provider: .antigravity, readiness: .ready)
        actions = []
        let agy = commands()
        XCTAssertEqual(agy.map(\.title), ["Use any Antigravity login", "Sign in to Google…", "Pause routing", "Remove login"])
        XCTAssertEqual(agy.map(\.subtitle), [nil, nil, nil, "CLI"])
        XCTAssertEqual(agy.map(\.detail), [nil, nil, nil, nil])
        agy.first { $0.title == "Sign in to Google…" }?.action()
        guard actions.count == 1, case .signIn = actions.first else {
            return XCTFail("Google sign-in must open the selected login.")
        }
        row = AccountRecord(id: "custom", label: "Custom", provider: .unknown("custom"), readiness: .ready)
        XCTAssertEqual(commands().map(\.title), ["Pause routing", "Remove login"])
    }

    // spec[verify ui.action.primary]
    func testResetMenuDistinguishesLocalAndPeerActions() throws {
        let (store, session, initial) = fixture()
        defer { session.invalidateAndCancel() }
        store.localBrowserPath = "/fixture/browser"
        store.nowSecs = 1_000
        store.state.hosts = ["studio", "travel"].map {
            HostSummary(hostId: $0, name: $0, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        var row = initial.row
        row.usage = UsageSnapshot(observedAtSecs: 999, fiveHour: nil,
            weekly: QuotaWindow(used: 10_000, resetsAtSecs: 2_000, windowSecs: 604_800), earnedResetAvailable: false)
        var peer = row
        peer.hostId = "travel"
        var actions: [HarnessMenu.Action] = []
        func commands() -> [VaporMenuItem] {
            let target = AccountActionTarget(row: row, origin: store.connectionMode, hosts: store.state.hosts)
            return HarnessMenu.items(for: target, in: store) { actions.append($0) }
        }
        store.state.accounts = [row]
        XCTAssertEqual(commands().map(\.title), ["Pause routing", "Remove login"])
        store.state.accounts.append(peer)
        XCTAssertEqual(commands().map(\.title), ["Check reset via travel", "Pause routing", "Remove login"])
        store.state.accounts[1].usage = UsageSnapshot(observedAtSecs: 999, fiveHour: nil, weekly: nil, earnedResetAvailable: true)
        let claim = commands()
        XCTAssertEqual(claim.map(\.title), ["Claim reset via travel", "Pause routing", "Remove login"])
        store.state.accounts.removeLast()
        claim.first?.action()
        guard actions.count == 1, case let .reset(via: peer?) = actions.first else {
            return XCTFail("The relay reset needs a peer.")
        }
        XCTAssertEqual(peer.hostID, "travel")
        XCTAssertEqual(peer.row.id, row.id)
        XCTAssertNil(peer.current(in: store.state, mode: store.connectionMode, sibling: true))
    }

    // spec[verify ui.action.primary]
    func testSwitchingMacWaitsForPermissionToLeaveTheEditor() throws {
        enum Action: CaseIterable { case page, host, account }
        enum Outcome: CaseIterable { case discard, keep, gone }
        for action in Action.allCases {
            for outcome in Outcome.allCases {
                let (store, session, _) = fixture()
                defer { session.invalidateAndCancel() }
                store.state.hosts = ["laptop", "studio"].map {
                    HostSummary(hostId: $0, name: $0, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
                }
                let start: String? = action == .account ? nil : "laptop"
                store.selectHost(start)
                store.selectedProvider = .codex
                let model = MainWindowModel(defaults: nil)
                model.hasMissionInput = true
                model.showsMissions = true
                let url = try XCTUnwrap(URL(string: "vapor://workspace/page?id=forum&plugin_id=%40vapor%2Fforum&host_id=studio"))
                let handoff = WorkspacePageHandoff(link: try XCTUnwrap(WorkspacePageLink(url)), mode: relay)
                switch action {
                case .page: model.request(.page(handoff), store: store)
                case .host: model.request(.host("studio"), store: store)
                case .account:
                    let target = AccountActionTarget(row: store.state.accounts[0], origin: relay, hosts: store.state.hosts)
                    model.request(.compose(target), store: store)
                }
                XCTAssertEqual(store.state.selectedHostId, start)
                XCTAssertNil(store.workspacePageHandoff)
                XCTAssertEqual(store.selectedProvider, .codex)
                let request = try XCTUnwrap(model.pendingNavigation)
                if outcome == .keep { model.pendingNavigation = nil }
                if outcome == .gone {
                    if action == .account { store.state.accounts = [] } else { store.state.hosts.removeLast() }
                }
                model.leaveMission(request, store: store)
                XCTAssertEqual(store.state.selectedHostId, outcome == .discard ? "studio" : start)
                XCTAssertEqual(store.workspacePageHandoff, outcome == .discard && action == .page ? handoff : nil)
                XCTAssertEqual(store.selectedProvider, outcome == .discard && action == .account ? .claude : .codex)
                XCTAssertEqual(model.hasMissionInput, outcome != .discard)
                if outcome != .discard { XCTAssertTrue(model.showsMissions) }
                if outcome == .discard && action == .page { XCTAssertEqual(model.pane, .forum) }
                if outcome == .discard && action == .account { XCTAssertEqual(model.pane, .newSession) }
            }
        }
    }

    // spec[verify ui.action.primary] spec[verify vapor-pro.enforce.server]
    func testHoldPaymentErrorCannotDisconnectTheNewLocalPool() async throws {
        let (store, session, target) = fixture()
        defer { session.invalidateAndCancel() }
        let local = AccountRecord(id: "local", label: "Local", provider: .codex, readiness: .ready)
        var current: HarnessReply?
        var second: Task<Void, Never>?
        HarnessReply.next = { first in
            XCTAssertEqual(first.request.url?.lastPathComponent, "hold")
            store.connectionModeOverride = .local(.defaultLocal)
            store.state.hosts = []
            store.state.accounts = [local]
            let next = AccountActionTarget(row: local, origin: store.connectionMode, hosts: [])
            HarnessReply.next = { latest in
                current = latest
                store.errorMessage = "Local"
                first.answer(402)
            }
            second = Task {
                await store.updateRouting(next, hold: true)
                if current == nil { first.answer(500) }
            }
        }
        await store.updateRouting(target, hold: true)
        let pending = try XCTUnwrap(current)
        XCTAssertTrue(store.isBusy)
        XCTAssertFalse(store.state.subscriptionRequired)
        XCTAssertNil(store.state.upgradeURL)
        XCTAssertEqual(store.state.accounts, [local])
        XCTAssertEqual(store.errorMessage, "Local")
        pending.answer(200)
        await second?.value
        XCTAssertFalse(store.isBusy)
    }

    // spec[verify ui.action.primary]
    func testUnholdAndResetIgnoreLateRepliesAfterReturningToTheSameRelay() async {
        for status in [401, 402, 500, 200] {
            let (store, session, target) = fixture(held: true)
            defer {
                HarnessReply.next = nil
                session.invalidateAndCancel()
            }
            HarnessReply.next = { [relay] reply in
                XCTAssertEqual(reply.request.url?.lastPathComponent, status == 401 ? "unhold" : "claim-reset")
                store.connectionModeOverride = .local(.defaultLocal)
                store.connectionModeOverride = relay
                store.showNotice(VaporNotice(tone: .error, message: "Current"))
                reply.answer(status)
            }
            if status == 401 { await store.updateRouting(target, hold: false) }
            else { await store.claimReset(target) }
            XCTAssertNil(HarnessReply.next)
            XCTAssertFalse(store.state.subscriptionRequired)
            XCTAssertEqual(store.notice?.message, "Current")
            XCTAssertEqual(store.errorMessage, "Current")
            XCTAssertFalse(store.isBusy)
        }
    }

    // spec[verify ui.action.primary] spec[verify vapor-pro.enforce.server]
    func testExplicitReconnectInvalidatesResetButCurrentPaymentFailureTakesEffect() async {
        let (store, session, target) = fixture()
        defer { session.invalidateAndCancel() }
        HarnessReply.next = { reply in
            store.reconnect()
            Self.publish(target.row, to: store)
            reply.answer(200)
        }
        await store.claimReset(target)
        XCTAssertNil(store.notice)
        HarnessReply.next = { $0.answer(402) }
        await store.updateRouting(target, hold: true)
        XCTAssertTrue(store.state.subscriptionRequired)
        XCTAssertEqual(store.state.upgradeURL?.absoluteString, "https://example.invalid/upgrade")
        XCTAssertEqual(store.errorMessage, "From relay")
        XCTAssertFalse(store.isBusy)
    }

    // spec[verify ui.action.primary] spec[verify vapor-pro.enforce.server]
    func testRemoveCannotOfferForceOrReportAccessFailureAfterReconnect() async {
        for status in [409, 401, 402] {
            let (store, session, target) = fixture()
            defer { session.invalidateAndCancel() }
            HarnessReply.next = { reply in
                XCTAssertEqual(reply.request.httpMethod, "DELETE")
                store.reconnect()
                Self.publish(target.row, to: store)
                store.errorMessage = "Current"
                reply.answer(status)
            }
            let active = await store.removeAccount(target)
            XCTAssertNil(active)
            XCTAssertFalse(store.state.subscriptionRequired)
            XCTAssertEqual(store.errorMessage, "Current")
            XCTAssertFalse(store.isBusy)
        }
    }

    // spec[verify ui.action.primary]
    func testIssuedForceConfirmationExpiresAcrossAnIdenticalReconnect() async {
        let (store, session, target) = fixture()
        defer { session.invalidateAndCancel() }
        let isCurrent = store.harnessReplyCheck(.init(target: target, peer: nil))
        HarnessReply.next = { $0.answer(409) }
        let active = await store.removeAccount(target)
        XCTAssertEqual(active, 2)
        XCTAssertTrue(isCurrent())
        store.reconnect()
        Self.publish(target.row, to: store)
        XCTAssertNotNil(target.current(in: store.state, mode: store.connectionMode))
        XCTAssertFalse(isCurrent())
        let fresh = store.harnessReplyCheck(.init(target: target, peer: nil))
        XCTAssertTrue(fresh())
    }

    // spec[verify ui.action.primary]
    func testAddSkipsTheProbeAndDiscardsLateErrorsAfterSwitchingBack() async {
        for status in [200, 401, 402] {
            let (store, session, _) = fixture()
            defer { session.invalidateAndCancel() }
            store.connectionModeOverride = .local(.defaultLocal)
            let local = AccountRecord(id: "local", label: "Local", provider: .codex, readiness: .ready)
            HarnessReply.next = { [relay] reply in
                XCTAssertEqual(reply.request.url?.lastPathComponent, "accounts")
                store.connectionModeOverride = relay
                store.connectionModeOverride = .local(.defaultLocal)
                store.errorMessage = "Current"
                reply.answer(status)
            }
            let added = await store.addAccount(record: local)
            XCTAssertFalse(added)
            XCTAssertFalse(store.state.subscriptionRequired)
            XCTAssertEqual(store.errorMessage, "Current")
            XCTAssertFalse(store.isBusy)
        }
    }

    // spec[verify ui.action.primary]
    func testAddRechecksTheSameLocalHostAfterTheProbe() async {
        for replace in [false, true] {
            let (store, session, _) = fixture()
            defer { session.invalidateAndCancel() }
            store.connectionModeOverride = .local(.defaultLocal)
            let local = AccountRecord(id: "local", label: "Local", provider: .codex, readiness: .ready)
            func host(_ id: String) -> HostSummary {
                HostSummary(hostId: id, name: "Local", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
            }
            store.state.hosts = [host("café")]
            var probes = 0
            HarnessReply.next = { reply in
                HarnessReply.next = { probe in
                    XCTAssertEqual(probe.request.url?.lastPathComponent, "probe")
                    probes += 1
                    if replace { store.state.hosts = [host("cafe\u{301}")] }
                    probe.answer(200)
                }
                reply.answer(200)
            }
            let added = await store.addAccount(record: local)
            XCTAssertEqual(probes, 1)
            XCTAssertEqual(added, !replace)
            XCTAssertFalse(store.isBusy)
        }
    }
}
