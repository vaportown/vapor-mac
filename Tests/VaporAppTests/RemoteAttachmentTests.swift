// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

/// Local vapord reports this Mac; every relay request is recorded and refused.
private final class RemoteAttachmentProtocol: URLProtocol, @unchecked Sendable {
    static let localID = "caf\u{e9}"
    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func reset() { lock.withLock { paths = [] } }
        func record(_ path: String) { lock.withLock { paths.append(path) } }
        var requests: [String] { lock.withLock { paths } }
        var relayPaths: [String] { lock.withLock { paths.filter { $0.hasPrefix("/api/relay") } } }
    }
    static let fixture = Fixture()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.fixture.record(path)
        // Even a remote daemon can report the same host ID.
        let local = path == "/v1/hosts"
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
    // spec[verify writing.send.draft-only]
    @MainActor
    func testRecoveredLocalAttachmentCannotBeSentToADirectRemoteDaemon() async throws {
        let (store, session) = makeStore(selectedHost: nil)
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .local(.defaultLocal)
        let draft = store.currentDraft, original = draft.body
        XCTAssertTrue(draft.consume(revision: draft.revision))
        store.connectionModeOverride = .local(try XCTUnwrap(DaemonEndpoint.parse("http://studio.example:7845")))
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.selectedProvider = .claude
        XCTAssertTrue(store.currentDraft.use(try XCTUnwrap(store.currentDraft.previous(.submitted))))
        XCTAssertFalse(DispatchBar.canDispatch(store))
        await store.dispatchTask()
        XCTAssertEqual(store.currentDraft.body, original)
        XCTAssertTrue(store.pendingDispatches.pending.isEmpty)
        XCTAssertTrue(RemoteAttachmentProtocol.fixture.requests.isEmpty)
        store.composerAttachments = []
        XCTAssertTrue(DispatchBar.canDispatch(store))
        await store.dispatchTask()
        XCTAssertEqual(RemoteAttachmentProtocol.fixture.requests, ["/v1/dispatch"])
    }

    // spec[verify ui.action.check-before-repeat]
    @MainActor
    func testAStoredAttemptCannotRetryLocalPathsOnADirectRemoteDaemon() async throws {
        let (store, session) = makeStore(selectedHost: nil)
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .local(try XCTUnwrap(DaemonEndpoint.parse("http://studio.example:7845")))
        let row = PendingDispatch(prompt: ComposerPrompt.assemble(text: "Look", attachments: store.composerAttachments),
            composerText: "Look", attachments: store.composerAttachments, project: nil, provider: .codex, hostId: nil,
            connection: store.connectionMode.connectionKey, createdAtSecs: 1, phase: .failed("Offline", .refused))
        store.pendingDispatches.enqueue(row)
        await store.retryDispatch(row)
        XCTAssertTrue(RemoteAttachmentProtocol.fixture.requests.isEmpty)
        XCTAssertEqual(store.pendingDispatches.pending.first?.attachments, row.attachments)
        XCTAssertTrue(store.pendingDispatches.pending.first?.isFailed == true)
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testEditingAFailedPromptRejectsFilesDroppedOnTheEmptyComposer() {
        let (store, session) = makeStore(selectedHost: nil)
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .local(.defaultLocal)
        let draft = store.currentDraft
        XCTAssertTrue(draft.consume(revision: draft.revision))
        let file = ComposerAttachment(kind: .file, path: "/tmp/original.txt")
        let row = PendingDispatch(prompt: ComposerPrompt.assemble(text: "First", attachments: [file]),
            composerText: "First", attachments: [file], project: nil, provider: .codex, hostId: nil,
            connection: store.connectionMode.connectionKey, createdAtSecs: 1, phase: .failed("Offline", .refused))
        store.pendingDispatches.enqueue(row)
        let editor = UUID()
        draft.compositionChanged(editor, active: true)
        XCTAssertFalse(store.editFailedDispatch(row.id))
        XCTAssertEqual(store.pendingDispatches.pending.first?.id, row.id)
        draft.compositionChanged(editor, active: false)
        let previous = DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator()).composerAttachments
        XCTAssertTrue(store.editFailedDispatch(row.id))
        previous.wrappedValue.append(ComposerAttachment(kind: .file, path: "/tmp/late.txt"))
        XCTAssertEqual(store.composerAttachments, [file])
        XCTAssertEqual(store.dispatchPrompt, row.composerText)
    }

    // spec[verify writing.send.draft-only]
    @MainActor
    func testLateFilesStayWithTheDocumentAndHostThatRequestedThem() throws {
        let (store, session) = makeStore(selectedHost: nil)
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .local(.defaultLocal)
        let bar = DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator())
        let first = bar.composerAttachments
        store.dispatchPrompt += " again"
        let extra = ComposerAttachment(kind: .file, path: "/tmp/second.txt")
        first.wrappedValue.append(extra)
        XCTAssertEqual(store.composerAttachments.map(\.path), ["/tmp/fixture.txt", extra.path])
        XCTAssertTrue(store.currentDraft.consume(revision: store.currentDraft.revision))
        store.dispatchPrompt = "Next"
        first.wrappedValue.append(extra)
        XCTAssertTrue(store.composerAttachments.isEmpty)

        let second = bar.composerAttachments
        store.selectHost("other")
        store.selectHost(nil)
        second.wrappedValue.append(extra)
        XCTAssertTrue(store.composerAttachments.isEmpty)
        let third = bar.composerAttachments
        store.connectionModeOverride = .local(try XCTUnwrap(DaemonEndpoint.parse("http://studio.example:7845")))
        store.connectionModeOverride = .local(.defaultLocal)
        third.wrappedValue.append(extra)
        XCTAssertTrue(store.composerAttachments.isEmpty)
        bar.composerAttachments.wrappedValue.append(extra)
        XCTAssertEqual(store.composerAttachments, [extra])
    }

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

    // spec[verify writing.send.draft-only]
    @MainActor
    func testRelayAttachmentsRequireOneCurrentLocalDestination() async {
        for change in 0...3 {
            let (store, session) = makeStore(selectedHost: RemoteAttachmentProtocol.localID)
            defer { session.invalidateAndCancel() }
            switch change {
            case 0: store.daemonURLString = "http://studio.example:7845"
            case 1: store.state.connection = .connected(hasInitialSnapshot: false)
            case 2: store.state.hosts += store.state.hosts
            default:
                store.state.hosts = [HostSummary(hostId: RemoteAttachmentProtocol.localID, name: "This Mac",
                                                 online: false, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)]
            }
            await store.dispatchTask()
            if change == 0 { XCTAssertTrue(RemoteAttachmentProtocol.fixture.requests.isEmpty) }
            XCTAssertTrue(RemoteAttachmentProtocol.fixture.relayPaths.isEmpty, "case \(change)")
            XCTAssertEqual(store.composerAttachments.map(\.path), ["/tmp/fixture.txt"])
            XCTAssertEqual(store.dispatchPrompt, "Look at this")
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
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.selectedHostId = selectedHost
        store.dispatchPrompt = "Look at this"
        store.composerAttachments = [ComposerAttachment(kind: .file, path: "/tmp/fixture.txt")]
        return (store, session)
    }
}
