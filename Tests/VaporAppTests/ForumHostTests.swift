// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
@testable import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

/// All requests, including the read after a write, use a synthetic transport.
private final class ForumHostProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var requests: [URLRequest] = []
    @MainActor static var beforeReply: (@MainActor () async -> Void)?
    @MainActor static var wrongProject = false
    @MainActor static var rejectRefresh = false
    @MainActor static var denyNext: Int?
    @MainActor static var empty = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let request = self.request
        let url = request.url!
        let reply: @Sendable (String?, Int) -> Void = { text, status in
            guard let text else {
                self.client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(text.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
        Task { @MainActor in
            guard url.path.contains("/forum/") else { reply(nil, 200); return }
            Self.requests.append(request)
            let action = Self.beforeReply
            Self.beforeReply = nil
            let status = Self.denyNext
            Self.denyNext = nil
            await action?()
            if let status { reply("{}", status); return }
            let json: String
            if url.path.hasSuffix("/forum/snapshot") {
                guard !Self.rejectRefresh else { reply(nil, 200); return }
                if Self.empty {
                    reply(#"{"tasks":[],"posts":[],"decisions":[],"threads":[],"questions":[]}"#, 200)
                    return
                }
                json = """
                {"tasks":[],"posts":[],"decisions":[],
                 "threads":[{"id":"t","project":"demo","title":"Build","created_by":"Owner","status":"open","created_at_secs":1,"updated_at_secs":2}],
                 "questions":[{"id":"q","project":"demo","question":"Run?","audience":"owner","author":"agent","created_at_secs":1,"updated_at_secs":2}]}
                """
            } else if url.path.hasSuffix("/forum/posts") {
                json = #"{"id":"p","project":"demo","thread_id":"t","author":"owner","body":"Run","created_at_secs":3}"#
            } else if url.path.hasSuffix("/forum/questions/q/answer") {
                json = #"{"id":"q","project":"demo","question":"Run?","audience":"owner","author":"agent","answer":"Run","created_at_secs":1,"updated_at_secs":3}"#
            } else {
                reply(nil, 200)
                return
            }
            let text = Self.wrongProject ? json.replacingOccurrences(of: "demo", with: "elsewhere") : json
            reply(text, 200)
        }
    }
}

final class ForumHostTests: XCTestCase {
    private func host(_ id: String, online: Bool = true) -> HostSummary {
        HostSummary(hostId: id, name: "Mac", online: online, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
    }

    @MainActor private func fixture() -> (PoolStore, URLSession) {
        ForumHostProtocol.requests = []
        ForumHostProtocol.beforeReply = nil
        ForumHostProtocol.wrongProject = false
        ForumHostProtocol.denyNext = nil
        ForumHostProtocol.rejectRefresh = false
        ForumHostProtocol.empty = false
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ForumHostProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1",
                                                              "VAPOR_MAC_LOG_PATH": "/dev/null"], locateRex: { nil })
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [host("A")]
        return (store, session)
    }

    // spec[verify ui.empty.next-action]
    @MainActor func testVisibleForumRecoversWithoutWritingOrFollowingAnotherMac() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        let origin = store.currentForumConnection
        var visible = false
        await store.watchForum(origin, visible: { visible }) { _ in XCTFail("Hidden Forum read"); throw CancellationError() }
        XCTAssertTrue(ForumHostProtocol.requests.isEmpty)
        visible = true
        ForumHostProtocol.rejectRefresh = true
        var waits: [Duration] = []
        await store.watchForum(origin, visible: { visible }) { delay in
            waits.append(delay)
            switch waits.count {
            case 1:
                guard case .failed = store.forumReadState else { XCTFail(); throw CancellationError() }
                ForumHostProtocol.rejectRefresh = false
            case 2:
                XCTAssertFalse(store.forumSnapshot.threads.isEmpty)
                ForumHostProtocol.rejectRefresh = true
            case 3:
                XCTAssertTrue(store.forumUpdateFailed)
                XCTAssertFalse(store.forumSnapshot.threads.isEmpty)
                ForumHostProtocol.rejectRefresh = false
                ForumHostProtocol.empty = true
            case 4:
                XCTAssertFalse(store.forumUpdateFailed)
                XCTAssertTrue(store.forumSnapshot.threads.isEmpty)
                visible = false
            default: XCTFail("Reading a hidden window"); throw CancellationError()
            }
        }
        XCTAssertEqual(waits, [.seconds(15), .seconds(5), .seconds(15), .seconds(5)])
        visible = true
        let another = host("B")
        await store.watchForum(origin, visible: { visible }) { _ in store.state.hosts = [another] }
        XCTAssertNil(store.forumConnection)
        XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), Array(repeating: "GET", count: 5))
    }

    @MainActor func testRefusedForumAccessWaitsForAnExplicitRetry() async {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        ForumHostProtocol.denyNext = 403
        for _ in 0..<2 {
            await store.watchForum(store.currentForumConnection, visible: { true }) { _ in XCTFail(); throw CancellationError() }
        }
        XCTAssertEqual(ForumHostProtocol.requests.count, 1)
        XCTAssertNil(store.automaticForumReadID)
        await store.openForum()
        XCTAssertNotNil(store.automaticForumReadID)
        XCTAssertEqual(store.forumReadState, .ready)
    }

    // spec[verify ui.empty.next-action] spec[verify compose.send.observed-revision]
    @MainActor func testFailedForumUpdateKeepsDraftAndBlocksWritesUntilTheMacReplies() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let question = try XCTUnwrap(store.forumSnapshot.questions.first)
        let draft = ForumDrafts.Destination(.reply, project: thread.project, id: thread.id)
        store.forumDrafts[draft].text = "Draft"
        store.selectedForumThreadId = thread.id
        ForumHostProtocol.rejectRefresh = true
        await store.openForum()
        ForumHostProtocol.rejectRefresh = false
        XCTAssertEqual(store.forumReadState, .ready)
        XCTAssertTrue(store.forumSnapshot.containsThread(thread))
        XCTAssertEqual(store.selectedForumThreadId, thread.id)
        let sent = await store.postForumReply(thread: thread, bodyMd: "Stale")
        let answered = await store.answerForumQuestion(question, answer: "Stale", keepDecision: false)
        XCTAssertFalse(sent || answered)
        XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "GET"])
        await store.openForum()
        XCTAssertEqual(store.forumDrafts[draft].text, "Draft")
        let posted = await store.postForumReply(thread: thread, bodyMd: "Draft")
        XCTAssertTrue(posted)
    }

    // spec[verify forum.human.starts-session] spec[verify ui.action.confirm-spend]
    @MainActor func testOldPostMenuAndConfirmationCannotStartOnStaleDataOrAnotherMac() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        let post = ForumPost(id: "p", threadId: "t", project: "demo", authorLabel: "Agent", bodyMd: "Plan", createdAt: 1)
        func presentPost() async -> VaporMenuItem {
            await store.openForum()
            store.state.projects = [ProjectInfo(name: post.project, path: "/fixture/demo", activeRexSession: false, hostId: nil)]
            store.forumSnapshot.posts = [post]
            store.selectedForumThreadId = post.threadId
            return ForumPostSessionActions(post: post, store: store, menus: VaporOverlayCoordinator()).startMenuItem
        }

        let oldMenu = await presentPost()
        oldMenu.action()
        let oldStart = try XCTUnwrap(store.forumSessionConfirmation)
        ForumHostProtocol.rejectRefresh = true
        await store.openForum()
        ForumHostProtocol.rejectRefresh = false
        XCTAssertNil(store.forumSessionConfirmation)
        oldMenu.action()
        XCTAssertNil(store.forumSessionConfirmation)
        XCTAssertEqual(store.forumSnapshot.posts, [post])
        await store.confirmForumSession(oldStart)
        store.state.hosts = [host("B")]
        let newMenu = await presentPost()
        oldMenu.action()
        XCTAssertNil(store.forumSessionConfirmation)
        newMenu.action()
        XCTAssertEqual(store.forumSessionConfirmation?.target.host, "B")
        XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "GET", "GET"])
    }

    // spec[verify ui.empty.next-action]
    @MainActor func testOnlyAConfirmedReadCanShowAnEmptyForum() async {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        XCTAssertEqual(store.forumReadState, .loading)
        ForumHostProtocol.rejectRefresh = true
        await store.openForum()
        guard case .failed = store.forumReadState else { return XCTFail("A failed read needs a retry") }
        XCTAssertNil(store.forumConnection)
        ForumHostProtocol.rejectRefresh = false
        ForumHostProtocol.empty = true
        ForumHostProtocol.beforeReply = { XCTAssertEqual(store.forumReadState, .loading) }
        await store.openForum()
        XCTAssertEqual(store.forumReadState, .ready)
        XCTAssertEqual(store.forumSnapshot, ForumSnapshot())
        XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "GET"])
        store.state.hosts = [host("A"), host("B")]
        XCTAssertEqual(store.forumReadState, .chooseMac)
        store.state.connection = .disconnected
        XCTAssertEqual(store.forumReadState, .disconnected)
        store.state.subscriptionRequired = true
        XCTAssertEqual(store.forumReadState, .restricted)
    }

    @MainActor func testFailedReadCannotSupplyAnErrorForAnotherMacOrReplaceAConfirmedThread() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        ForumHostProtocol.rejectRefresh = true
        let other = host("B")
        ForumHostProtocol.beforeReply = { store.state.hosts = [other] }
        await store.openForum()
        XCTAssertEqual(store.forumReadState, .loading)
        ForumHostProtocol.rejectRefresh = false
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        store.selectedForumThreadId = thread.id
        ForumHostProtocol.rejectRefresh = true
        await store.openForum()
        XCTAssertEqual(store.forumReadState, .ready)
        XCTAssertEqual(store.selectedForumThreadId, thread.id)
        XCTAssertTrue(store.forumSnapshot.containsThread(thread))
    }

    // spec[verify ui.empty.next-action]
    @MainActor func testDeniedForumReadsAndWritesRetireTheReaderAndPreventFurtherWrites() async throws {
        for paired in [false, true] {
            for status in [401, 402, 403] {
                for writing in [false, true] {
                    let (store, session) = fixture()
                    defer { session.invalidateAndCancel() }
                    if paired {
                        store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
                    }
                    await store.openForum()
                    let original = store.currentForumConnection
                    let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
                    store.selectedForumThreadId = thread.id
                    store.forumFilter = "private"
                    ForumHostProtocol.denyNext = status
                    if writing {
                        let posted = await store.postForumReply(thread: thread, bodyMd: "Reply")
                        XCTAssertFalse(posted)
                    } else {
                        await store.openForum()
                    }
                    XCTAssertNil(store.forumConnection)
                    XCTAssertNotEqual(store.currentForumConnection, original)
                    XCTAssertEqual(store.forumSnapshot, ForumSnapshot())
                    XCTAssertNil(store.selectedForumThreadId)
                    XCTAssertEqual(store.forumFilter, "")
                    XCTAssertNotEqual(store.forumReadState, .ready)
                    XCTAssertEqual(store.state.subscriptionRequired, status == 402)
                    if status == 403 {
                        XCTAssertTrue(store.isConnected, "A Forum refusal must leave the connection available")
                        XCTAssertEqual(store.state.hosts.map(\.hostId), ["A"])
                        guard case .failed = store.forumReadState else {
                            XCTFail("A Forum refusal must offer Retry on the same host")
                            continue
                        }
                    }
                    let stale = await store.postForumReply(thread: thread, bodyMd: "Stale")
                    XCTAssertFalse(stale)
                    XCTAssertEqual(ForumHostProtocol.requests.count, 2)
                    if status == 403 {
                        await store.openForum()
                        XCTAssertEqual(store.forumReadState, .ready)
                        XCTAssertEqual(ForumHostProtocol.requests.last?.httpMethod, "GET")
                    }
                }
            }
        }
    }

    @MainActor func testLocalForumDenialAllowsExplicitRetryAndFreshLoadAfterReconnect() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        ForumHostProtocol.denyNext = 403
        await store.openForum()
        guard case .failed = store.forumReadState else { return XCTFail("Offer a retry on this Mac") }
        XCTAssertTrue(store.isConnected)
        await store.openForum()
        XCTAssertEqual(store.forumReadState, .ready)
        ForumHostProtocol.denyNext = 401
        await store.openForum()
        store.state.connection = .disconnected
        store.state.connection = .connected(hasInitialSnapshot: true)
        XCTAssertEqual(store.forumReadState, .loading)
        await store.openForum()
        XCTAssertEqual(store.forumReadState, .ready)
        XCTAssertEqual(ForumHostProtocol.requests.count, 5)
    }

    @MainActor func testDeniedRefreshAfterAWriteCannotPublishAReceiptOnTheRetiredVisit() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        ForumHostProtocol.beforeReply = { ForumHostProtocol.denyNext = 403 }
        _ = await store.postForumReply(thread: thread, bodyMd: "Reply")
        XCTAssertNil(store.lastForumReply)
        XCTAssertNil(store.forumConnection)
        XCTAssertEqual(store.forumSnapshot, ForumSnapshot())
        XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "POST", "GET"])
    }

    @MainActor func testLateForumDenialCannotCloseANewerVisitToTheSameMac() async throws {
        for writing in [false, true] {
            let (store, session) = fixture()
            defer { session.invalidateAndCancel() }
            await store.openForum()
            let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
            let a = host("A"), b = host("B")
            ForumHostProtocol.denyNext = 402
            ForumHostProtocol.beforeReply = {
                store.state.hosts = [b]
                store.state.hosts = [a]
                await store.openForum()
            }
            if writing {
                let posted = await store.postForumReply(thread: thread, bodyMd: "Reply")
                XCTAssertFalse(posted)
            } else {
                await store.openForum()
            }
            XCTAssertFalse(store.state.subscriptionRequired)
            XCTAssertEqual(store.forumReadState, .ready)
            XCTAssertTrue(store.forumSnapshot.containsThread(thread))
        }
    }

    @MainActor func testPairedForumWritesNeedOneCurrentOnlineHostWithoutDroppingTheThread() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        store.state.selectedHostId = "A"
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let question = try XCTUnwrap(store.forumSnapshot.questions.first)
        let visit = store.currentForumConnection
        store.selectedForumThreadId = thread.id
        func checkBlocked() async {
            let posted = await store.postForumReply(thread: thread, bodyMd: "Reply")
            let answered = await store.answerForumQuestion(question, answer: "Answer", keepDecision: false)
            XCTAssertFalse(posted || answered)
            XCTAssertEqual(ForumHostProtocol.requests.count, 1)
            XCTAssertEqual(store.currentForumConnection, visit)
            XCTAssertEqual(store.selectedForumThreadId, thread.id)
            XCTAssertTrue(store.forumSnapshot.containsThread(thread))
        }
        store.state.connection = .connected(hasInitialSnapshot: false)
        await checkBlocked()
        store.state.awaitingHosts = true
        store.state.connection = .connected(hasInitialSnapshot: true)
        await checkBlocked()
        store.state.awaitingHosts = false
        store.state.hosts = [host("A"), host("A")]
        await checkBlocked()
        store.state.hosts = [.init(hostId: "A", name: "Mac", online: false, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)]
        await checkBlocked()
        store.state.hosts = [host("A")]
        let posted = await store.postForumReply(thread: thread, bodyMd: "Reply")
        XCTAssertTrue(posted)
        XCTAssertEqual(ForumHostProtocol.requests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    // spec[verify field.forum.discussions]
    @MainActor func testWakeKeepsTheForumEditorOnTheSameMac() {
        for mode in [RelayConnectionMode.local(.defaultLocal), .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")] {
            let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"],
                                  allowConnections: false, connectionModeOverride: mode)
            store.start()
            let original = host("é")
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [original],
                                    selectedHostId: mode.isCloudRelay ? original.hostId : nil)
            store.selectedForumThreadId = "draft"
            let editor = store.currentForumConnection
            let read = store.forumRefreshID
            XCTAssertNotNil(read)
            for _ in 0..<2 {
                store.retryTransport(preservingNotice: true)
                XCTAssertEqual(store.currentForumConnection, editor)
                XCTAssertTrue(store.state.hosts.isEmpty)
                XCTAssertNil(store.forumConnection)
                store.state.awaitingHosts = true
                store.state.connection = .connected(hasInitialSnapshot: true)
                XCTAssertEqual(store.currentForumConnection, editor)
            }
            PoolReducer.setHosts(state: &store.state, hosts: [original])
            XCTAssertEqual(store.currentForumConnection, editor)
            XCTAssertEqual(store.selectedForumThreadId, "draft")
            // SwiftUI can see both state changes in one frame.
            XCTAssertNotEqual(store.forumRefreshID, read)
            store.retryTransport()
            store.state.awaitingHosts = true
            store.state.connection = .connected(hasInitialSnapshot: true)
            XCTAssertEqual(store.currentForumConnection, editor)
            PoolReducer.setHosts(state: &store.state, hosts: [host("e\u{301}")])
            XCTAssertNotEqual(store.currentForumConnection, editor)
            XCTAssertNil(store.selectedForumThreadId)
        }
    }

    // spec[verify writing.body.exact] spec[verify field.forum.discussions]
    @MainActor func testSavingTheSameAddressKeepsForumDraftsOnlyUntilTheMacIsRemoved() {
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let reply = ForumDrafts.Destination(.reply, project: "demo", id: "t")
        let answer = ForumDrafts.Destination(.answer(Data("Run?".utf8)), project: "demo", id: "q")
        let a = host("A")
        for selected in [false, true] {
            let store = PoolStore(environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": "/dev/null"],
                                  allowConnections: false, connectionModeOverride: mode)
            store.start()
            func receive(_ hosts: [HostSummary]) {
                store.state.awaitingHosts = true
                store.state.connection = .connected(hasInitialSnapshot: true)
                PoolReducer.setHosts(state: &store.state, hosts: hosts)
            }
            receive([a])
            if selected { store.selectHost("A") }
            store.forumDrafts[reply].text = "  Reply\n"
            store.forumDrafts[answer].text = "Later"
            store.forumDrafts[answer].keepDecision = true
            let editor = store.currentForumConnection
            store.retryTransport(preservingNotice: true)
            receive([a])
            let address = store.daemonURLString
            store.daemonURLString = address
            for _ in 0..<2 {
                let visit = store.forumActionVisit
                store.reconnect()
                XCTAssertTrue(store.state.hosts.isEmpty)
                XCTAssertEqual(store.currentForumConnection, editor)
                XCTAssertNotEqual(store.forumActionVisit, visit)
                XCTAssertNil(store.forumConnection)
                XCTAssertFalse(store.canRefreshForum)
            }
            receive([a])
            XCTAssertEqual(store.forumDrafts[reply].text, "  Reply\n")
            XCTAssertEqual(store.forumDrafts[answer].text, "Later")
            XCTAssertTrue(store.forumDrafts[answer].keepDecision)
            store.reconnect()
            receive(selected ? [a, a] : [])
            receive([a])
            XCTAssertTrue(store.forumDrafts[reply].text.isEmpty)
            XCTAssertTrue(store.forumDrafts[answer].text.isEmpty)
            XCTAssertFalse(store.forumDrafts[answer].keepDecision)
        }
    }

    @MainActor func testAReconnectingForumCannotReadFromSavedMacNames() async {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        store.state.awaitingHosts = true
        await store.openForum()
        XCTAssertTrue(ForumHostProtocol.requests.isEmpty)
        XCTAssertNil(store.forumConnection)
        store.state.awaitingHosts = false
        await store.openForum()
        XCTAssertEqual(ForumHostProtocol.requests.count, 1)
        XCTAssertEqual(store.forumReadState, .ready)
    }

    @MainActor func testLateForumReadsAndRepliesCannotCrossAHostRefresh() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        let refresh: @MainActor () async -> Void = {
            store.state.awaitingHosts = true
            store.state.awaitingHosts = false
        }
        let firstRead = store.forumRefreshID
        ForumHostProtocol.beforeReply = refresh
        await store.openForum()
        XCTAssertNotEqual(store.forumRefreshID, firstRead)
        XCTAssertNil(store.forumConnection)
        XCTAssertEqual(store.forumSnapshot, ForumSnapshot())
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        store.state.awaitingHosts = true
        let blocked = await store.postForumReply(thread: thread, bodyMd: "Wait")
        XCTAssertFalse(blocked)
        XCTAssertEqual(ForumHostProtocol.requests.count, 2)
        store.state.awaitingHosts = false
        ForumHostProtocol.beforeReply = refresh
        let posted = await store.postForumReply(thread: thread, bodyMd: "Run")
        XCTAssertFalse(posted)
        XCTAssertNil(store.lastForumReply)
        XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "GET", "POST"])
    }

    @MainActor func testReconnectFencesAnOldRefreshAndPostWithoutLosingTheVisit() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let visit = store.currentForumConnection
        let reconnect: @MainActor () async -> Void = {
            store.state.connection = .connected(hasInitialSnapshot: false)
            store.state.connection = .connected(hasInitialSnapshot: true)
        }
        ForumHostProtocol.beforeReply = reconnect
        ForumHostProtocol.denyNext = 402
        await store.openForum()
        XCTAssertFalse(store.state.subscriptionRequired)
        ForumHostProtocol.beforeReply = reconnect
        let posted = await store.postForumReply(thread: thread, bodyMd: "From an old connection")
        XCTAssertFalse(posted)
        XCTAssertNil(store.lastForumReply)
        XCTAssertEqual(store.currentForumConnection, visit)
        XCTAssertTrue(store.forumSnapshot.containsThread(thread))
        XCTAssertEqual(ForumHostProtocol.requests.count, 3)

        // Once the Mac confirmed the POST, reconnecting during its follow-up
        // read must not offer to post the same draft again.
        ForumHostProtocol.beforeReply = { ForumHostProtocol.beforeReply = reconnect }
        let before = ForumHostProtocol.requests.count
        let confirmed = await store.postForumReply(thread: thread, bodyMd: "Received")
        XCTAssertTrue(confirmed)
        XCTAssertNotNil(store.lastForumReply)
        XCTAssertEqual(ForumHostProtocol.requests.dropFirst(before).map(\.httpMethod), ["POST", "GET"])
    }

    // spec[verify writing.body.exact]
    @MainActor func testSnapshotAndBothWritesNameTheSoleMacEvenWithoutAFilter() async throws {
        for paired in [false, true] {
            let (store, session) = fixture()
            defer { session.invalidateAndCancel() }
            if paired {
                store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
            }
            await store.openForum()
            let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
            let question = try XCTUnwrap(store.forumSnapshot.questions.first)
            let posted = await store.postForumReply(thread: thread, bodyMd: "Run")
            let answered = await store.answerForumQuestion(question, answer: "Run", keepDecision: false)
            XCTAssertTrue(posted && answered)
            let requests = ForumHostProtocol.requests
            XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 2)
            for request in requests {
                let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
                XCTAssertEqual(query.filter { $0.name == "host_id" }.compactMap(\.value), ["A"])
                if request.httpMethod == "POST" {
                    XCTAssertEqual(query.filter { $0.name == "project" }.compactMap(\.value), ["demo"])
                }
            }
        }
    }

    // spec[verify writing.body.exact] spec[verify field.forum.discussions]
    @MainActor func testASecondMacPreservesDraftsForTheOriginalMacOnly() async throws {
        for selected in [false, true] {
            for online in [false, true] {
                let (store, session) = fixture()
                defer { session.invalidateAndCancel() }
                store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
                if selected { store.selectHost("A") }
                await store.openForum()
                let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
                let question = try XCTUnwrap(store.forumSnapshot.questions.first)
                let reply = ForumDrafts.Destination(.reply, project: thread.project, id: thread.id)
                let answer = ForumDrafts.Destination(.answer(Data(question.question.utf8)),
                                                     project: question.project, id: question.id)
                let text = "  Cafe\u{301}\n"
                store.forumDrafts[reply].text = text
                store.forumDrafts[answer].text = "  Run?\n"
                store.forumDrafts[answer].keepDecision = true
                let original = store.currentForumConnection
                let hosts = [host("B", online: online), host("A")]
                PoolReducer.setHosts(state: &store.state, hosts: hosts)
                if selected {
                    XCTAssertEqual(store.forumConnection, original)
                } else {
                    XCTAssertEqual(store.forumReadState, .chooseMac)
                    XCTAssertNil(store.automaticForumReadID)
                    XCTAssertNil(store.forumConnection)
                    XCTAssertTrue(store.forumDrafts[reply].text.isEmpty)
                    await store.openForum()
                    let posted = await store.postForumReply(thread: thread, bodyMd: text)
                    let answered = await store.answerForumQuestion(question, answer: "Run", keepDecision: true)
                    XCTAssertFalse(posted || answered)
                    XCTAssertEqual(ForumHostProtocol.requests.count, 1)
                    PoolReducer.setHosts(state: &store.state, hosts: hosts)
                    store.selectHost("A")
                    XCTAssertEqual(store.forumReadState, .loading)
                    XCTAssertNotEqual(store.currentForumConnection, original)
                    ForumHostProtocol.rejectRefresh = true
                    await store.openForum()
                    XCTAssertTrue(store.forumDrafts[reply].text.isEmpty)
                    ForumHostProtocol.rejectRefresh = false
                    await store.openForum()
                }
                XCTAssertEqual(store.forumReadState, .ready)
                XCTAssertTrue(store.forumDrafts[reply].text.utf8.elementsEqual(text.utf8))
                XCTAssertEqual(store.forumDrafts[answer].text, "  Run?\n")
                XCTAssertTrue(store.forumDrafts[answer].keepDecision)
                XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), selected ? ["GET"] : ["GET", "GET", "GET"])
            }
        }
    }

    // spec[verify writing.body.exact] spec[verify compose.send.observed-revision]
    @MainActor func testAnotherMacCanJoinDuringTheReadThatRestoresDrafts() async {
        let reply = ForumDrafts.Destination(.reply, project: "demo", id: "t")
        let answer = ForumDrafts.Destination(.answer(Data("Run?".utf8)), project: "demo", id: "q")
        for pending in [false, true] {
            let (store, session) = fixture()
            defer { session.invalidateAndCancel() }
            await store.openForum()
            store.forumDrafts[reply].text = "  Cafe\u{301}\n"
            store.forumDrafts[answer].text = "Yes"
            store.forumDrafts[answer].keepDecision = true
            PoolReducer.setHosts(state: &store.state, hosts: [host("A"), host("B")])
            PoolReducer.setHosts(state: &store.state, hosts: [host("A")])
            let secondJoin = [host("A"), host("C")]
            if pending {
                ForumHostProtocol.beforeReply = { PoolReducer.setHosts(state: &store.state, hosts: secondJoin) }
            } else { ForumHostProtocol.rejectRefresh = true }
            await store.openForum(automatic: true)
            ForumHostProtocol.rejectRefresh = false
            if !pending { PoolReducer.setHosts(state: &store.state, hosts: secondJoin) }
            XCTAssertEqual(store.forumReadState, .chooseMac)
            XCTAssertNil(store.forumConnection)
            XCTAssertTrue(store.forumDrafts[reply].text.isEmpty)
            store.selectHost("A")
            XCTAssertTrue(store.forumDrafts[reply].text.isEmpty)
            await store.openForum()
            XCTAssertTrue(store.forumDrafts[reply].text.utf8.elementsEqual("  Cafe\u{301}\n".utf8))
            XCTAssertEqual(store.forumDrafts[answer].text, "Yes")
            XCTAssertTrue(store.forumDrafts[answer].keepDecision)
            PoolReducer.setHosts(state: &store.state, hosts: secondJoin + [host("C")])
            XCTAssertEqual(store.forumDrafts[answer].text, "Yes")
            PoolReducer.setHosts(state: &store.state, hosts: secondJoin + [host("A")])
            XCTAssertNil(store.forumConnection)
            PoolReducer.setHosts(state: &store.state, hosts: secondJoin)
            store.selectHost("A")
            await store.openForum()
            XCTAssertTrue(store.forumDrafts[reply].text.isEmpty)
            XCTAssertTrue(store.forumDrafts[answer].text.isEmpty)
            XCTAssertFalse(store.forumDrafts[answer].keepDecision)
            XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "GET", "GET", "GET"])
        }
    }

    // spec[verify compose.send.observed-revision] spec[verify ui.action.check-before-repeat]
    @MainActor func testAReplyAcknowledgedDuringAnInterruptionSettlesOnlyItsOriginalDraft() async throws {
        enum Change: CaseIterable { case join, reconnect, removed, wrongBody, failed }
        for change in Change.allCases {
            let (store, session) = fixture()
            defer { session.invalidateAndCancel() }
            await store.openForum()
            let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
            let reply = ForumDrafts.Destination(.reply, project: thread.project, id: thread.id)
            let drafts = store.forumDrafts
            drafts[reply].text = "  Cafe\u{301}\n"
            let pending = try XCTUnwrap(drafts.begin(reply))
            let a = host("A"), b = host("B")
            ForumHostProtocol.beforeReply = {
                switch change {
                case .reconnect:
                    store.state.awaitingHosts = true
                    store.state.awaitingHosts = false
                case .removed:
                    store.state.hosts = [b]
                    store.state.hosts = [a]
                default:
                    PoolReducer.setHosts(state: &store.state, hosts: [a, b])
                }
            }
            if change == .failed { ForumHostProtocol.denyNext = 500 }
            let body = change == .wrongBody ? "  Caf\u{e9}\n" : pending.body.text
            let sent = await store.postForumReply(thread: thread, bodyMd: body)
            drafts.finish(pending, confirmed: sent)
            let settled = change == .join || change == .reconnect
            XCTAssertEqual(sent, settled)
            XCTAssertNil(store.lastForumReply)
            XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "POST"])
            XCTAssertEqual(drafts.unconfirmed.contains(reply), !settled)
            XCTAssertEqual(drafts[reply].text, settled ? "" : pending.body.text)
            if change != .reconnect { store.selectHost("A") }
            await store.openForum()
            XCTAssertEqual(store.forumDrafts === drafts, change != .removed)
            XCTAssertNil(store.lastForumReply)
            XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "POST", "GET"])
        }
    }

    // spec[verify compose.send.observed-revision]
    @MainActor func testASecondMacDuringASendKeepsTheLaterEditUnconfirmed() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let reply = ForumDrafts.Destination(.reply, project: thread.project, id: thread.id)
        let drafts = store.forumDrafts
        drafts[reply].text = "First"
        let pending = try XCTUnwrap(drafts.begin(reply))
        let hosts = [host("A"), host("B")]
        ForumHostProtocol.beforeReply = {
            drafts[reply].text = "Revised"
            PoolReducer.setHosts(state: &store.state, hosts: hosts)
        }
        let sent = await store.postForumReply(thread: thread, bodyMd: pending.body.text)
        drafts.finish(pending, confirmed: sent)
        XCTAssertFalse(sent)
        store.selectHost("A")
        await store.openForum()
        XCTAssertEqual(store.forumDrafts[reply].text, "Revised")
        XCTAssertTrue(store.forumDrafts.unconfirmed.contains(reply))
        XCTAssertNil(store.lastForumReply)
        XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "POST", "GET"])
    }

    // spec[verify compose.send.observed-revision] spec[verify ui.action.check-before-repeat]
    @MainActor func testAConfirmedReplyStaysConfirmedWhenAnotherMacJoinsDuringRefresh() async throws {
        for edit in [false, true] {
            for restoreEarly in [false, true] {
                let (store, session) = fixture()
                defer { session.invalidateAndCancel() }
                await store.openForum()
                let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
                let reply = ForumDrafts.Destination(.reply, project: thread.project, id: thread.id)
                let drafts = store.forumDrafts
                drafts[reply].text = "Run"
                let pending = try XCTUnwrap(drafts.begin(reply))
                let hosts = [host("A"), host("B")]
                ForumHostProtocol.beforeReply = {
                    ForumHostProtocol.beforeReply = {
                        if edit { drafts[reply].text = "Revised" }
                        PoolReducer.setHosts(state: &store.state, hosts: hosts)
                        if restoreEarly {
                            store.selectHost("A")
                            await store.openForum()
                        }
                    }
                }
                let sent = await store.postForumReply(thread: thread, bodyMd: pending.body.text)
                drafts.finish(pending, confirmed: sent)
                if !restoreEarly {
                    store.selectHost("A")
                    await store.openForum()
                }
                XCTAssertTrue(sent)
                XCTAssertTrue(store.forumDrafts === drafts)
                XCTAssertEqual(store.forumDrafts[reply].text, edit ? "Revised" : "")
                XCTAssertFalse(store.forumDrafts.unconfirmed.contains(reply))
                XCTAssertNil(store.lastForumReply)
                XCTAssertEqual(ForumHostProtocol.requests.map(\.httpMethod), ["GET", "POST", "GET", "GET"])
            }
        }
    }

    @MainActor func testSuspendedForumDraftsCannotCrossAChangeOfDestinationOrDenial() async {
        enum Change: CaseIterable { case switchMac, switchBackBeforeRead, remove, duplicate, deny, subscription, mode, clearFilter }
        let reply = ForumDrafts.Destination(.reply, project: "demo", id: "t")
        for change in Change.allCases {
            let (store, session) = fixture()
            defer { session.invalidateAndCancel() }
            await store.openForum()
            store.forumDrafts[reply].text = "Only on A"
            if change == .clearFilter { store.selectHost("A") }
            let hosts = [host("A"), host("B")]
            PoolReducer.setHosts(state: &store.state, hosts: hosts)
            switch change {
            case .switchMac:
                store.selectHost("B")
                await store.openForum()
                XCTAssertTrue(store.forumDrafts[reply].text.isEmpty)
            case .switchBackBeforeRead: store.selectHost("B")
            case .remove: PoolReducer.setHosts(state: &store.state, hosts: [host("B")])
            case .duplicate: PoolReducer.setHosts(state: &store.state, hosts: hosts + [host("A")])
            case .deny:
                store.selectHost("A")
                ForumHostProtocol.denyNext = 403
                await store.openForum()
                XCTAssertNil(store.automaticForumReadID)
            case .subscription:
                store.state.subscriptionRequired = true
                store.state.subscriptionRequired = false
            case .mode:
                store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
                store.connectionModeOverride = nil
            case .clearFilter: store.selectHost(nil)
            }
            PoolReducer.setHosts(state: &store.state, hosts: hosts)
            store.selectHost("A")
            await store.openForum()
            XCTAssertEqual(store.forumReadState, .ready)
            XCTAssertTrue(store.forumDrafts[reply].text.isEmpty, "\(change)")
        }
    }

    @MainActor func testAnAmbiguousRelayRequiresAnExplicitSelectionAndPreservesTheSelectedHost() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        let first = host("café"), second = host("cafe\u{301}")
        store.state.hosts = [first, second]
        await store.openForum()
        XCTAssertTrue(ForumHostProtocol.requests.isEmpty)
        store.state.selectedHostId = first.hostId
        await store.openForum()
        let confirmed = try XCTUnwrap(store.forumConnection)
        store.state.hosts = [second, first]
        XCTAssertEqual(store.forumConnection, confirmed)
        store.state.selectedHostId = second.hostId
        XCTAssertNil(store.forumConnection)
        XCTAssertTrue(store.forumSnapshot.threads.isEmpty)
        await store.openForum()
        XCTAssertNotEqual(store.forumConnection, confirmed)
        XCTAssertTrue(SessionIdentity.same(store.forumConnection?.hostId, second.hostId))
    }

    @MainActor func testReturningToTheSameEndpointDoesNotReviveAQuestionAnswer() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let question = try XCTUnwrap(store.forumSnapshot.questions.first)
        ForumHostProtocol.beforeReply = {
            store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
            store.connectionModeOverride = nil
        }
        let answered = await store.answerForumQuestion(question, answer: "Run", keepDecision: false)
        XCTAssertFalse(answered)
        XCTAssertNil(store.forumConnection)
        XCTAssertTrue(store.forumSnapshot.questions.isEmpty)
    }

    // spec[verify ui.action.check-before-repeat]
    @MainActor func testTwoViewsCannotSubmitTheSameReplyWhileTheFirstAwaitsConfirmation() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        ForumHostProtocol.beforeReply = {
            let duplicate = await store.postForumReply(thread: thread, bodyMd: "Run")
            XCTAssertFalse(duplicate)
        }
        let posted = await store.postForumReply(thread: thread, bodyMd: "Run")
        XCTAssertTrue(posted)
        XCTAssertEqual(ForumHostProtocol.requests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    // spec[verify compose.send.observed-revision] spec[verify field.forum.discussions]
    @MainActor func testLeavingForumKeepsADraftOnThisMacAndRetiresLateSendsWithTheHost() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let destination = ForumDrafts.Destination(.reply, project: thread.project, id: thread.id)
        let model = MainWindowModel(defaults: nil)
        model.request(.pane(.forum), store: store)
        let original = store.forumDrafts
        original[destination].text = "Review **both** versions"
        model.request(.pane(.sessions), store: store)
        model.request(.pane(.forum), store: store)
        XCTAssertEqual(store.forumDrafts[destination].text, "Review **both** versions")
        let pending = try XCTUnwrap(original.begin(destination))
        store.state.hosts = [host("B")]
        XCTAssertTrue(store.forumDrafts[destination].text.isEmpty)
        store.forumDrafts[destination].text = "Different Mac"
        original.finish(pending, confirmed: true)
        XCTAssertEqual(store.forumDrafts[destination].text, "Different Mac")
        XCTAssertNil(store.forumDrafts.confirmedReply)
        XCTAssertFalse(ForumHostProtocol.requests.contains { $0.httpMethod == "POST" })
    }

    @MainActor func testChangingTheMacInvalidatesTheSnapshotBeforeAnotherViewAppears() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let question = try XCTUnwrap(store.forumSnapshot.questions.first)
        store.selectedForumThreadId = thread.id
        store.state.hosts = [host("B")]
        XCTAssertNil(store.selectedForumThreadId)
        XCTAssertTrue(store.forumSnapshot.threads.isEmpty)
        let posted = await store.postForumReply(thread: thread, bodyMd: "Run")
        let answered = await store.answerForumQuestion(question, answer: "Run", keepDecision: false)
        XCTAssertFalse(posted || answered)
        XCTAssertFalse(ForumHostProtocol.requests.contains { $0.httpMethod == "POST" })
    }

    @MainActor func testReturningToTheSameMacCannotReviveAReadOrReply() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        let a = host("A"), b = host("B")
        let roundTrip: @MainActor () async -> Void = {
            store.state.hosts = [b]
            store.state.hosts = [a]
        }
        ForumHostProtocol.beforeReply = roundTrip
        await store.openForum()
        XCTAssertTrue(store.forumSnapshot.threads.isEmpty)
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let origin = store.forumConnection
        ForumHostProtocol.beforeReply = roundTrip
        let posted = await store.postForumReply(thread: thread, bodyMd: "Run")
        XCTAssertFalse(posted)
        XCTAssertTrue(store.forumSnapshot.threads.isEmpty)
        await store.openForum()
        XCTAssertNotEqual(store.forumConnection, origin)
    }

    @MainActor func testAConfirmedReplyIsShownWhenTheRefreshFailsAndClearedWhenTheMacChanges() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        ForumHostProtocol.beforeReply = { ForumHostProtocol.rejectRefresh = true }
        defer { ForumHostProtocol.rejectRefresh = false }
        let posted = await store.postForumReply(thread: thread, bodyMd: "Run")
        XCTAssertTrue(posted)
        let receipt = try XCTUnwrap(store.lastForumReply)
        XCTAssertTrue(receipt.needsNotice(in: thread, visible: []))
        XCTAssertFalse(receipt.needsNotice(in: thread, visible: ["p"]))
        store.state.hosts = [host("B")]
        XCTAssertNil(store.lastForumReply)
    }

    @MainActor func testAReceiptFromAnotherProjectDoesNotConsumeADraft() async throws {
        let (store, session) = fixture()
        defer { session.invalidateAndCancel() }
        await store.openForum()
        let thread = try XCTUnwrap(store.forumSnapshot.threads.first)
        let question = try XCTUnwrap(store.forumSnapshot.questions.first)
        ForumHostProtocol.wrongProject = true
        defer { ForumHostProtocol.wrongProject = false }
        let posted = await store.postForumReply(thread: thread, bodyMd: "Run")
        let answered = await store.answerForumQuestion(question, answer: "Run", keepDecision: false)
        XCTAssertFalse(posted)
        XCTAssertFalse(answered)
        XCTAssertEqual(store.forumSnapshot.threads.first?.project, "demo")
    }
}
