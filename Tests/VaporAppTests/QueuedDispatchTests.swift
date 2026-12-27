// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import VaporMacCore
import VaporUI
@testable import VaporApp

/// Answers `/v1/dispatch` through the relay with a launching task, or refuses it.
private final class QueuedDispatchProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var succeeds = true
        private var dispatches = 0
        private var metadataCode = 404
        var metadataStatus: Int {
            get { lock.withLock { metadataCode } }
            set { lock.withLock { metadataCode = newValue } }
        }
        private var denialCode: Int?
        var denial: Int? {
            get { lock.withLock { denialCode } }
            set { lock.withLock { denialCode = newValue } }
        }
        func reset(succeeds: Bool) { lock.withLock { self.succeeds = succeeds; dispatches = 0; denialCode = nil; metadataCode = 404 } }
        func setSucceeds(_ value: Bool) { lock.withLock { succeeds = value } }
        func next() -> (ok: Bool, n: Int)? {
            lock.withLock { dispatches += 1; return (succeeds, dispatches) }
        }
        var dispatchCount: Int { lock.withLock { dispatches } }
    }
    static let fixture = Fixture()
    @MainActor static var beforeMetadataReply: (@MainActor () -> Void)?
    @MainActor static var beforeDispatchReply: (@MainActor () async -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        var status = path.hasSuffix("/v2/meta") ? Self.fixture.metadataStatus : 500
        if path == "/api/relay/v1/tasks", let denial = Self.fixture.denial { status = denial }
        var body = Data(#"{"error":"rex is not running"}"#.utf8)
        if path == "/api/relay/v1/dispatch", let (ok, n) = Self.fixture.next(), ok {
            status = 200
            body = Data("""
            {"task":{"id":"task-\(n)","prompt":"fix the flaky test","title":"fix-flaky","provider":"claude",
            "cwd":"/src/vapor","project":"vapor","rex_session":"vapor","rex_window":"main","state":"launching",
            "headline":"Launching in vapor/main","created_at_secs":\(UInt64(Date().timeIntervalSince1970)),
            "updated_at_secs":\(UInt64(Date().timeIntervalSince1970)),"host_id":"host_this_mac"}}
            """.utf8)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        let data = body
        let respond: @Sendable () -> Void = {
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if path.hasSuffix("/v2/meta") {
            Task { @MainActor in
                Self.beforeMetadataReply?()
                respond()
            }
        } else if path == "/api/relay/v1/dispatch" {
            Task { @MainActor in
                await Self.beforeDispatchReply?()
                respond()
            }
        } else {
            respond()
        }
    }
    override func stopLoading() {}
}

final class QueuedDispatchTests: XCTestCase {
    // spec[verify ui.action.primary] spec[verify ui.action.check-before-repeat]
    func testRecoveryOffersOnlyReadOrEditInTheListAndNamesTheDestinationBeforeRepeating() {
        let local = RelayConnectionMode.local(.defaultLocal)
        let relay = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")
        let host = HostSummary(hostId: "mac", name: "Studio", online: true, lastSeenSecs: 1,
                               projectCount: 0, activeTasks: 0)
        let state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [host])
        func row(_ reason: PendingDispatch.FailureCause, launch: String? = nil, host: String? = "mac",
                 on mode: RelayConnectionMode? = nil) -> PendingDispatch {
            PendingDispatch(prompt: "Test", composerText: "Test", project: nil, provider: nil, route: .init(),
                            hostId: host, launchID: launch, connection: mode?.connectionKey,
                            createdAtSecs: 1, phase: .failed("No reply", reason))
        }
        let receipt = row(.unconfirmed, launch: String(repeating: "a", count: 32), on: local)
        let check = PendingDispatchActions(receipt, connection: local, state: state, canEdit: true)
        XCTAssertEqual(check.recovery, .checkLaunch)
        XCTAssertEqual(check.primary, .checkLaunch)
        XCTAssertEqual(check.inline, .checkLaunch)
        XCTAssertEqual(check.detailOrder, [.recover(.checkLaunch), .editDraft])
        XCTAssertNil(check.repeatWarning)
        let malformed = PendingDispatch(prompt: "Test", composerText: "Test", project: nil, provider: nil,
                                        hostId: "mac", launchID: receipt.launchID, connection: local.connectionKey,
                                        createdAtSecs: 1, phase: .failed("No reply", .unconfirmed))
        XCTAssertNil(PendingDispatchActions(malformed, connection: local, state: state, canEdit: true).recovery)
        let timedOut = row(.timedOut, on: relay)
        let edit = PendingDispatchActions(timedOut, connection: relay, state: state, canEdit: true)
        XCTAssertEqual(edit.recovery, .sendAgain)
        XCTAssertEqual(edit.primary, .editDraft)
        XCTAssertEqual(edit.inline, .editDraft)
        XCTAssertEqual(edit.detailOrder, [.editDraft, .recover(.sendAgain)])
        XCTAssertTrue(edit.destination?.contains(host.name) == true)
        XCTAssertTrue(edit.repeatWarning?.contains(host.name) == true)
        XCTAssertTrue(edit.repeatWarning?.contains("second session") == true)
        XCTAssertTrue(edit.repeatWarning?.contains("fuel") == true)
        for connection in [ConnectionState.disconnected, .connecting, .reconnecting(attempt: 1, nextRetrySecs: 1),
                           .connected(hasInitialSnapshot: false)] {
            let stale = PoolState(connection: connection, hosts: [host])
            let actions = PendingDispatchActions(timedOut, connection: relay, state: stale, canEdit: true)
            XCTAssertNil(actions.recovery)
            XCTAssertNil(actions.repeatWarning)
            XCTAssertEqual(actions.inline, .editDraft)
            XCTAssertEqual(actions.detailOrder, [.editDraft])
        }
        let restricted = PoolState(connection: state.connection, hosts: [host], subscriptionRequired: true)
        XCTAssertNil(PendingDispatchActions(timedOut, connection: relay, state: restricted, canEdit: true).recovery)
        let occupied = PendingDispatchActions(timedOut, connection: relay, state: state, canEdit: false)
        XCTAssertNil(occupied.primary)
        XCTAssertEqual(occupied.inline, .details)
        let refused = PendingDispatchActions(row(.refused, on: local), connection: local, state: state, canEdit: true)
        XCTAssertEqual(refused.recovery, .retry)
        XCTAssertEqual(refused.detailOrder, [.editDraft, .recover(.retry)])
        XCTAssertNotEqual(refused.inline, .sendAgain)
        for attempt in [row(.timedOut), row(.timedOut, host: nil, on: relay), row(.timedOut, host: "gone", on: relay), receipt] {
            let actions = PendingDispatchActions(attempt, connection: relay, state: state, canEdit: true)
            XCTAssertNil(actions.recovery)
            XCTAssertNil(actions.destination)
            XCTAssertNotEqual(actions.primary, .checkLaunch)
        }
    }

    // spec[verify ui.action.primary] spec[verify ui.action.check-before-repeat]
    func testOnlyLocalProviderReceiptsOfferCheckLaunchAfterReopening() throws {
        let local = RelayConnectionMode.local(.defaultLocal)
        let state = PoolState(connection: .connected(hasInitialSnapshot: true))
        func row(_ provider: ProviderKind?, route: SessionModelPreference? = nil, host: String? = "studio",
                 launch: String = "0123456789abcdef0123456789abcdef",
                 on mode: RelayConnectionMode? = .local(.defaultLocal)) -> PendingDispatch {
            PendingDispatch(prompt: "Test", composerText: "Test", project: nil, provider: provider, route: route,
                            hostId: host, launchID: launch, connection: mode?.connectionKey,
                            createdAtSecs: 1, phase: .failed("No reply", .unconfirmed))
        }
        for provider in [ProviderKind.claude, .codex, .antigravity] {
            let bytes = try PendingDispatchFile.encode([row(provider)])
            let restored = try XCTUnwrap(PendingDispatchFile.decode(bytes)?.first)
            for canEdit in [true, false] {
                let actions = PendingDispatchActions(restored, connection: local, state: state, canEdit: canEdit)
                XCTAssertEqual(actions.destination, "this Mac")
                XCTAssertEqual(actions.recovery, .checkLaunch)
                XCTAssertEqual(actions.inline, .checkLaunch)
                XCTAssertEqual(actions.detailOrder, [.recover(.checkLaunch), .editDraft])
                XCTAssertNil(actions.repeatWarning)
            }
        }
        let relay = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")
        for invalid in [row(nil), row(.unknown("future")), row(.codex, route: .init()),
                        row(.claude, host: nil), row(.claude, host: " "), row(.claude, launch: ""),
                        row(.codex, launch: "short"), row(.codex, launch: String(repeating: "Z", count: 32)),
                        row(.antigravity, on: nil), row(.antigravity, on: relay)] {
            let actions = PendingDispatchActions(invalid, connection: local, state: state, canEdit: true)
            XCTAssertNil(actions.recovery)
            XCTAssertNil(actions.destination)
            XCTAssertNotEqual(actions.inline, .checkLaunch)
        }
    }

    @MainActor
    func testReusingAPromptKeepsThePreviousAttachmentsAndSelectsTheCorrectClient() {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        let model = MainWindowModel(defaults: nil)
        let file = ComposerAttachment(kind: .image, path: "/tmp/example.png")
        let prompt = store.dispatchPrompt
        store.composerAttachments = [file]
        store.selectedProvider = .codex
        let task = TaskRecord(id: "reuse", prompt: prompt, title: "", provider: .antigravity, cwd: "/test",
                              project: "test", rexSession: "sample", state: .exited, headline: "",
                              createdAtSecs: 9, updatedAtSecs: 10, hostId: "host_this_mac")
        let editor = UUID()
        store.currentDraft.compositionChanged(editor, active: true)
        SessionActions.dispatchAgain(task, store: store, model: model)
        XCTAssertEqual(store.selectedProvider, .codex)
        XCTAssertEqual(store.composerAttachments, [file])
        store.currentDraft.compositionChanged(editor, active: false)
        let document = store.currentDraft.editorState.documentID
        SessionActions.dispatchAgain(task, store: store, model: model)
        XCTAssertNotEqual(store.currentDraft.editorState.documentID, document)
        XCTAssertEqual(store.selectedProvider, .antigravity)
        XCTAssertEqual(store.dispatchPrompt, prompt)
        XCTAssertTrue(store.composerAttachments.isEmpty)
        store.currentDraft.recoverClearedDraft()
        XCTAssertEqual(store.dispatchPrompt, prompt)
        XCTAssertEqual(store.composerAttachments, [file])
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
    }

    func testPromptsToReviewStayOutOfWorkingAndClosed() {
        let sent = PendingDispatch(prompt: "Update", composerText: "Update", project: nil, provider: .codex,
                                   hostId: "studio", createdAtSecs: 10)
        let failed = PendingDispatch.FailureCause.allCases.map { reason in
            PendingDispatch(prompt: "Review", composerText: "Review", project: nil, provider: .codex,
                            hostId: "studio", createdAtSecs: 11, phase: .failed("No answer", reason))
        }
        let ledger = PendingDispatchLedger()
        var groups = TaskGroups()
        let task = TaskRecord(id: "task", prompt: "Build", title: "", provider: .codex, cwd: "/test",
                              project: "test", rexSession: "sample", state: .working, headline: "",
                              createdAtSecs: 9, updatedAtSecs: 10, hostId: "studio")
        groups.working = [task]
        let rows = SessionListSection.visible([.needsYou, .working, .ready], groups: groups,
                                              pending: failed + [sent], ledger: ledger)
        XCTAssertEqual(rows.map(\.id), ["review", "working"])
        XCTAssertEqual(rows.map(\.title), ["Prompts to review · \(failed.count)", "Working · 2"])
        XCTAssertEqual(rows.map { $0.items.map(\.id) }, [failed.map(\.id), [sent.id, task.hostIdentity]])
        let reviewOnly = SessionListSection.visible([.working], groups: TaskGroups(), pending: [failed[0]], ledger: ledger)
        XCTAssertEqual(reviewOnly.map(\.title), ["Prompts to review"])
        XCTAssertTrue(SessionListSection.visible([.done], groups: groups, pending: failed + [sent], ledger: ledger).isEmpty)
    }

    @MainActor
    // spec[verify ui.action.check-before-repeat]
    func testAStaleRecoveryActionCannotResendEditOrDiscardAQueuedAttempt() async throws {
        let (store, session) = makeStore(succeeds: false)
        defer { session.invalidateAndCancel() }
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        let queued = try XCTUnwrap(store.pendingDispatches.requeue(row.id, nowSecs: row.sentAtSecs + 1))
        XCTAssertFalse(store.editFailedDispatch(row.id))
        store.dismissPendingDispatch(row.id)
        XCTAssertEqual(store.pendingDispatches.pending, [queued])
        store.pendingDispatches.fail(row.id, message: "Unknown", cause: .unconfirmed)
        await store.retryDispatch(row)
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
        XCTAssertEqual(store.pendingDispatches.pending.first?.failureCause, .unconfirmed)
        XCTAssertEqual(store.dispatchPrompt, "")
    }

    // spec[verify writing.send.draft-only] spec[verify ui.action.check-before-repeat]
    @MainActor
    func testModelLookupDenialAppliesOnlyToItsRelayVisitAndKeepsTheUnsentPrompt() async throws {
        enum Visit: CaseIterable { case current, writing, replaced, lostAccess }
        for status in [401, 402, 403] {
            for visit in Visit.allCases {
                let (store, session) = makeStore(succeeds: true)
                defer {
                    QueuedDispatchProtocol.beforeMetadataReply = nil
                    session.invalidateAndCancel()
                }
                let host = try XCTUnwrap(store.state.hosts.first?.hostId)
                store.selectHost(host)
                store.sessionsLoaded = true
                let prompt = store.dispatchPrompt
                store.modelPreference = .init(choice: .astra)
                QueuedDispatchProtocol.fixture.metadataStatus = status
                let denial = try JSONDecoder().decode(SurfaceFrame.self, from: Data(
                    #"{"kind":"http","sequence":1,"status":402,"resource":"events","body":null}"#.utf8))
                QueuedDispatchProtocol.beforeMetadataReply = {
                    switch visit {
                    case .current: break
                    case .writing: store.dispatchPrompt = "new draft"
                    case .lostAccess: store.receive(denial)
                    case .replaced:
                        let previous = store.state
                        store.reconnect()
                        store.state = previous
                        store.sessionsLoaded = true
                    }
                }
                await store.dispatchTask()
                let denied = visit == .lostAccess || (visit != .replaced && status != 403)
                XCTAssertEqual(store.state.subscriptionRequired, visit == .lostAccess || (denied && status == 402))
                XCTAssertEqual(store.state.hosts.isEmpty, denied)
                XCTAssertEqual(store.sessionsLoaded, !denied)
                XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
                XCTAssertNil(store.refreshTasksTask)
                XCTAssertNil(store.lastDispatch)
                if visit == .current {
                    XCTAssertEqual(store.dispatchPrompt, prompt)
                    XCTAssertTrue(store.pendingDispatches.isEmpty)
                } else {
                    XCTAssertEqual(store.dispatchPrompt, visit == .writing ? "new draft" : "")
                    let row = store.pendingDispatches.pending.first
                    XCTAssertEqual(row?.composerText, prompt)
                    XCTAssertEqual(row?.route?.choice, .astra)
                    XCTAssertEqual(row?.failureCause, .refused)
                }
            }
        }
    }

    @MainActor
    func testHostListExpiringDuringModelLookupCannotLaunchThePrompt() async throws {
        let (store, session) = makeStore(succeeds: true)
        defer { QueuedDispatchProtocol.beforeMetadataReply = nil; session.invalidateAndCancel() }
        let prompt = store.dispatchPrompt
        store.state.selectedHostId = try XCTUnwrap(store.state.hosts.first?.hostId)
        XCTAssertTrue(DispatchBar.canDispatch(store))
        QueuedDispatchProtocol.beforeMetadataReply = { store.state.awaitingHosts = true }
        await store.dispatchTask()
        XCTAssertTrue(store.state.awaitingHosts)
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
        let item = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertTrue(item.isFailed)
        XCTAssertEqual(item.composerText, prompt)
    }

    // spec[verify ui.action.primary] spec[verify writing.send.draft-only]
    @MainActor
    func testAutoWaitsForAMacOnlyWhenTheRelayConfirmsAllAreOffline() async throws {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        let online = try XCTUnwrap(store.state.hosts.first)
        let offline = ["studio", "laptop"].map {
            HostSummary(hostId: $0, name: $0, online: false, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        let prompt = store.dispatchPrompt
        for hosts in [offline, []] {
            PoolReducer.setHosts(state: &store.state, hosts: hosts)
            let reason = DispatchBar.sendDisabledReason(store)
            XCTAssertTrue(reason?.contains("Open Vapor") == true)
            store.state.awaitingHosts = true
            XCTAssertTrue(DispatchBar.canDispatch(store), "A cached list cannot rule out relay discovery.")
        }
        PoolReducer.setHosts(state: &store.state, hosts: [])
        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, prompt)
        PoolReducer.setHosts(state: &store.state, hosts: offline + [online])
        XCTAssertTrue(DispatchBar.canDispatch(store))
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testRelayLosingItsLastMacDuringSaveKeepsTheUnsentPrompt() async {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        store.state.hosts.append(HostSummary(hostId: "studio", name: "Studio", online: true,
                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 0))
        XCTAssertNil(store.promptRoute.host)
        let prompt = store.dispatchPrompt
        let row = PendingDispatch(prompt: prompt, composerText: prompt, project: nil, provider: nil,
                                  hostId: nil, connection: store.connectionMode.connectionKey, createdAtSecs: store.nowSecs)
        let save = store.enqueueForSending(row)
        PoolReducer.setHosts(state: &store.state, hosts: [])
        let saved = await store.finishSaving(save)
        XCTAssertNil(saved)
        XCTAssertEqual(store.dispatchPrompt, prompt)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
    }

    @MainActor
    func testSendRequiresOneLiveSelectedMacEvenWithoutFiles() async throws {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        let online = try XCTUnwrap(store.state.hosts.first)
        store.state.selectedHostId = online.hostId
        store.selectedProvider = .codex
        let prompt = store.dispatchPrompt
        let offline = HostSummary(hostId: online.hostId, name: "Studio", online: false,
                                  lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        for hosts in [[online], [offline], [online, online], []] {
            store.state.hosts = hosts
            store.state.awaitingHosts = hosts.count == 1 && hosts[0].online
            XCTAssertFalse(DispatchBar.canDispatch(store))
            await store.dispatchTask()
            XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
            XCTAssertEqual(store.dispatchPrompt, prompt)
            XCTAssertEqual(store.selectedProvider, .codex)
            XCTAssertTrue(store.pendingDispatches.pending.isEmpty)
        }
        store.state.hosts = [online]
        XCTAssertTrue(DispatchBar.canDispatch(store))
        await store.dispatchTask()
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
    }

    @MainActor
    // spec[verify ui.action.check-before-repeat]
    func testRepeatNeedsTheExactFailedDraftAndOneCurrentOnlineMac() async {
        let (store, session) = makeStore(succeeds: false)
        defer { session.invalidateAndCancel() }
        let mode = store.connectionMode
        let id = "caf\u{e9}", other = "cafe\u{301}"
        func host(_ id: String, _ name: String, online: Bool = true) -> HostSummary {
            HostSummary(hostId: id, name: name, online: online, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        func failed(_ host: String, _ text: String) -> PendingDispatch {
            PendingDispatch(id: "dispatch-retry", prompt: text, composerText: text, project: nil, provider: nil,
                            hostId: host, connection: mode.connectionKey, createdAtSecs: 10, phase: .failed("No reply", .timedOut))
        }
        let failedRow = failed(id, id)
        store.pendingDispatches.enqueue(failedRow)
        let original = store.dispatchPrompt
        let studio = host(id, "Studio"), second = host(other, "Second")
        let connected = ConnectionState.connected(hasInitialSnapshot: true)
        let states = [
            PoolState(connection: connected, hosts: [second]),
            PoolState(connection: connected, hosts: [studio, studio]),
            PoolState(connection: connected, hosts: [host(id, "Studio", online: false), second]),
            PoolState(connection: connected, hosts: []),
            PoolState(connection: .reconnecting(attempt: 1, nextRetrySecs: 1), hosts: [studio]),
            PoolState(connection: connected, hosts: [studio], subscriptionRequired: true),
        ]
        for state in states {
            store.state = state
            let actions = PendingDispatchActions(failedRow, connection: mode, state: state, canEdit: true)
            XCTAssertNil(actions.recovery)
            XCTAssertNil(actions.repeatWarning)
            XCTAssertEqual(actions.inline, .editDraft)
            await store.retryDispatch(failedRow)
            XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
            XCTAssertEqual(store.visiblePendingDispatches, [failedRow])
            XCTAssertEqual(store.dispatchPrompt, original)
        }
        store.state = PoolState(connection: connected, hosts: [second, studio])
        store.state.awaitingHosts = true
        let waiting = PendingDispatchActions(failedRow, connection: mode, state: store.state, canEdit: true)
        XCTAssertNil(waiting.recovery)
        await store.retryDispatch(failedRow)
        store.state.awaitingHosts = false
        await store.retryDispatch(failed(other, id))
        await store.retryDispatch(failed(id, other))
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
        XCTAssertEqual(store.visiblePendingDispatches, [failedRow])
        let ready = PendingDispatchActions(failedRow, connection: mode, state: store.state, canEdit: true)
        XCTAssertEqual(ready.destination, "Studio (\(id))")
        XCTAssertEqual(ready.recovery, .sendAgain)
        await store.retryDispatch(failedRow)
        await store.refreshTasksTask?.value
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
        XCTAssertEqual(store.dispatchPrompt, original)
    }

    @MainActor
    func testAPromptWithoutARecordedConnectionCannotSendOnTheCurrentOne() async {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        let row = PendingDispatch(prompt: "Recovered", composerText: "Recovered", project: nil, provider: .codex,
                                  hostId: nil, createdAtSecs: 10, phase: .failed("Interrupted", .interrupted))
        store.pendingDispatches.enqueue(row)
        await store.retryDispatch(row)
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
        XCTAssertEqual(store.visiblePendingDispatches, [row])
        store.dismissPendingDispatch(row.id)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
    }

    // spec[verify ui.action.check-before-repeat]
    @MainActor
    func testAcceptedLaunchAfterRelayDenialSettlesTheDraftWithoutRestoringTheSession() async throws {
        for status in [401, 402, 403] {
            let (store, session) = makeStore(succeeds: true)
            defer {
                QueuedDispatchProtocol.beforeDispatchReply = nil
                session.invalidateAndCancel()
            }
            store.sessionsLoaded = true
            let denial = try JSONDecoder().decode(SurfaceFrame.self, from: Data(
                #"{"kind":"http","sequence":1,"status":\#(status),"resource":"events","body":null}"#.utf8))
            QueuedDispatchProtocol.beforeDispatchReply = { store.receive(denial) }

            await store.dispatchAndWaitForRefresh()

            XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
            XCTAssertTrue(store.pendingDispatches.isEmpty, "An accepted prompt must never offer Retry.")
            XCTAssertTrue(store.dispatchPrompt.isEmpty)
            XCTAssertFalse(store.sessionsLoaded)
            XCTAssertTrue(store.state.tasks.isEmpty, "A late launch reply republished a session after \(status).")
            XCTAssertNil(store.lastDispatch)
            XCTAssertNil(store.refreshTasksTask)
        }
    }

    // spec[verify ui.action.check-before-repeat]
    @MainActor
    func testAnUnconfirmedDispatchDoesNotRefreshAfterTheRelayDeniesAccess() async throws {
        for status in [401, 402, 403, nil] as [Int?] {
            let (store, session) = makeStore(succeeds: true)
            defer {
                QueuedDispatchProtocol.beforeDispatchReply = nil
                session.invalidateAndCancel()
            }
            // The fixture replies for host_this_mac. A reply for another Mac
            // leaves the same uncertainty as an interrupted HTTP response.
            let host = HostSummary(hostId: "selected", name: "Selected", online: true,
                                   lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [host])
            store.selectHost(host.hostId)
            store.sessionsLoaded = true
            let frame = try status.map { code in
                try JSONDecoder().decode(SurfaceFrame.self, from: Data(
                    #"{"kind":"http","sequence":1,"status":\#(code),"resource":"events","body":null}"#.utf8))
            }
            QueuedDispatchProtocol.beforeDispatchReply = {
                store.dispatchPrompt = "New draft"
                if let frame { store.receive(frame) }
            }

            await store.dispatchAndWaitForRefresh()

            XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
            XCTAssertEqual(store.dispatchPrompt, "New draft")
            let row = try XCTUnwrap(store.visiblePendingDispatches.first)
            XCTAssertEqual(row.connection, store.connectionMode.connectionKey)
            XCTAssertEqual(row.hostId, host.hostId)
            XCTAssertEqual(row.failureCause, .unconfirmed)
            XCTAssertEqual(store.state.subscriptionRequired, status == 402)
            if let status {
                XCTAssertFalse(store.sessionsLoaded, "A denied relay cannot confirm the session list.")
                XCTAssertNil(store.refreshTasksTask, "A \(status) ended delivery before the reply.")
                XCTAssertNil(PendingDispatchActions(row, connection: store.connectionMode, state: store.state, canEdit: false).recovery)
            } else {
                XCTAssertNotNil(store.refreshTasksTask)
                XCTAssertEqual(PendingDispatchActions(row, connection: store.connectionMode, state: store.state,
                                                      canEdit: false).recovery, .sendAgain)
            }
        }
    }

    // spec[verify ui.action.check-before-repeat]
    @MainActor
    func testDeniedManualReadCannotStartAnotherReadWhenTheReplyArrives() async throws {
        for status in [401, 402, 403] {
            let (store, session) = makeStore(succeeds: true)
            defer {
                QueuedDispatchProtocol.beforeDispatchReply = nil
                session.invalidateAndCancel()
            }
            let host = HostSummary(hostId: "selected", name: "Selected", online: true,
                                   lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [host])
            store.selectHost(host.hostId)
            store.sessionsLoaded = true
            QueuedDispatchProtocol.fixture.denial = status
            var denied: Task<Void, Never>?
            QueuedDispatchProtocol.beforeDispatchReply = {
                store.refreshTasksAndProjects()
                denied = store.refreshTasksTask
                await denied?.value
            }
            await store.dispatchAndWaitForRefresh()
            XCTAssertNotNil(denied)
            XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
            XCTAssertEqual(store.state.subscriptionRequired, status == 402)
            XCTAssertFalse(store.sessionsLoaded)
            XCTAssertEqual(store.refreshTasksTask, denied, "A \(status) on refresh must block a second refresh.")
            let row = try XCTUnwrap(store.visiblePendingDispatches.first)
            XCTAssertEqual(row.failureCause, .unconfirmed)
        }
    }

    @MainActor
    func testDispatchReplyCannotSelectTheOtherMacOrRemoveItsFilter() async throws {
        let (store, session) = makeStore(succeeds: true)
        defer {
            QueuedDispatchProtocol.beforeDispatchReply = nil
            session.invalidateAndCancel()
        }
        store.state.hosts.append(HostSummary(hostId: "other", name: "Other Mac", online: true,
                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 0))
        store.selectHost("host_this_mac")
        store.state.tasks = [TaskRecord(id: "task-1", prompt: "Other", title: "", provider: .codex, cwd: "/fixture",
            project: "", rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1, hostId: "other")]
        QueuedDispatchProtocol.beforeDispatchReply = { store.selectHost("other") }
        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(store.state.selectedHostId, "other")
        XCTAssertEqual(Set(store.state.tasks.map(\.hostIdentity)), ["host_this_mac:task-1", "other:task-1"])
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertNil(store.lastDispatch?.session)
    }

    @MainActor
    func testFollowChecksTheHostAgainOnTheNextFrameAndSelectsAcrossAllMacs() async {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        store.state.hosts.append(HostSummary(hostId: "other", name: "Other Mac", online: true,
                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 0))
        store.selectHost("host_this_mac")
        store.state.tasks = [TaskRecord(id: "task-1", prompt: "Other", title: "", provider: .codex, cwd: "/fixture",
            project: "", rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1, hostId: "other")]
        await store.dispatchAndWaitForRefresh()
        let model = MainWindowModel(defaults: nil)
        model.pane = .newSession
        model.filter = "Other"
        store.selectHost("other")
        model.followDispatch(store)
        XCTAssertEqual(model.filter, "Other")
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.pane, .newSession)
        store.selectHost(nil)
        model.followDispatch(store)
        XCTAssertEqual(model.filter, "")
        XCTAssertEqual(model.panelSelection, "host_this_mac:task-1")
        XCTAssertEqual(model.pane, .sessions)
    }

    @MainActor
    func testDispatchCannotResolveToAnotherMacOrRecoverIntoItsDraft() async throws {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        store.state.hosts.append(HostSummary(hostId: "other", name: "Other Mac", online: true,
                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 0))
        store.selectHost("other")
        await store.dispatchAndWaitForRefresh()
        XCTAssertTrue(store.state.tasks.isEmpty)
        XCTAssertNil(store.lastDispatch?.session)
        let row = try XCTUnwrap(store.visiblePendingDispatches.first)
        XCTAssertEqual(row.failureCause, .unconfirmed)
        store.selectHost("host_this_mac")
        await store.retryDispatch(row)
        store.dismissPendingDispatch(row.id)
        XCTAssertFalse(store.editFailedDispatch(row.id))
        XCTAssertTrue(store.dispatchPrompt.isEmpty)
        XCTAssertEqual(store.pendingDispatches.pending, [row])
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
        store.selectHost("other")
        XCTAssertTrue(store.editFailedDispatch(row.id))
        XCTAssertEqual(store.dispatchPrompt, row.composerText)
    }

    @MainActor
    func testFailedDispatchOnHiddenMacKeepsItsOwnDraft() async throws {
        let (store, session) = makeStore(succeeds: false)
        defer { session.invalidateAndCancel() }
        store.state.hosts.append(HostSummary(hostId: "other", name: "Other Mac", online: true,
                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 0))
        store.selectHost("host_this_mac")
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.visiblePendingDispatches.first)
        store.selectHost("other")
        XCTAssertFalse(store.editFailedDispatch(row.id))
        XCTAssertTrue(store.dispatchPrompt.isEmpty)
        XCTAssertEqual(store.pendingDispatches.pending, [row])
    }

    @MainActor
    func testAcceptedDispatchBecomesTheSessionUnderTheQueuedRowKey() async {
        let (store, session) = makeStore(succeeds: true)
        var reported: [TelemetryFeature] = []
        store.featureReporter = { { reported.append($0) } }
        defer { session.invalidateAndCancel() }

        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(reported, [.dispatch])

        XCTAssertEqual(store.dispatchPrompt, "", "the composer clears on send")
        XCTAssertTrue(store.pendingDispatches.isEmpty, "the queued row became the session")
        let task = try? XCTUnwrap(store.state.tasks.first { $0.id == "task-1" })
        XCTAssertNotNil(task)
        if let task {
            XCTAssertTrue(store.pendingDispatches.rowKey(for: task).hasPrefix("dispatch-"),
                          "the session is drawn under its queued row's key, so the row morphs in place")
        }
        XCTAssertEqual(store.lastDispatch?.session, "host_this_mac:task-1")
        XCTAssertFalse(store.isBusy, "dispatch never locks the rest of the panel")
    }

    @MainActor
    func testRefusedDispatchStaysListedAndCanBeRetriedOrEdited() async {
        let (store, session) = makeStore(succeeds: false)
        var reported: [TelemetryFeature] = []
        store.featureReporter = { { reported.append($0) } }
        defer { session.invalidateAndCancel() }

        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(reported, [])

        XCTAssertEqual(store.dispatchPrompt, "")
        XCTAssertEqual(store.pendingDispatches.pending.count, 1)
        let row = store.pendingDispatches.pending[0]
        XCTAssertTrue(row.isFailed)
        XCTAssertEqual(row.prompt, "fix the flaky test")

        // Retry sends the same prompt again and, accepted, links it in place.
        QueuedDispatchProtocol.fixture.setSucceeds(true)
        await store.retryAndWaitForRefresh(row.id)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 2)

        // Edit puts a failed prompt back in an empty composer.
        QueuedDispatchProtocol.fixture.setSucceeds(false)
        store.dispatchPrompt = "fix the flaky test"
        await store.dispatchAndWaitForRefresh()
        let failed = store.pendingDispatches.pending[0]
        store.editFailedDispatch(failed.id)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "fix the flaky test")
    }

    @MainActor
    private func microphone(in store: PoolStore) -> (UUID, UUID, FakeSpeechCapture) {
        _ = NSApplication.shared
        let composer = UUID()
        let token = store.registerSpeechComposer(composer) {
            SpeechOwnerWindow(isKey: true, isVisible: true, isUnoccluded: true, hasScreen: true)
        }
        let capture = FakeSpeechCapture()
        store.speechServices = SpeechServices(makeCapture: { _ in capture }, modelAvailable: { true },
                                              checkAuthorization: { $0(.granted) }, requestAccess: { true })
        return (composer, token, capture)
    }

    @MainActor
    func testHoldReleaseSendsTheFinalWordsOnce() async {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        let (composer, token, capture) = microphone(in: store)
        defer { store.unregisterSpeechComposer(composer, token: token) }
        let sent = expectation(description: "the last words reached dispatch")
        store.modelPreference = .init(choice: .opus)
        store.speechHoldBegan(from: composer)
        // This host supports Auto only. Use the choice made while speaking.
        store.modelPreference = .init(choice: .auto)
        store.onDictationHoldChange = { if !$0 { sent.fulfill() } }
        store.speechHoldEnded(send: true)
        capture.say("before lunch")
        await fulfillment(of: [sent], timeout: 3)
        await store.refreshTasksTask?.value
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 1)
        XCTAssertEqual(capture.deliveries, 1)
        XCTAssertTrue(store.dispatchPrompt.isEmpty)
        store.currentDraft.restoreSubmittedDraft()
        XCTAssertEqual(store.dispatchPrompt, "fix the flaky test before lunch")
    }

    // spec[verify field.forum.discussions] spec[verify writing.send.draft-only]
    @MainActor
    func testLateAcceptanceFollowsOnlyTheDisplayedPendingPrompt() async throws {
        let (store, session) = makeStore(succeeds: false)
        defer { session.invalidateAndCancel() }
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.visiblePendingDispatches.first)
        let cases = [MainPane.forum, .pool, .settings, .sessions].map { pane in
            let window = MainWindowModel(defaults: nil)
            window.compactLayout = true
            window.selectPending(row.id, pushCompactDetail: true)
            if pane != .sessions { window.navigate(pane: pane, store: store) }
            XCTAssertEqual(window.pane, pane)
            return (window, pane)
        }

        let covered = [MainPane.sessions, .newSession].map { pane in
            let window = MainWindowModel(defaults: nil)
            if pane == .sessions { window.selectPending(row.id) }
            else { window.showNewSession(store: store) }
            window.request(.newMission, store: store)
            return (window, pane)
        }

        QueuedDispatchProtocol.fixture.setSucceeds(true)
        await store.retryAndWaitForRefresh(row.id)
        let task = try XCTUnwrap(store.state.filteredTasks.first { store.pendingDispatches.rowKey(for: $0) == row.id })
        for (window, pane) in cases {
            window.syncSelection(store)
            XCTAssertEqual(window.pane, pane, "A late session must not unmount another pane or its unsent edits.")
            XCTAssertNil(window.pendingSelection)
            XCTAssertEqual(window.panelSelection, pane == .sessions ? task.hostIdentity : nil)
            XCTAssertEqual(window.compactShowsDetail, pane == .sessions)
        }
        XCTAssertEqual(store.lastDispatch?.session, task.hostIdentity)
        for (window, pane) in covered {
            window.syncSelection(store)
            window.followDispatch(store)
            XCTAssertTrue(window.sessionsCovered)
            XCTAssertEqual(window.pane, pane)
            XCTAssertNil(window.pendingSelection)
            XCTAssertNil(window.panelSelection)
        }
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testLateAcceptanceKeepsAnEmptyRecordingOpen() async throws {
        let (store, session) = makeStore(succeeds: false)
        defer { session.invalidateAndCancel() }
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        let window = MainWindowModel(defaults: nil)
        window.selectPending(row.id)
        let focus = store.promptFocusRequest
        window.showNewSession(store: store)
        XCTAssertEqual(store.promptFocusRequest, focus + 1)
        XCTAssertEqual(window.pendingSelection, row.id)
        let (composer, token, capture) = microphone(in: store)
        defer { store.unregisterSpeechComposer(composer, token: token) }
        store.toggleSpeech(from: composer)
        XCTAssertTrue(capture.isCapturing)

        QueuedDispatchProtocol.fixture.setSucceeds(true)
        await store.retryAndWaitForRefresh(row.id)
        window.syncSelection(store)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertNil(store.lastDispatch?.session)
        XCTAssertEqual(window.pane, .sessions)
        XCTAssertNil(window.pendingSelection)
        XCTAssertTrue(capture.isCapturing)
    }

    @MainActor
    func testEditNeverOverwritesANewDraft() async {
        let (store, session) = makeStore(succeeds: false)
        defer { session.invalidateAndCancel() }
        await store.dispatchAndWaitForRefresh()
        store.dispatchPrompt = "something else"
        XCTAssertFalse(store.canEditFailedDispatch)
        XCTAssertFalse(store.editFailedDispatch(store.pendingDispatches.pending[0].id))
        XCTAssertEqual(store.dispatchPrompt, "something else")
        XCTAssertEqual(store.pendingDispatches.pending.map(\.prompt), ["fix the flaky test"],
                       "the failed prompt is kept, not lost behind the new draft")
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testMenuShowsTheSavedRowAfterRenderingTheQueuedRowWithTheOriginalDraft() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, session) = makeStore(succeeds: false, file: directory.appendingPathComponent("queue"))
        defer { store.flushPendingDispatches(); session.invalidateAndCancel() }
        store.dispatchPrompt = ""
        let frame = NSRect(x: 0, y: 0, width: 320, height: 60)
        let view = NSHostingView(rootView: Color.clear.modifier(MenuPromptHistoryChanges(store: store)))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        func draw() async {
            for _ in 0..<8 {
                view.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }
        await draw()
        store.dispatchPrompt = "Check the build"
        await draw()
        XCTAssertTrue(store.browsingPromptHistory)
        let row = menuRow(store, host: "host_this_mac")
        let save = store.enqueueForSending(row)
        await draw()
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), [row.id])
        XCTAssertFalse(store.dispatchPrompt.isEmpty)
        XCTAssertTrue(store.browsingPromptHistory)
        let saved = await store.finishSaving(save)
        XCTAssertNotNil(saved)
        await draw()
        XCTAssertTrue(store.dispatchPrompt.isEmpty)
        XCTAssertFalse(store.browsingPromptHistory)
        store.pendingDispatches.fail(row.id, message: "Offline")
        await draw()
        XCTAssertTrue(try XCTUnwrap(store.visiblePendingDispatches.first).isFailed)
        XCTAssertFalse(store.browsingPromptHistory)

        // Returning to a previous Mac can reveal that same row while reading history.
        store.selectHost("other")
        await draw()
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        store.browsingPromptHistory = true
        store.selectHost("host_this_mac")
        await draw()
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), [row.id])
        XCTAssertTrue(store.browsingPromptHistory)
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testRelayDenialDuringSaveLeavesTheOriginalPromptInPlace() async throws {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }
        let original = store.dispatchPrompt
        let save = store.enqueueForSending(menuRow(store, host: "host_this_mac"))
        store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: Data(
            #"{"kind":"http","sequence":1,"status":402,"resource":"events","body":null}"#.utf8)))
        let saved = await store.finishSaving(save)
        XCTAssertNil(saved)
        XCTAssertEqual(store.dispatchPrompt, original)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testSavingLeavesEveryNewProviderChoiceInPlace() async {
        for provider: ProviderKind in [.codex, .claude] {
            let (store, session) = makeStore(succeeds: false)
            defer { session.invalidateAndCancel() }
            store.selectedProvider = .codex
            let row = PendingDispatch(prompt: store.dispatchPrompt, composerText: store.dispatchPrompt,
                                      project: nil, provider: .codex, hostId: "host_this_mac",
                                      connection: store.connectionMode.connectionKey, createdAtSecs: store.nowSecs)
            let save = store.enqueueForSending(row)
            store.selectedProvider = provider
            let saved = await store.finishSaving(save)
            XCTAssertEqual(saved?.mayRestoreDraft, false)
            XCTAssertTrue(store.dispatchPrompt.isEmpty)
            XCTAssertEqual(store.selectedProvider, provider)
        }
    }

    @MainActor
    private func menuRow(_ store: PoolStore, host: String) -> PendingDispatch {
        PendingDispatch(prompt: store.dispatchPrompt, composerText: store.dispatchPrompt,
                        project: nil, provider: nil, hostId: host,
                        connection: store.connectionMode.connectionKey, createdAtSecs: store.nowSecs)
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testSavingCannotCloseANewerDraftHistoryVisitOrAnotherMac() async {
        enum Change: CaseIterable { case typed, erased, reopened, host }
        for change in Change.allCases {
            let (store, session) = makeStore(succeeds: false)
            defer { session.invalidateAndCancel() }
            store.selectHost("café")
            store.browsingPromptHistory = true
            let save = store.enqueueForSending(menuRow(store, host: "café"))
            switch change {
            case .typed: store.dispatchPrompt = "New draft"
            case .erased: store.dispatchPrompt = ""
            case .reopened:
                store.browsingPromptHistory = false
                store.browsingPromptHistory = true
            case .host: store.selectHost("cafe\u{301}")
            }
            let saved = await store.finishSaving(save)
            XCTAssertNotNil(saved)
            XCTAssertEqual(store.dispatchPrompt, change == .typed ? "New draft" : "")
            XCTAssertTrue(store.browsingPromptHistory, "\(change)")
        }
    }

    @MainActor
    func testMenuRevealsQueuedBeforeTheReplyAndLeavesANewerVisitOpenOnRefusal() async {
        let (store, session) = makeStore(succeeds: false)
        defer { QueuedDispatchProtocol.beforeDispatchReply = nil; session.invalidateAndCancel() }
        store.browsingPromptHistory = true
        var sawQueued = false
        QueuedDispatchProtocol.beforeDispatchReply = {
            sawQueued = true
            XCTAssertTrue(store.dispatchPrompt.isEmpty)
            XCTAssertEqual(store.visiblePendingDispatches.first?.phase, .queued)
            XCTAssertFalse(store.browsingPromptHistory)
            store.browsingPromptHistory = true
        }
        await store.dispatchAndWaitForRefresh()
        XCTAssertTrue(sawQueued)
        XCTAssertTrue(store.visiblePendingDispatches.first?.isFailed == true)
        XCTAssertTrue(store.browsingPromptHistory)
    }

    @MainActor
    func testFailedQueueWriteLeavesTheEditablePromptAndSendsNothing() async throws {
        let obstruction = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("fixture".utf8).write(to: obstruction)
        defer { try? FileManager.default.removeItem(at: obstruction) }
        let (store, session) = makeStore(succeeds: true, file: obstruction.appendingPathComponent("queue"))
        defer { session.invalidateAndCancel() }
        store.browsingPromptHistory = true
        await store.dispatchTask()
        XCTAssertTrue(store.browsingPromptHistory)
        XCTAssertEqual(store.notice?.tone, .error)
        XCTAssertEqual(store.dispatchPrompt, "fix the flaky test")
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertEqual(QueuedDispatchProtocol.fixture.dispatchCount, 0)
        XCTAssertTrue(store.errorMessage?.contains("could not save") == true)
    }

    @MainActor
    private func makeStore(succeeds: Bool, file: URL? = nil) -> (PoolStore, URLSession) {
        QueuedDispatchProtocol.fixture.reset(succeeds: succeeds)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QueuedDispatchProtocol.self]
        let session = URLSession(configuration: configuration)
        let mode = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture-token")
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: mode, pendingDispatchesURL: file)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [HostSummary(hostId: "host_this_mac", name: "This Mac", online: true,
                                         lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
        store.dispatchPrompt = "fix the flaky test"
        return (store, session)
    }
}
