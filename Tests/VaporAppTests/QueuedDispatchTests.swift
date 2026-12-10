// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// Answers `/v1/dispatch` through the relay with a launching task, or refuses it.
private final class QueuedDispatchProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var succeeds = true
        private var dispatches = 0
        func reset(succeeds: Bool) { lock.withLock { self.succeeds = succeeds; dispatches = 0 } }
        func setSucceeds(_ value: Bool) { lock.withLock { succeeds = value } }
        func next() -> (ok: Bool, n: Int)? {
            lock.withLock { dispatches += 1; return (succeeds, dispatches) }
        }
        var dispatchCount: Int { lock.withLock { dispatches } }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        var status = path.hasSuffix("/v2/meta") ? 404 : 500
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
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class QueuedDispatchTests: XCTestCase {
    @MainActor
    func testAcceptedDispatchBecomesTheSessionUnderTheQueuedRowKey() async {
        let (store, session) = makeStore(succeeds: true)
        defer { session.invalidateAndCancel() }

        await store.dispatchAndWaitForRefresh()

        XCTAssertEqual(store.dispatchPrompt, "", "the composer clears on send")
        XCTAssertTrue(store.pendingDispatches.isEmpty, "the queued row became the session")
        let task = try? XCTUnwrap(store.state.tasks.first { $0.id == "task-1" })
        XCTAssertNotNil(task)
        if let task {
            XCTAssertTrue(store.pendingDispatches.rowKey(for: task).hasPrefix("dispatch-"),
                          "the session is drawn under its queued row's key, so the row morphs in place")
        }
        XCTAssertEqual(store.lastDispatchedTaskId, "task-1")
        XCTAssertFalse(store.isBusy, "dispatch never locks the rest of the panel")
    }

    @MainActor
    func testRefusedDispatchStaysListedAndCanBeRetriedOrEdited() async {
        let (store, session) = makeStore(succeeds: false)
        defer { session.invalidateAndCancel() }

        await store.dispatchAndWaitForRefresh()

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

    @MainActor
    func testFailedQueueWriteLeavesTheEditablePromptAndSendsNothing() async throws {
        let obstruction = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("fixture".utf8).write(to: obstruction)
        defer { try? FileManager.default.removeItem(at: obstruction) }
        let (store, session) = makeStore(succeeds: true, file: obstruction.appendingPathComponent("queue"))
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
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
        store.state.hosts = [HostSummary(hostId: "host_this_mac", name: "This Mac", online: true,
                                         lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
        store.dispatchPrompt = "fix the flaky test"
        return (store, session)
    }
}
