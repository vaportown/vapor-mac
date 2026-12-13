// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// Serves a local vapord that knows only `/v1/hosts`; every other path fails.
private final class LocalHostsProtocol: URLProtocol, @unchecked Sendable {
    static let body = Data(#"[{"host_id":"host_this_mac","name":"Fixture Mac","online":true,"last_seen_secs":1,"project_count":0,"active_tasks":0}]"#.utf8)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let found = request.url?.path == "/v1/hosts"
        let response = HTTPURLResponse(url: request.url!, statusCode: found ? 200 : 404, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: found ? Self.body : Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class LocalHostIdentityTests: XCTestCase {
    @MainActor
    func testQueuedSendDoesNotFollowAnEquivalentLookingHost() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalHostsProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false,
            connectionModeOverride: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"))
        store.state.connection = .connected(hasInitialSnapshot: true)
        let first = "caf\u{e9}", other = "cafe\u{301}"
        store.state.hosts = [first, other].map {
            HostSummary(hostId: $0, name: $0, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        store.state.selectedHostId = first
        store.dispatchPrompt = "Review the sample"
        XCTAssertTrue(DispatchBar.canDispatch(store))
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        store.state.selectedHostId = other
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.notice?.message, "The host changed. Review the draft before sending.")
        XCTAssertTrue(store.pendingDispatches.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "Review the sample")
    }

    @MainActor
    func testSpeechVocabularyRequiresTheExactLocalHostAndAFreshSnapshot() {
        let local = "caf\u{e9}", another = "cafe\u{301}"
        let store = PoolStore(environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [HostSummary(hostId: local, name: "This Mac", online: true, lastSeenSecs: 1,
                                        projectCount: 3, activeTasks: 0)]
        store.state.projects = [
            ProjectInfo(name: "Atlas", path: "/work/a", activeRexSession: false, hostId: local),
            ProjectInfo(name: "Legacy", path: "/work/b", activeRexSession: false),
            ProjectInfo(name: "Elsewhere", path: "/work/c", activeRexSession: false, worktreeOf: "Other", hostId: another),
        ]
        XCTAssertEqual(store.localSpeechVocabulary(), .init(projectNames: ["Atlas", "Legacy"], speakerNames: []))
        store.state.selectedHostId = another
        XCTAssertEqual(store.localSpeechVocabulary(), .init(projectNames: [], speakerNames: []))
        store.state.selectedHostId = local
        store.state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertEqual(store.localSpeechVocabulary(), .init(projectNames: [], speakerNames: []))
    }

    @MainActor
    func testExplicitWorkspaceLinkVerifiesTheFreshLoopbackHostEvenWhenTheCacheDisagrees() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalHostsProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        func link(_ host: String) throws -> WorkspacePageLink {
            let url = try XCTUnwrap(URL(string: "vapor://workspace/page?id=notes&plugin_id=example%2Fnotes&host_id=" + host))
            return try XCTUnwrap(WorkspacePageLink(url))
        }
        let stale = [HostSummary(hostId: "other", name: "Other", online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
        let matches = await client.canOpenWorkspaceLink(try link("host_this_mac"), knownHosts: stale)
        let mismatches = await client.canOpenWorkspaceLink(try link("other"), knownHosts: stale)
        XCTAssertTrue(matches)
        XCTAssertFalse(mismatches)
    }

    @MainActor
    func testLocalModeRecognizesAccountsPinnedToThisMac() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalHostsProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let actions = PoolStore.LocalResetActions(configure: { false }, restart: { 1 }, signIn: { _ in })
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845",
            "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false,
            connectionModeOverride: .local(.defaultLocal), localResetActions: actions)

        XCTAssertFalse(store.canManageLocalAccount(hostId: "host_this_mac"), "No host is verified before vapord answers.")
        store.refreshTasksAndProjects()
        let deadline = Date().addingTimeInterval(2)
        while store.state.hosts.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.state.hosts.map(\.hostId), ["host_this_mac"])
        XCTAssertTrue(store.canManageLocalAccount(hostId: "host_this_mac"),
                      "Accounts added with `vapor accounts add --host` keep reset sign-in on their own Mac.")
        XCTAssertFalse(store.canManageLocalAccount(hostId: "another-mac"))
        XCTAssertNil(store.state.selectedHostId, "One local host never turns on the Mac picker.")
    }
}
