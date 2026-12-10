// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// Records every request and refuses it, so a dispatch that reaches the daemon shows up.
private final class RecordingProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var paths: [String] = []
    private static let lock = NSLock()
    static func reset() { lock.withLock { paths = [] } }
    static var recorded: [String] { lock.withLock { paths } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.paths.append(request.url?.path ?? "") }
        let response = HTTPURLResponse(url: request.url!, statusCode: request.url?.path == "/v2/meta" ? 404 : 500, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class RexSetupTests: XCTestCase {
    @MainActor
    private func makeStore(rex: URL?) -> (PoolStore, URLSession) {
        RecordingProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session, environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: false,
                              connectionModeOverride: .local(.defaultLocal), locateRex: { rex })
        store.dispatchPrompt = "Fix the flaky test"
        return (store, session)
    }

    @MainActor
    func testDispatchWithoutRexOffersTheInstallAndKeepsThePrompt() async {
        let (store, session) = makeStore(rex: nil)
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
        XCTAssertFalse(RecordingProtocol.recorded.contains("/v1/dispatch"), "Nothing is sent to vapord without Rex.")
        XCTAssertEqual(store.dispatchPrompt, "Fix the flaky test")
        XCTAssertEqual(store.notice?.primaryAction?.label, "Install Rex")
        XCTAssertEqual(store.setupChecklist?.rexInstalled, false)
        XCTAssertEqual(store.setupChecklist?.canDispatch, false)
    }

    @MainActor
    func testDispatchWithRexGoesToTheDaemon() async {
        let (store, session) = makeStore(rex: URL(fileURLWithPath: "/Applications/Rex.app"))
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
        XCTAssertNotEqual(store.notice?.primaryAction?.label, "Install Rex")
        XCTAssertTrue(RecordingProtocol.recorded.contains("/v1/dispatch"), "The dispatch reaches vapord.")
    }

    @MainActor
    func testRexStepComesBackAfterHideUntilRexIsInstalled() {
        let (store, session) = makeStore(rex: nil)
        defer { session.invalidateAndCancel() }
        let saved = UserDefaults.standard.object(forKey: PoolStore.setupHiddenKey)
        store.isSetupHidden = true
        defer { UserDefaults.standard.set(saved, forKey: PoolStore.setupHiddenKey) }
        // Not connected: the service step is open and the Rex step still shows despite Hide.
        XCTAssertTrue(store.showsSetup)
    }
}
