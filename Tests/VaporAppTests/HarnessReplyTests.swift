// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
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
        store.state.accounts = [row]
        return (store, session, AccountActionTarget(row: row, origin: relay, hosts: []))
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
            store.state.accounts = [target.row]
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
                store.state.accounts = [target.row]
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
        store.state.accounts = [target.row]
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
