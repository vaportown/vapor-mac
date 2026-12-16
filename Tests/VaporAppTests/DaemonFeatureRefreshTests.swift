// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import os
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

private final class MetadataProbe: URLProtocol, @unchecked Sendable {
    static let replies = OSAllocatedUnfairLock(initialState: [(Int, String)]())
    static let requested = Notification.Name("DaemonFeatureRefreshTests.requested")
    static let cancelled = Notification.Name("DaemonFeatureRefreshTests.cancelled")
    static let offlineEndpoint = "http://127.0.0.1:32541"
    static let heldEndpoint = "http://127.0.0.1:32542"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        if url.absoluteString == Self.offlineEndpoint + "/v2/meta" {
            XCTFail("Offline store attempted a metadata request")
        }
        NotificationCenter.default.post(name: Self.requested, object: url)
        if url.absoluteString == Self.heldEndpoint + "/v2/meta" { return }
        let status: Int, body: Data
        if url.absoluteString == DaemonEndpoint.defaultLocal.rawString + "/v2/meta" {
            let next = Self.replies.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            guard let next else {
                XCTFail("Unexpected extra metadata request")
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            status = next.0
            body = Data("""
            {"version":"fixture","host":"\(next.1)","features":["local-notification-answer-v1","local-session-vapor-approve-v1","local-session-input-v1"]}
            """.utf8)
        } else {
            status = request.httpMethod == "GET" ? 200 : 405
            body = Data(#"{"version":"fixture","features":["example"]}"#.utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        NotificationCenter.default.post(name: Self.cancelled, object: request.url)
    }
}

final class DaemonFeatureRefreshTests: XCTestCase {
    @MainActor
    private func makeStore(allowConnections: Bool, endpoint: String) -> (PoolStore, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataProbe.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session,
                              environment: ["VAPOR_DAEMON_URL": endpoint, "VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: allowConnections)
        return (store, session)
    }

    private func metadata(_ event: Notification.Name, at endpoint: String) -> XCTestExpectation {
        expectation(forNotification: event, object: nil) { note in
            (note.object as? URL)?.absoluteString == endpoint + "/v2/meta"
        }
    }

    @MainActor
    func testOfflineVersionAndExplicitRefreshKeepThePreviewFeatures() async {
        let (store, session) = makeStore(allowConnections: false, endpoint: MetadataProbe.offlineEndpoint)
        defer { session.invalidateAndCancel() }
        let fixture = DaemonFeatures(version: "preview", features: ["example"], host: "sample")
        store.daemonFeatures = fixture

        store.daemonVersion = "0.7.18"
        let automatic = store.daemonFeaturesTask
        XCTAssertNil(automatic)
        await automatic?.value

        store.refreshDaemonFeatures()
        let explicit = store.daemonFeaturesTask
        XCTAssertNil(explicit)
        await explicit?.value
        XCTAssertEqual(store.daemonFeatures, fixture)
        XCTAssertEqual(store.daemonCapabilities.features, fixture)
    }

    @MainActor
    func testFieldSetupUsesOnlyTheManagedEndpointAndRechecksAtLaunch() throws {
        let (store, session) = makeStore(allowConnections: false, endpoint: DaemonEndpoint.defaultLocal.rawString)
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .local(.defaultLocal)
        store.daemonVersion = "0.7.19"
        let filter = "local-forum-quotes-origin-session-v1"
        let incomplete = DaemonFeatures(version: "0.7.19",
                                        features: DaemonCapabilitySet.requiredFeatures.filter { $0 != filter }.sorted())
        store.daemonFeatures = incomplete
        XCTAssertTrue(store.daemonCapabilities.needsUpdate)
        XCTAssertTrue(store.daemonUpdateMessage?.contains("Update vapord") == true)

        var scripts = [String]()
        func capture(_ script: String, _ prefix: String) { scripts.append(script) }
        store.installLocalDaemon(updating: "0.7.19", launchScript: capture)
        XCTAssertEqual(scripts.count, 1)

        for endpoint in ["http://127.0.0.1:32542", "http://localhost:7845", "unix:///tmp/fixture.sock", "https://example.invalid:7845"] {
            store.connectionModeOverride = .local(try XCTUnwrap(DaemonEndpoint.parse(endpoint)))
            XCTAssertFalse(store.daemonCapabilities.needsUpdate, endpoint)
            XCTAssertNil(store.daemonUpdateMessage, endpoint)
            if store.connectionMode.isLocalLoopback {
                XCTAssertEqual(store.daemonCapabilities.features, incomplete, endpoint)
                XCTAssertTrue(store.daemonCapabilities.supports(.accountDiscovery), endpoint)
            }
            store.installLocalDaemon(updating: "0.7.19", launchScript: capture)
            store.installLocalDaemon(launchScript: capture)
            XCTAssertEqual(scripts.count, 1, endpoint)
        }

        store.connectionModeOverride = .local(.defaultLocal)
        store.daemonFeatures = DaemonFeatures(version: "0.7.19", features: incomplete.features + [filter])
        XCTAssertFalse(store.daemonCapabilities.needsUpdate)
        store.installLocalDaemon(updating: "0.7.19", launchScript: capture)
        XCTAssertEqual(scripts.count, 1)
    }

    @MainActor
    func testConnectedRefreshCancelsThePreviousRequestAndReadsTheCurrentHost() async throws {
        let old = MetadataProbe.heldEndpoint
        let current = "http://127.0.0.1:32543"
        let (store, session) = makeStore(allowConnections: true, endpoint: old)
        defer { session.invalidateAndCancel() }
        let first = metadata(MetadataProbe.requested, at: old)
        store.daemonVersion = "0.7.18"
        let oldTask = try XCTUnwrap(store.daemonFeaturesTask)
        await fulfillment(of: [first], timeout: 2)

        let cancelled = metadata(MetadataProbe.cancelled, at: old)
        let replacement = metadata(MetadataProbe.requested, at: current)
        store.connectionModeOverride = .local(try XCTUnwrap(DaemonEndpoint.parse(current)))
        store.refreshDaemonFeatures()
        let currentTask = try XCTUnwrap(store.daemonFeaturesTask)
        await fulfillment(of: [cancelled, replacement], timeout: 2)
        await currentTask.value
        XCTAssertTrue(oldTask.isCancelled)
        XCTAssertEqual(store.daemonFeatures?.version, "fixture")
        XCTAssertEqual(store.daemonCapabilities.features?.features, ["example"])
    }

    // spec[verify naming.compat.features]
    @MainActor
    func testLiveQuestionsRecoverAfterMissedMetadataAndSameVersionHostReplacement() async throws {
        let (store, session) = makeStore(allowConnections: true, endpoint: DaemonEndpoint.defaultLocal.rawString)
        defer { session.invalidateAndCancel() }
        let first = "desk-K", next = "desk-\u{212A}"
        MetadataProbe.replies.withLock {
            $0 = [(503, ""), (200, first), (200, next), (200, next),
                  (503, ""), (503, ""), (200, "back"), (404, ""), (405, "")]
        }
        defer { MetadataProbe.replies.withLock { $0.removeAll() } }
        func hosts(_ id: String, started: Int = 1) throws {
            let row = HostSummary(hostId: id, name: "Desk", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 1)
            let payload: [String: Any] = ["kind": "http", "resource": "hosts", "status": 200,
                                          "sequence": 2, "started_sequence": started,
                                          "body": try JSONSerialization.jsonObject(with: JSONEncoder().encode([row]))]
            store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: JSONSerialization.data(withJSONObject: payload)))
        }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.sessionsLoaded = true
        try hosts(first)
        store.daemonVersion = "fixture"
        await store.daemonFeaturesTask?.value
        XCTAssertTrue(store.supportsSessionInput)
        XCTAssertEqual(store.notificationForms.map { Data($0.host.utf8) }, Data(first.utf8))
        let revision = store.sessionApprovalRevision

        let notes = try XCTUnwrap(store.daemonFeatures).features + ["notes-v1", "conversation-panel-v1"]
        store.daemonFeatures = DaemonFeatures(version: "fixture", features: notes, host: first)
        XCTAssertNotNil(store.meetingNotes(.menu), "An older host can use session notes")
        XCTAssertNil(store.confirmedNoteLibrary)
        store.daemonFeatures = DaemonFeatures(version: "fixture", features: notes + ["notes-library-v1"], host: first)
        XCTAssertEqual(store.confirmedNoteLibrary?.host, first, "The library can open with no active session")

        try hosts(next)
        XCTAssertNil(store.confirmedApprovalHost)
        XCTAssertNil(store.confirmedNoteLibrary, "A different host must confirm access before showing the library")
        XCTAssertNil(store.notificationForms)
        XCTAssertFalse(store.supportsSessionInput)
        try hosts(next)
        store.daemonVersion = "fixture"
        await store.daemonFeaturesTask?.value
        XCTAssertTrue(store.supportsSessionInput)
        XCTAssertGreaterThan(store.sessionApprovalRevision, revision)
        XCTAssertEqual(store.notificationForms.map { Data($0.host.utf8) }, Data(next.utf8))

        // Both lists arrive before the next render. Reusing the old capabilities
        // here would make a control available before the new read returned.
        try hosts(first)
        try hosts(next)
        XCTAssertNil(store.daemonFeatures)
        XCTAssertNil(store.notificationForms)
        await store.daemonFeaturesTask?.value
        XCTAssertTrue(store.supportsSessionInput)

        try hosts("back")
        await store.daemonFeaturesTask?.value
        XCTAssertNil(store.daemonFeatures)
        for _ in 0..<3 { try hosts("back"); store.daemonVersion = "fixture" }
        await store.daemonFeaturesTask?.value
        XCTAssertEqual(MetadataProbe.replies.withLock { $0.count }, 3)
        store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: Data(#"{"kind":"connected","sequence":1}"#.utf8)))
        await store.daemonFeaturesTask?.value
        XCTAssertEqual(store.daemonFeatures?.host, "back")
        XCTAssertNil(store.notificationForms)
        store.state.connection = .connected(hasInitialSnapshot: true)
        try hosts("stale", started: 0)
        XCTAssertFalse(store.state.hasCurrentHosts)
        XCTAssertNil(store.notificationForms, "Cached host rows cannot open the requests list")
        try hosts("back")
        await store.daemonFeaturesTask?.value
        XCTAssertEqual(store.notificationForms?.host, "back", "The list can reopen without a session or a waiting question")
        XCTAssertFalse(store.supportsSessionInput)
        XCTAssertEqual(MetadataProbe.replies.withLock { $0.count }, 2)

        for (host, left) in [("legacy", 1), ("older", 0)] {
            try hosts(host)
            await store.daemonFeaturesTask?.value
            XCTAssertNil(store.daemonFeatures)
            for _ in 0..<3 { try hosts(host); store.daemonVersion = "fixture" }
            await store.daemonFeaturesTask?.value
            XCTAssertEqual(MetadataProbe.replies.withLock { $0.count }, left)
        }
    }
}
