import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// A daemon that takes requests and does not answer: every request times out, until the
/// fixture is told to reply some other way.
private final class UnansweredProtocol: URLProtocol, @unchecked Sendable {
    enum Reply { case timeout, dropped, status(Int) }
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var reply = Reply.timeout
        private var paths: [String] = []
        func reset() { lock.withLock { reply = .timeout; paths = [] } }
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
        switch Self.fixture.next(request.url?.path ?? "") {
        case .timeout:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        case .dropped:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        case .status(let code): status = code
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((status == 200 ? #"{"accounts":[]}"# : #"{"error":"host did not answer"}"#).utf8))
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

    @MainActor
    func testATimedOutDispatchIsUnansweredAndALateSessionTakesItsRow() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }

        await store.dispatchTask()

        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertEqual(row.failureCause, .timedOut)
        XCTAssertEqual(row.failureMessage, "vapord on this Mac was reached but did not answer in time.")
        XCTAssertEqual(row.metaLine, "No answer yet · the session may open late")
        XCTAssertEqual(store.daemonTimeouts, 1)
        XCTAssertNil(store.errorMessage, "the row says it; no banner calls the daemon unreachable")

        // The daemon opens the session after the app stopped waiting.
        let late = TaskRecord(id: "task-late", prompt: "fix the flaky test", title: "fix-flaky", provider: .claude,
                              cwd: "/src/vapor", project: "vapor", rexSession: "vapor", state: .working, headline: "",
                              createdAtSecs: row.sentAtSecs + 75, updatedAtSecs: row.sentAtSecs + 75)
        store.state.tasks = [late]
        XCTAssertTrue(store.pendingDispatches.pending.isEmpty, "the row turned into its session")
        XCTAssertEqual(store.pendingDispatches.rowKey(for: late), row.id)
    }

    @MainActor
    func testFailureCauseFollowsWhatIsKnownAboutTheRequest() {
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.requestTimedOut(.localDaemon)), .timedOut)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.transportUnavailable(.localDaemon)), .unreachable)
        XCTAssertEqual(PoolStore.dispatchFailureCause(URLError(.networkConnectionLost)), .timedOut)
        XCTAssertEqual(PoolStore.dispatchFailureCause(URLError(.cannotConnectToHost)), .unreachable)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.invalidResponse), .refused)

        // A gateway that gave up waiting does not know what the host did with the prompt.
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 504, message: "")), .timedOut)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 408, message: "")), .timedOut)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 502, message: "")), .refused)
        XCTAssertEqual(PoolStore.dispatchFailureCause(VaporClientError.httpError(statusCode: 500, message: "")), .refused)

        // Only an unanswered request says the daemon is slow. A dropped connection does not.
        XCTAssertTrue(PoolStore.isDaemonTimeout(VaporClientError.requestTimedOut(.relay)))
        XCTAssertTrue(PoolStore.isDaemonTimeout(VaporClientError.httpError(statusCode: 504, message: "")))
        XCTAssertFalse(PoolStore.isDaemonTimeout(URLError(.networkConnectionLost)))
        XCTAssertFalse(PoolStore.isDaemonTimeout(VaporClientError.transportUnavailable(.localDaemon)))
        XCTAssertFalse(PoolStore.isDaemonTimeout(VaporClientError.httpError(statusCode: 500, message: "")))
    }

    @MainActor
    func testARelayGatewayTimeoutLeavesTheRowUnansweredAndADropDoesNotCallTheDaemonSlow() async throws {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        UnansweredProtocol.fixture.set(.status(504))
        await store.dispatchTask()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        XCTAssertEqual(row.failureCause, .timedOut, "the host may have taken the prompt")
        XCTAssertEqual(row.connection, "local:http://127.0.0.1:7845")
        XCTAssertEqual(row.knownSessions, [], "no session was listed when it was sent")
        XCTAssertEqual(store.daemonTimeouts, 1)

        UnansweredProtocol.fixture.set(.dropped)
        store.dispatchPrompt = "another prompt"
        await store.dispatchTask()
        XCTAssertEqual(store.pendingDispatches.pending.first?.failureCause, .timedOut, "it may have been sent before the drop")
        XCTAssertEqual(store.daemonTimeouts, 1, "a dropped connection says nothing about a slow daemon")
    }

    @MainActor
    func testAnUnauthorizedAnswerKeepsThePromptWithRetry() async throws {
        let relay = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture-token")
        let (store, session) = makeStore(mode: relay)
        defer { session.invalidateAndCancel() }
        UnansweredProtocol.fixture.set(.status(401))
        await store.dispatchTask()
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
        await store.dispatchTask()
        let row = try XCTUnwrap(store.pendingDispatches.pending.first)
        let listed = TaskRecord(id: "task-other", prompt: "something else", title: "other", provider: .claude,
                                cwd: "/src/vapor", project: "vapor", rexSession: "vapor", state: .working, headline: "",
                                createdAtSecs: row.sentAtSecs, updatedAtSecs: row.sentAtSecs)
        store.state.tasks = [listed]

        await store.retryDispatch(row.id)
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/dispatch"), 2)
        XCTAssertEqual(store.pendingDispatches.pending.first?.knownSessions, ["task-other"])

        // A row sent on another connection is neither listed nor sent from here.
        var ledger = PendingDispatchLedger()
        ledger.restore([PendingDispatch(id: "dispatch-relay", prompt: "sent through the relay", composerText: "sent through the relay",
                                        project: nil, provider: .claude, hostId: nil, connection: "relay:vapor.town",
                                        createdAtSecs: row.sentAtSecs, phase: .failed("no answer", .timedOut))],
                       interruptedMessage: "")
        store.pendingDispatches = ledger
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        await store.retryDispatch("dispatch-relay")
        XCTAssertEqual(UnansweredProtocol.fixture.requests("/dispatch"), 2, "nothing was sent")
        XCTAssertEqual(store.pendingDispatches.unsettled.map(\.id), ["dispatch-relay"], "it is kept for its own connection")
    }

    @MainActor
    func testAPromptWithNoSessionSurvivesARelaunch() async throws {
        let file = folder.appendingPathComponent(PendingDispatchFile.fileName)
        let (first, firstSession) = makeStore(file: file)
        await first.dispatchTask()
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
        let queued = PendingDispatch(id: "dispatch-kept", prompt: "write the release notes", composerText: "write the release notes",
                                     project: "vapor", provider: .codex, hostId: nil, createdAtSecs: 1_765_000_000)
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
                                createdAtSecs: 1_765_000_002, updatedAtSecs: 1_765_000_002)
        store.state.tasks = [opened]
        XCTAssertTrue(store.pendingDispatches.pending.isEmpty)
        XCTAssertEqual(store.pendingDispatches.rowKey(for: opened), "dispatch-kept")
        store.flushPendingDispatches()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    func testAStoreWithoutAFileWritesNothing() async {
        let (store, session) = makeStore()
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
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
        await store.dispatchTask()
        store.dispatchPrompt = "a second prompt"
        await store.dispatchTask()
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
