// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

// A send can finish while the store is still refreshing the session list. Wait for all
// the refresh requests before changing the fixture's reply or invalidating its session.
extension PoolStore {
    func dispatchAndWaitForRefresh() async {
        await dispatchTask()
        await refreshTasksTask?.value
    }

    func retryAndWaitForRefresh(_ id: String) async {
        if let row = pendingDispatches.pending.first(where: { $0.id == id }) { await retryDispatch(row) }
        await refreshTasksTask?.value
    }
}

/// A daemon that takes requests and does not answer: every request times out, until the
/// fixture is told to reply some other way.
private final class UnansweredProtocol: URLProtocol, @unchecked Sendable {
    /// `held` takes the request and answers with a timeout only once `release` is called.
    enum Reply { case timeout, dropped, status(Int), held, catalog(deniedPath: String?) }
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var reply = Reply.timeout
        private var paths: [String] = []
        private let gate = DispatchSemaphore(value: 0)
        func reset() { lock.withLock { reply = .timeout; paths = [] } }
        func release() { gate.signal() }
        func waitForRelease() { gate.wait() }
        func answer() { set(.status(200)) }
        func set(_ reply: Reply) { lock.withLock { self.reply = reply } }
        func next(_ path: String) -> Reply { lock.withLock { paths.append(path); return reply } }
        /// Requests so far whose path ends with `suffix`.
        func requests(_ suffix: String) -> Int { lock.withLock { paths.filter { $0.hasSuffix(suffix) }.count } }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status: Int
        let reply: Reply = request.url?.path.hasSuffix("/v2/meta") == true ? .status(404) : Self.fixture.next(request.url?.path ?? "")
        switch reply {
        case .timeout:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        case .dropped:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        case .held:
            DispatchQueue.global().async { [self] in
                Self.fixture.waitForRelease()
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            }
            return
        case .status(let code): status = code
        case .catalog(let denied): status = request.url?.path == denied ? 402 : 200
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body: String
        if case .catalog = reply {
            body = request.url?.path == "/v1/health" ? #"{"status":"ok","version":"previous"}"# : "[]"
        } else {
            body = status == 200 ? #"{"accounts":[]}"# : #"{"error":"host did not answer"}"#
        }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class DispatchTimeoutTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        super.setUp()
        UnansweredProtocol.fixture.reset()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("vapor-dispatch-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// The store is connected and its session list has loaded on this connection.
    @MainActor
    private func loadSessionList(_ store: PoolStore) {
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.sessionsLoaded = true
    }

    private func session(_ id: String, prompt: String = "fix the flaky test", createdAt: UInt64, state: TaskState = .working) -> TaskRecord {
        TaskRecord(id: id, prompt: prompt, title: id, provider: .claude, cwd: "/src/vapor", project: "vapor", rexSession: "vapor",
                   state: state, headline: "", createdAtSecs: createdAt, updatedAtSecs: createdAt)
    }

    @MainActor
    func testATimedOutDispatchIsUnansweredAndALateSessionTakesItsRow() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        loadSessionList(store)

        await store.dispatchAndWaitForRefresh()

        XCTAssertEqual(UnansweredProtocol.fixture.requests("/projects"), 1, "the fixture has finished serving the dispatch refresh")
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertEqual(row.failureCause, .timedOut)
        XCTAssertEqual(row.failureMessage, "vapord on this Mac was reached but did not answer in time.")
        XCTAssertEqual(row.metaLine, "No answer yet · the session may open late")
        XCTAssertEqual(row.knownSessions, [], "the list was current and held no session with this prompt")
        XCTAssertEqual(store.daemonTimeouts, 1)
        XCTAssertNil(store.errorMessage, "the row says it; no banner calls the daemon unreachable")

        // The daemon opens the session after the app stopped waiting.
        let late = self.session("task-late", createdAt: row.sentAtSecs + 75)
        store.state.tasks = [late]
        XCTAssertTrue(store.pendingDispatches.pending.isEmpty, "the row turned into its session")
        XCTAssertEqual(store.pendingDispatches.rowKey(for: late), row.id)
    }

    @MainActor
    func testAPromptSentBeforeTheSessionListLoadedTakesNoSessionByGuess() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        // Connected, and the list has not arrived: an empty list is not evidence.
        store.state.connection = .connected(hasInitialSnapshot: true)
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertNil(row.knownSessions)

        let listed = self.session("task-listed", createdAt: row.sentAtSecs + 2)
        store.state.tasks = [listed]
        store.sessionsLoaded = true
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), [row.id], "the session may have been there before the prompt was sent")
        XCTAssertEqual(store.pendingDispatches.rowKey(for: listed), listed.hostIdentity)
        XCTAssertTrue(store.candidateListed(row))

        // Twenty minutes on, with a session that may be its own in the list, the row
        // does not say that no session opened.
        store.nowSecs = row.sentAtSecs + 20 * 60
        XCTAssertTrue(store.awaitsSession(row))
        XCTAssertEqual(row.metaLine(nowSecs: store.nowSecs, sessionsListed: store.sessionsCurrent, candidateListed: store.candidateListed(row)),
                       "No answer yet · a listed session may be this one")
        store.dismissPendingDispatch(row.id)
        XCTAssertTrue(store.pendingDispatches.pending.isEmpty)
    }

    @MainActor
    func testTheMatchingWindowEndsOnlyOnceTheSessionListHasLoaded() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        store.nowSecs = row.sentAtSecs + PendingDispatch.lateSessionWindowSecs + 60

        // At relaunch the app is connected a moment before the list arrives.
        store.state.connection = .connected(hasInitialSnapshot: true)
        XCTAssertFalse(store.sessionsCurrent)
        XCTAssertTrue(store.awaitsSession(row), "the session may be in the list that has not loaded")
        store.sessionsLoaded = true
        XCTAssertFalse(store.awaitsSession(row), "the matching window ended without a listed session")

        // A reconnect makes the list stale again until it loads.
        store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: Data(#"{"kind":"reconnecting","sequence":2,"attempt":1,"delay_ms":10}"#.utf8)))
        XCTAssertFalse(store.sessionsLoaded)
        XCTAssertTrue(store.awaitsSession(row))
    }

    @MainActor
    func testTheFirstSocketCannotAdoptAListFromBeforeItConnected() throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        func receive(_ raw: String) throws {
            store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: Data(raw.utf8)))
        }
        try receive(#"{"kind":"connecting","sequence":1}"#)
        try receive(#"{"kind":"http","sequence":2,"started_sequence":1,"status":200,"resource":"tasks","body":[]}"#)
        XCTAssertTrue(store.sessionsLoaded)
        XCTAssertFalse(store.sessionsCurrent)
        try receive(#"{"kind":"connected","sequence":3}"#)
        XCTAssertFalse(store.sessionsCurrent)
        try receive(#"{"kind":"http","sequence":4,"started_sequence":3,"status":200,"resource":"tasks","body":[]}"#)
        XCTAssertTrue(store.sessionsCurrent)
    }

    @MainActor
    func testOneDeniedFallbackReadInvalidatesItsWholeBatch() async {
        for resource in ["hosts", "health", "tasks", "projects"] {
            let (store, session) = makeStore()
            defer { session.invalidateAndCancel() }
            loadSessionList(store)
            UnansweredProtocol.fixture.set(.catalog(deniedPath: "/v1/" + resource))
            store.refreshTasksAndProjects()
            await store.refreshTasksTask?.value
            XCTAssertTrue(store.state.subscriptionRequired, resource)
            XCTAssertFalse(store.sessionsLoaded, resource)
            XCTAssertNil(store.daemonVersion, resource)
        }
    }

    @MainActor
    func testAFallbackRefreshCannotPublishAcrossAConnectionChange() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        UnansweredProtocol.fixture.set(.catalog(deniedPath: nil))
        let original = store.connectionMode
        let other = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:29992"))
        let host = HostSummary(hostId: "current", name: "Current", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        store.state.hosts = [host]
        store.state.tasks = [self.session("current", createdAt: 1)]
        // Change the connection twice before the refresh can publish to this actor.
        store.refreshTasksAndProjects()
        store.connectionModeOverride = .local(other)
        store.connectionModeOverride = original
        await store.refreshTasksTask?.value
        XCTAssertEqual(store.state.hosts, [host])
        XCTAssertEqual(store.state.tasks.map(\.id), ["current"])
        XCTAssertNil(store.daemonVersion)
        XCTAssertFalse(store.sessionsLoaded)

        store.refreshTasksAndProjects()
        await store.refreshTasksTask?.value
        XCTAssertTrue(store.state.hosts.isEmpty)
        XCTAssertTrue(store.state.tasks.isEmpty)
        XCTAssertEqual(store.daemonVersion, "previous")
        XCTAssertTrue(store.sessionsLoaded)
    }

    @MainActor
    func testSwitchingConnectionWhileAPromptIsInFlightKeepsItOnItsOwnConnection() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        let local = store.connectionMode
        UnansweredProtocol.fixture.set(.held)
        let sending = Task { @MainActor in await store.dispatchAndWaitForRefresh() }
        let deadline = Date().addingTimeInterval(2)
        while UnansweredProtocol.fixture.requests("/dispatch") == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(store.pendingDispatches.pending.first?.phase, .queued)

        // The person switches to the relay before the daemon answers, and no answer comes.
        store.connectionModeOverride = .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture-token")
        UnansweredProtocol.fixture.release()
        await sending.value

        let row = try XCTUnwrap(store.pendingDispatches.pending.first, "the prompt may have been taken: it is kept")
        XCTAssertEqual(row.connection, local.connectionKey)
        XCTAssertEqual(row.failureCause, .timedOut)
        XCTAssertEqual(row.failureMessage, PoolStore.switchedBeforeAnswerMessage)
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty, "it is not this connection's")
        XCTAssertTrue(store.pendingDispatches.isIdle(on: store.connectionMode.connectionKey))
        XCTAssertEqual(store.daemonTimeouts, 0, "the answer was for another daemon")

        store.connectionModeOverride = local
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), [row.id])
    }

    @MainActor
    func testFailureCauseFollowsWhatIsKnownAboutTheRequest() {
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.requestTimedOut(.localDaemon)), .timedOut)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.transportUnavailable(.localDaemon)), .unreachable)
        XCTAssertEqual(PoolStore.dispatchFailureCause(URLError(.networkConnectionLost)), .unconfirmed)
        XCTAssertEqual(PoolStore.dispatchFailureCause(URLError(.cannotConnectToHost)), .unreachable)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.invalidResponse), .unconfirmed)

        // A gateway that gave up waiting does not know what the host did with the prompt.
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 504, message: "")), .timedOut)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 408, message: "")), .timedOut)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 502, message: "")), .unconfirmed)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 500, message: "")), .unconfirmed)

        // Only an unanswered request says the daemon is slow. A dropped connection does not.
        XCTAssertTrue(PoolStore.isDaemonTimeout(VaporClientError.requestTimedOut(.relay)))
        XCTAssertTrue(PoolStore.isDaemonTimeout(VaporClientError.httpError(statusCode: 504, message: "")))
        XCTAssertFalse(PoolStore.isDaemonTimeout(URLError(.networkConnectionLost)))
        XCTAssertFalse(PoolStore.isDaemonTimeout(VaporClientError.transportUnavailable(.localDaemon)))
        XCTAssertFalse(PoolStore.isDaemonTimeout(VaporClientError.httpError(statusCode: 500, message: "")))
    }

    // spec[verify ui.action.check-before-repeat]
    @MainActor
    func testStoppingTheConnectionAfterDispatchWarnsBeforeSendingAgain() {
        let local = RelayConnectionMode.local(.defaultLocal)
        func actions(_ message: String) -> PendingDispatchActions {
            let error = VaporClientError.transportFailure(nativeMessage: message, route: .localDaemon)
            let cause = PoolStore.dispatchFailureCause(error)
            let row = PendingDispatch(prompt: "Test", composerText: "Test", project: nil, provider: nil,
                                      hostId: "mac", connection: local.connectionKey, createdAtSecs: 1,
                                      phase: .failed("No reply", cause))
            return PendingDispatchActions(row, connection: local, state: PoolState(), canEdit: true)
        }
        for message in ["session stopped", "session ended", "connection task stopped"] {
            let interrupted = actions(message)
            XCTAssertEqual(interrupted.recovery, .sendAgain, message)
            XCTAssertEqual(interrupted.inline, .editDraft, message)
            XCTAssertNotNil(interrupted.repeatWarning, message)
        }
        let unavailable = actions("local daemon unavailable")
        XCTAssertEqual(unavailable.recovery, .retry)
        XCTAssertNil(unavailable.repeatWarning)
    }

    @MainActor
    func testARelayGatewayTimeoutLeavesTheRowUnansweredAndADropDoesNotCallTheDaemonSlow() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        loadSessionList(store)
        UnansweredProtocol.fixture.set(.status(504))
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertEqual(row.failureCause, .timedOut, "the host may have taken the prompt")
        XCTAssertEqual(row.connection, "local:http://127.0.0.1:7845")
        XCTAssertEqual(row.knownSessions, [], "no session was listed when it was sent")
        XCTAssertEqual(store.daemonTimeouts, 1)

        // The relay asking for a subscription is not the daemon answering: the count stays.
        UnansweredProtocol.fixture.set(.status(402))
        store.dispatchPrompt = "a prompt the relay turns away"
        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(store.pendingDispatches.pending.first?.failureCause, .refused)
        XCTAssertEqual(store.daemonTimeouts, 1, "only the daemon's own answer clears a slow daemon")
        XCTAssertFalse(PoolStore.isDaemonAnswer(VaporClientError.subscriptionRequired(upgradeURL: nil, message: nil)))
        XCTAssertFalse(PoolStore.isDaemonAnswer(VaporClientError.unauthorized))
        XCTAssertFalse(PoolStore.isDaemonAnswer(VaporClientError.requestTimedOut(.relay)))
        XCTAssertFalse(PoolStore.isDaemonAnswer(VaporClientError.httpError(statusCode: 504, message: "")))
        XCTAssertFalse(PoolStore.isDaemonAnswer(URLError(.networkConnectionLost)))
        XCTAssertTrue(PoolStore.isDaemonAnswer(VaporClientError.httpError(statusCode: 500, message: "")))

        UnansweredProtocol.fixture.set(.dropped)
        store.dispatchPrompt = "another prompt"
        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(store.pendingDispatches.pending.first?.failureCause, .unconfirmed, "it may have been sent before the drop")
        XCTAssertEqual(store.daemonTimeouts, 1, "a dropped connection says nothing about a slow daemon")

        UnansweredProtocol.fixture.set(.status(500))
        store.dispatchPrompt = "a prompt the daemon refuses"
        await store.dispatchAndWaitForRefresh()
        XCTAssertEqual(store.daemonTimeouts, 0, "the daemon answered, with an error")
    }

    @MainActor
    func testAnUnauthorizedAnswerKeepsThePromptWithRetry() async throws {
        let relay = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture-token")
        let (store, session) = makeStore(mode: relay)
        defer { session.invalidateAndCancel() }
        UnansweredProtocol.fixture.set(.status(401))
        await store.dispatchAndWaitForRefresh()
        // A 401 can be a passing error: the prompt is not thrown away on the strength of one.
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertEqual(row.failureCause, .refused, "nothing was sent")
        XCTAssertEqual(row.connection, relay.connectionKey)
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), [row.id])
    }

    @MainActor
    func testARetryRecordsTheSessionsListedThenAndRunsOnlyOnItsOwnConnection() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        loadSessionList(store)
        await store.dispatchAndWaitForRefresh()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        // Only a session that could be confused with the prompt is recorded: one with the
        // same text. This one is from long before, so the row does not take it.
        let same = self.session("task-same", createdAt: row.sentAtSecs - 86_400)
        var onAnotherMac = self.session("task-same", createdAt: row.sentAtSecs - 86_400)
        onAnotherMac.hostId = "mini"
        store.state.tasks = [same, onAnotherMac, self.session("task-other", prompt: "something else", createdAt: row.sentAtSecs)]
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), [row.id])

        await store.retryAndWaitForRefresh(row.id)
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/dispatch"), 2)
        XCTAssertEqual(store.pendingDispatches.pending.first?.knownSessions, ["task-same", "mini:task-same"],
                       "told apart by Mac, since an id is unique on one Mac only")

        // With the list stale, a retry records nothing.
        store.sessionsLoaded = false
        await store.retryAndWaitForRefresh(row.id)
        XCTAssertNil(store.pendingDispatches.pending.first?.knownSessions)
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/dispatch"), 3)

        // A row sent on another connection is neither listed nor sent from here.
        var ledger = PendingDispatchLedger()
        ledger.restore([PendingDispatch(id: "dispatch-relay", prompt: "sent through the relay", composerText: "sent through the relay",
                                        project: nil, provider: .claude, hostId: nil, connection: "relay:vapor.town",
                                        createdAtSecs: row.sentAtSecs, phase: .failed("no answer", .timedOut))],
                       interruptedMessage: "")
        store.pendingDispatches = ledger
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        await store.retryAndWaitForRefresh("dispatch-relay")
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/dispatch"), 3, "nothing was sent")
        XCTAssertEqual(store.pendingDispatches.unsettled.map(\.id), ["dispatch-relay"], "it is kept for its own connection")
        XCTAssertTrue(store.pendingDispatches.isIdle(on: store.connectionMode.connectionKey), "and does not hold up the list")
    }

    @MainActor
    func testAPromptWithNoSessionSurvivesARelaunch() async throws {
        let file = folder.appendingPathComponent(PendingDispatchFile.fileName)
        let (first, firstSession) = makeStore(file: file)
        await first.dispatchAndWaitForRefresh()
        let sent = try XCTUnwrap(first.pendingDispatches.pending.first)
        first.flushPendingDispatches()
        firstSession.invalidateAndCancel()
        XCTAssertEqual(PendingDispatchFile.load(from: file).0.map(\.id), [sent.id])

        // The next launch lists it again, with its prompt, target and reason.
        let (second, secondSession) = makeStore(file: file, prompt: "")
        defer { secondSession.invalidateAndCancel() }
        XCTAssertEqual(second.pendingDispatches.pending, [sent])

        // Dismissing it takes it off the disk too.
        second.dismissPendingDispatch(sent.id)
        second.flushPendingDispatches()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    func testAPromptQueuedWhenTheAppQuitComesBackAsUnanswered() throws {
        let file = folder.appendingPathComponent(PendingDispatchFile.fileName)
        let now = UInt64(Date().timeIntervalSince1970)
        let queued = PendingDispatch(id: "dispatch-kept", prompt: "write the release notes", composerText: "write the release notes",
                                     project: "vapor", provider: .codex, hostId: nil, connection: "local:http://127.0.0.1:7845",
                                     knownSessions: [], createdAtSecs: now - 30)
        try PendingDispatchFile.save([queued], to: file)

        let (store, session) = makeStore(file: file, prompt: "")
        defer { session.invalidateAndCancel() }
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertEqual(row.id, "dispatch-kept")
        XCTAssertEqual(row.phase, .failed(PendingDispatchFile.interruptedMessage, .interrupted))
        XCTAssertEqual(row.provider, .codex)

        // Its session, opened while the app was away, replaces it when the list loads.
        let opened = TaskRecord(id: "task-kept", prompt: "write the release notes", title: "notes", provider: .codex,
                                cwd: "/src/vapor", project: "vapor", rexSession: "vapor", state: .working, headline: "",
                                createdAtSecs: now - 28, updatedAtSecs: now - 28)
        store.state.tasks = [opened]
        XCTAssertEqual(store.pendingDispatches.pending.count, 1, "not before the list is known to be whole")
        loadSessionList(store)
        XCTAssertTrue(store.pendingDispatches.pending.isEmpty)
        XCTAssertEqual(store.pendingDispatches.rowKey(for: opened), "dispatch-kept")
        store.flushPendingDispatches()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    func testRowsSentOnAnotherConnectionGoAfterAWeek() throws {
        let file = folder.appendingPathComponent(PendingDispatchFile.fileName)
        let now = UInt64(Date().timeIntervalSince1970)
        func kept(_ id: String, connection: String?, days: UInt64) -> PendingDispatch {
            PendingDispatch(id: id, prompt: "prompt \(id)", composerText: "prompt \(id)", project: nil, provider: .claude, hostId: nil,
                            connection: connection, createdAtSecs: now - days * 86_400, phase: .failed("no answer", .timedOut))
        }
        try PendingDispatchFile.save([
            kept("relay-new", connection: "relay:vapor.town", days: 1),
            kept("relay-old", connection: "relay:vapor.town", days: 8),
            kept("unknown-old", connection: nil, days: 8),
            kept("unknown-new", connection: nil, days: 1),
            kept("here-old", connection: "local:http://127.0.0.1:7845", days: 8),
        ], to: file)

        let (store, session) = makeStore(file: file, prompt: "")
        defer { session.invalidateAndCancel() }
        XCTAssertEqual(store.pendingDispatches.pending.map(\.id), ["relay-new", "unknown-new", "here-old"],
                       "a row nothing lists is dropped after a week; this connection's own stays until dismissed")
        XCTAssertEqual(store.visiblePendingDispatches.map(\.id), ["unknown-new", "here-old"],
                       "a row with no recorded connection is listed so that it can be dismissed")
        store.flushPendingDispatches()
        XCTAssertEqual(PendingDispatchFile.load(from: file).0.map(\.id), ["relay-new", "unknown-new", "here-old"])

        store.dismissPendingDispatch("unknown-new")
        store.dismissPendingDispatch("here-old")
        XCTAssertTrue(store.pendingDispatches.isIdle(on: store.connectionMode.connectionKey),
                      "the relay's row does not keep the list reconciling here")
        XCTAssertFalse(store.pendingDispatches.isIdle)
    }

    @MainActor
    func testAStoreWithoutAFileWritesNothing() async {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        await store.dispatchAndWaitForRefresh()
        store.flushPendingDispatches()
        XCTAssertEqual(store.pendingDispatches.pending.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(PendingDispatchStore.appURL(arguments: ["Vapor"], environment: [:]), "a test run never gets the real file")
    }

    @MainActor
    func testRepeatedTimeoutsReadAsASlowDaemonAndNeverAsOffline() async {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)

        await store.syncUsage(userInitiated: false)
        XCTAssertEqual(store.daemonTimeouts, 1)
        XCTAssertFalse(store.isDaemonAnsweringSlowly, "one slow answer is not a pattern")
        XCTAssertEqual(store.connectionSubtitle, "vapord online")

        await store.syncUsage(userInitiated: false)
        XCTAssertEqual(store.daemonTimeouts, 2)
        XCTAssertTrue(store.isDaemonAnsweringSlowly)
        XCTAssertEqual(store.connectionSubtitle, "vapord is answering slowly")
        XCTAssertTrue(store.isConnected, "a slow daemon stays connected")

        // An answer clears it.
        UnansweredProtocol.fixture.answer()
        await store.syncUsage(userInitiated: true)
        XCTAssertEqual(store.daemonTimeouts, 0)
        XCTAssertFalse(store.isDaemonAnsweringSlowly)
        XCTAssertEqual(store.connectionSubtitle, "vapord online")
    }

    @MainActor
    func testTheSlowNoteLapsesWhenNothingAsksTheDaemonAgain() async {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        let before = UInt64(Date().timeIntervalSince1970)
        await store.dispatchAndWaitForRefresh()
        store.dispatchPrompt = "a second prompt"
        await store.dispatchAndWaitForRefresh()
        let after = UInt64(Date().timeIntervalSince1970)
        XCTAssertTrue(store.isDaemonAnsweringSlowly)

        // Usage keeps arriving on the stream, so no sync runs and nothing clears the note.
        store.lapseSlowDaemonNote(nowSecs: before + UsageFreshnessFormatter.slowNoteSecs - 1)
        XCTAssertTrue(store.isDaemonAnsweringSlowly)
        store.lapseSlowDaemonNote(nowSecs: after + UsageFreshnessFormatter.slowNoteSecs)
        XCTAssertFalse(store.isDaemonAnsweringSlowly, "the note does not outlast the slowness it reports")
        XCTAssertEqual(store.daemonTimeouts, 0)
    }

    @MainActor
    func testFailedAutomaticSyncsWidenTheGapAndAHandSyncResetsItEvenMidFlight() async {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        store.state.connection = .connected(hasInitialSnapshot: true)
        // A ready harness with no usage yet: an automatic sync is wanted whenever one may run.
        store.state.accounts = [AccountRecord(id: "claude:one", label: "one", provider: .claude, hostId: nil, readiness: .ready)]

        await store.syncUsage(userInitiated: false)
        await store.syncUsage(userInitiated: false)
        XCTAssertEqual(store.autoSyncFailures, 2)
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/probe"), 2)

        // 90 s after the last try: past the tick's 60 s, short of the 120 s two failures ask for.
        let now = UInt64(Date().timeIntervalSince1970)
        store.lastUsageSyncAttemptSecs = now - 90
        store.maybeAutoSyncUsage(maxAgeSecs: 90, minAttemptGapSecs: 60)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/probe"), 2, "the wider gap holds the automatic sync back")
        XCTAssertFalse(store.isSyncingUsage)

        // A sync asked for by hand while another is in flight has nothing to send, and
        // puts the automatic sync back on its usual schedule all the same.
        store.isSyncingUsage = true
        await store.syncUsage(userInitiated: true)
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/probe"), 2)
        XCTAssertEqual(store.autoSyncFailures, 0)
        store.isSyncingUsage = false

        store.maybeAutoSyncUsage(maxAgeSecs: 90, minAttemptGapSecs: 60)
        // The request leaves on the URL loading thread: wait for it, within two seconds.
        let deadline = Date().addingTimeInterval(2)
        while UnansweredProtocol.fixture.requests("/probe") < 3 || store.isSyncingUsage, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/probe"), 3, "the usual gap has passed, so it runs")
    }

    @MainActor
    private func makeStore(file: URL? = nil, prompt: String = "fix the flaky test",
                           mode: RelayConnectionMode = .local(.defaultLocal)) -> (PoolStore, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnansweredProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: mode,
            pendingDispatchesURL: file)
        store.dispatchPrompt = prompt
        return (store, session)
    }
}
