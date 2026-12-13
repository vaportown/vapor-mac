// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// Local vapord reports this Mac; every relay request is recorded and refused.
private final class RemoteAttachmentProtocol: URLProtocol, @unchecked Sendable {
    static let localID = "caf\u{e9}"
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func reset() { lock.withLock { paths = [] } }
        func record(_ path: String) { lock.withLock { paths.append(path) } }
        var relayPaths: [String] { lock.withLock { paths.filter { $0.hasPrefix("/api/relay") } } }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.fixture.record(path)
        let local = request.url?.host == "127.0.0.1" && path == "/v1/hosts"
        let body = local ? Data(#"[{"host_id":"\#(Self.localID)","name":"This Mac","online":true,"last_seen_secs":1,"project_count":0,"active_tasks":0}]"#.utf8) : Data("{}".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: local ? 200 : (path.hasSuffix("/v2/meta") ? 404 : 500), httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class RemoteAttachmentTests: XCTestCase {
    @MainActor
    func testAttachmentsAreNotSentToAnotherMac() async {
        let (store, session) = makeStore(selectedHost: "another-mac")
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
        XCTAssertTrue(RemoteAttachmentProtocol.fixture.relayPaths.isEmpty, "Local paths must not reach another Mac.")
        XCTAssertEqual(store.composerAttachments.count, 1, "The draft stays so the person can fix the target.")
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testLocalPathsStayInTheDraftWhenOnlyTheHostSpellingMatches() async {
        let local = RemoteAttachmentProtocol.localID, different = "cafe\u{301}"
        let cases: [(String?, String)] = [(different, local), (local, different), (nil, different)]
        for (selected, listed) in cases {
            let (store, session) = makeStore(selectedHost: selected)
            defer { session.invalidateAndCancel() }
            store.state.hosts = [HostSummary(hostId: listed, name: "Studio", online: true,
                                             lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
            await store.dispatchTask()
            XCTAssertTrue(RemoteAttachmentProtocol.fixture.relayPaths.isEmpty)
            XCTAssertEqual(store.dispatchPrompt, "Look at this")
            XCTAssertEqual(store.composerAttachments.map(\.path), ["/tmp/fixture.txt"])
        }
    }

    @MainActor
    func testAttachmentsGoToThisMacThroughTheRelay() async {
        let (store, session) = makeStore(selectedHost: RemoteAttachmentProtocol.localID)
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
        XCTAssertEqual(RemoteAttachmentProtocol.fixture.relayPaths, ["/api/relay/v2/meta", "/api/relay/v1/dispatch"])
    }

    @MainActor
    func testWithOneMacTheHiddenPickerIsNotRequired() async {
        let (store, session) = makeStore(selectedHost: nil)
        defer { session.invalidateAndCancel() }
        await store.dispatchTask()
        XCTAssertEqual(RemoteAttachmentProtocol.fixture.relayPaths, ["/api/relay/v2/meta", "/api/relay/v1/dispatch"])
    }

    @MainActor
    private func makeStore(selectedHost: String?) -> (PoolStore, URLSession) {
        RemoteAttachmentProtocol.fixture.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteAttachmentProtocol.self]
        let session = URLSession(configuration: configuration)
        let mode = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture-token")
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false, connectionModeOverride: mode)
        store.state.hosts = [HostSummary(hostId: RemoteAttachmentProtocol.localID, name: "This Mac", online: true,
                                         lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
        store.state.selectedHostId = selectedHost
        store.dispatchPrompt = "Look at this"
        store.composerAttachments = [ComposerAttachment(kind: .file, path: "/tmp/fixture.txt")]
        return (store, session)
    }
}
