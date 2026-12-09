import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// A daemon that takes requests and does not answer: every request times out.
private final class UnansweredProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var answers = false
        func reset() { lock.withLock { answers = false } }
        func answer() { lock.withLock { answers = true } }
        var isAnswering: Bool { lock.withLock { answers } }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard Self.fixture.isAnswering else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"accounts":[]}"#.utf8))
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
        XCTAssertEqual(row.metaLine, "No answer yet · the session may still open")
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
        XCTAssertTrue(store.isConnected, "a slow daemon is still connected")

        // An answer clears it.
        UnansweredProtocol.fixture.answer()
        await store.syncUsage(userInitiated: true)
        XCTAssertEqual(store.daemonTimeouts, 0)
        XCTAssertFalse(store.isDaemonAnsweringSlowly)
        XCTAssertEqual(store.connectionSubtitle, "vapord online")
    }

    @MainActor
    private func makeStore(file: URL? = nil, prompt: String = "fix the flaky test") -> (PoolStore, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnansweredProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: .local(.defaultLocal),
            pendingDispatchesURL: file)
        store.dispatchPrompt = prompt
        return (store, session)
    }
}
