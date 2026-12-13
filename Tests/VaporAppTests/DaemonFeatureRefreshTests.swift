// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

private final class MetadataProbe: URLProtocol, @unchecked Sendable {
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
        let status = request.httpMethod == "GET" ? 200 : 405
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"version":"fixture","features":["example"]}"#.utf8))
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
        let incomplete = DaemonFeatures(version: "0.7.19", features: [
            "history-turn-completion-v1", "local-forum-quotes-v1", "sessions-list-read-v1", "view-subscriptions-v1"
        ])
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
        store.daemonFeatures = DaemonFeatures(version: "0.7.19", features: incomplete.features + ["local-forum-quotes-origin-session-v1"])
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
}
