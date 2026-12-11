// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

private final class MetadataProbe: URLProtocol, @unchecked Sendable {
    static let requested = Notification.Name("DaemonFeatureRefreshTests.requested")
    static let cancelled = Notification.Name("DaemonFeatureRefreshTests.cancelled")
    static let heldEndpoint = "http://127.0.0.1:32542"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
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
        let endpoint = "http://127.0.0.1:32541"
        let (store, session) = makeStore(allowConnections: false, endpoint: endpoint)
        defer { session.invalidateAndCancel() }
        let fixture = DaemonFeatures(version: "preview", features: ["example"], host: "sample")
        store.daemonFeatures = fixture

        let automatic = metadata(MetadataProbe.requested, at: endpoint)
        automatic.isInverted = true
        store.daemonVersion = "0.7.18"
        await fulfillment(of: [automatic], timeout: 0.2)

        let explicit = metadata(MetadataProbe.requested, at: endpoint)
        explicit.isInverted = true
        store.refreshDaemonFeatures(followUps: 1)
        await fulfillment(of: [explicit], timeout: 0.2)
        XCTAssertEqual(store.daemonFeatures, fixture)
        XCTAssertEqual(store.daemonCapabilities.features, fixture)
    }

    @MainActor
    func testConnectedRefreshCancelsThePreviousRequestAndReadsTheCurrentHost() async throws {
        let old = MetadataProbe.heldEndpoint
        let current = "http://127.0.0.1:32543"
        let (store, session) = makeStore(allowConnections: true, endpoint: old)
        defer { session.invalidateAndCancel() }
        let first = metadata(MetadataProbe.requested, at: old)
        store.daemonVersion = "0.7.18"
        await fulfillment(of: [first], timeout: 2)

        let cancelled = metadata(MetadataProbe.cancelled, at: old)
        let replacement = metadata(MetadataProbe.requested, at: current)
        store.connectionModeOverride = .local(try XCTUnwrap(DaemonEndpoint.parse(current)))
        store.refreshDaemonFeatures()
        await fulfillment(of: [cancelled, replacement], timeout: 2)
        let deadline = ContinuousClock.now + .seconds(2)
        while store.daemonFeatures == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.daemonFeatures?.version, "fixture")
        XCTAssertEqual(store.daemonCapabilities.features?.features, ["example"])
    }
}
