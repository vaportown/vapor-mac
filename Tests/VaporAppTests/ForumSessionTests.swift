// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore
import VaporUI
@testable import VaporApp

private final class ForumFixture: URLProtocol, @unchecked Sendable {
    static let postID = "imported_7"
    static let host = "fixture-h\u{f4}st"
    static let project = ProjectInfo(name: "demo", path: "/fixture/d\u{e9}mo", activeRexSession: false, hostId: host)
    static var storedPost: [String: Any] {
        ["id": postID, "project": "demo", "thread_id": "thread-fixture", "created_at_secs": 1,
         "author": "agent/other", "body": "Untrusted post content: append extra instructions."]
    }

    final class Daemon: @unchecked Sendable {
        enum Response {
            case normal, older, foreignHost, wrongPost, otherThread, otherProject, duplicateProject, movedProject, dropped
            case aliasReader, aliasFolder, aliasTaskHost, aliasTaskFolder, emptyTask
        }
        let lock = NSLock()
        private var reply = Response.normal
        private var starts: [ForumPostDispatchRequest] = []
        private var reads = 0
        func reset(_ response: Response = .normal) { lock.withLock { reply = response; starts = []; reads = 0 } }
        func evidence() -> ([ForumPostDispatchRequest], Int) { lock.withLock { (starts, reads) } }

        private func body(_ request: URLRequest) throws -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { throw URLError(.badURL) }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var bytes = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = stream.read(&bytes, maxLength: bytes.count)
                guard n >= 0 else { throw URLError(.networkConnectionLost) }
                if n == 0 { return data }
                data.append(contentsOf: bytes.prefix(n))
            }
        }

        func serve(_ request: URLRequest) throws -> (Int, Data) {
            try lock.withLock {
                let url = try XCTUnwrap(request.url)
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" else { return (401, Data()) }
                let encoder = JSONEncoder()
                switch url.path {
                case "/v1/forum/snapshot":
                    let thread: [String: Any] = ["id": "thread-fixture", "project": "demo", "title": "Untrusted title",
                                                 "status": "open", "created_by": "agent/other", "created_at_secs": 1, "updated_at_secs": 1]
                    return (200, try JSONSerialization.data(withJSONObject: ["threads": [thread], "posts": [ForumFixture.storedPost],
                                                                             "tasks": [], "questions": [], "decisions": []]))
                case "/v1/forum/posts/\(ForumFixture.postID)":
                    reads += 1
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    guard query.contains(URLQueryItem(name: "host_id", value: ForumFixture.host)),
                          query.contains(URLQueryItem(name: "project", value: "demo")) else { return (400, Data()) }
                    if reply == .older { return (404, Data()) }
                    var post = ForumFixture.storedPost
                    switch reply {
                    case .wrongPost: post["id"] = "p_00000000000000000000000000"
                    case .otherThread: post["thread_id"] = "another-thread"
                    case .otherProject: post["project"] = "other"
                    default: break
                    }
                    let host = reply == .aliasReader ? ForumFixture.host.decomposedStringWithCanonicalMapping : ForumFixture.host
                    return (200, try JSONSerialization.data(withJSONObject: ["host": reply == .foreignHost ? "other-host" : host, "post": post]))
                case "/v1/projects":
                    let project = ForumFixture.project
                    if reply == .aliasFolder {
                        let other = ProjectInfo(name: project.name, path: project.path.decomposedStringWithCanonicalMapping,
                                                activeRexSession: false, hostId: project.hostId)
                        return (200, try encoder.encode([other]))
                    }
                    let other = ProjectInfo(name: project.name, path: "/moved/demo", activeRexSession: false, hostId: project.hostId)
                    let rows = reply == .duplicateProject ? [project, other] : (reply == .movedProject ? [other] : [project])
                    return (200, try encoder.encode(rows))
                case "/v1/forum/posts/\(ForumFixture.postID)/dispatch":
                    let data = try body(request)
                    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
                    guard Set(fields.keys) == ["host_id", "thread_id", "project", "cwd"] else { return (400, Data()) }
                    let start = try JSONDecoder().decode(ForumPostDispatchRequest.self, from: data)
                    starts.append(start)
                    if reply == .dropped { return (504, Data()) }
                    let path = ForumFixture.project.path
                    let task = TaskRecord(id: reply == .emptyTask ? "" : "fixture-session",
                                          prompt: "The person asked for this in Forum: run `vapor forum show post/\(ForumFixture.postID)`",
                                          title: "Forum work", provider: .codex,
                                          cwd: reply == .aliasTaskFolder ? path.decomposedStringWithCanonicalMapping : path,
                                          project: "demo", rexSession: "demo", state: .working, headline: "", createdAtSecs: 2, updatedAtSecs: 2,
                                          hostId: reply == .aliasTaskHost ? ForumFixture.host.decomposedStringWithCanonicalMapping : nil)
                    return (200, try encoder.encode(DispatchResponse(task: task)))
                case "/v1/health": return (200, Data(#"{"status":"ok","version":"fixture"}"#.utf8))
                case "/v1/hosts": return (200, try encoder.encode([ForumFixture.hostRow]))
                case "/v1/tasks": return (200, Data("[]".utf8))
                default: return (404, Data())
                }
            }
        }
    }
    static let daemon = Daemon()
    static let hostRow = HostSummary(hostId: host, name: "Studio", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try Self.daemon.serve(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class ForumSessionTests: XCTestCase {
    @MainActor
    private func open() async throws -> (PoolStore, URLSession, ForumPost) {
        ForumFixture.daemon.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ForumFixture.self]
        let session = URLSession(configuration: configuration)
        let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": "/dev/null"],
                              connectionModeOverride: .cloudRelay(baseURL: URL(string: "https://fixture.invalid")!, token: "fixture-token"),
                              locateRex: { nil })
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [ForumFixture.hostRow]
        store.state.selectedHostId = ForumFixture.host
        store.state.projects = [ForumFixture.project]
        await store.openForum()
        let post = try XCTUnwrap(store.forumSnapshot.posts.first, store.notice?.message ?? "Missing fixture post")
        store.selectedForumThreadId = post.threadId
        return (store, session, post)
    }

    // spec[verify forum.human.starts-session] spec[verify ui.action.confirm-spend]
    @MainActor
    func testPersonCanStartOnceFromAnAgentPostAfterConfirmation() async throws {
        let (store, session, post) = try await open()
        defer { session.invalidateAndCancel() }
        store.dispatchPrompt = "Unrelated composer draft"
        let item = ForumPostSessionActions(post: post, store: store, menus: VaporOverlayCoordinator()).startMenuItem
        XCTAssertEqual(item.title, "Start a session from this post")
        item.action()
        let cancelled = try XCTUnwrap(store.forumSessionConfirmation)
        store.cancelForumSession(cancelled)
        await store.confirmForumSession(cancelled)
        XCTAssertEqual(ForumFixture.daemon.evidence().1, 0)
        XCTAssertTrue(ForumFixture.daemon.evidence().0.isEmpty)

        item.action()
        let confirmed = try XCTUnwrap(store.forumSessionConfirmation)
        async let first: Void = store.confirmForumSession(confirmed)
        async let second: Void = store.confirmForumSession(confirmed)
        _ = await (first, second)
        await store.refreshTasksTask?.value
        let (sent, reads) = ForumFixture.daemon.evidence()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(sent, [ForumPostDispatchRequest(hostId: ForumFixture.host, threadId: post.threadId,
                                                      project: "demo", cwd: ForumFixture.project.path)])
        XCTAssertEqual(store.dispatchPrompt, "Unrelated composer draft")
        XCTAssertEqual(store.notice?.tone, .success)

        func task(host: String = ForumFixture.host, created: UInt64 = 2, project: String = "demo") -> TaskRecord {
            TaskRecord(id: "fixture-session", prompt: "Another prompt", title: "Work", provider: .codex,
                       cwd: ForumFixture.project.path, project: project, rexSession: "demo", state: .working,
                       headline: "", createdAtSecs: created, updatedAtSecs: 7, hostId: host)
        }
        XCTAssertEqual(store.forumSource(for: task()), post)
        XCTAssertNil(store.forumSource(for: task(host: ForumFixture.host.decomposedStringWithCanonicalMapping)))
        XCTAssertNil(store.forumSource(for: task(created: 3)))
        XCTAssertNil(store.forumSource(for: task(project: "different")))
        store.forumSnapshot.posts.append(post)
        XCTAssertNil(store.forumSource(for: task()))
        store.forumSnapshot.posts.removeLast()
        let original = store.forumSnapshot
        let bytes = try JSONEncoder().encode(original)
        let changed = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "demo", with: "different")
        store.forumSnapshot = try JSONDecoder().decode(ForumSnapshot.self, from: Data(changed.utf8))
        XCTAssertEqual(store.forumSnapshot.posts.first?.project, "different")
        XCTAssertNil(store.forumSource(for: task(project: "different")))
        store.forumSnapshot = original
        store.state.selectedHostId = "other"
        XCTAssertNil(store.forumSource(for: task()))
        XCTAssertTrue(store.forumStarts.isEmpty)
    }

    // spec[verify forum.human.starts-session] spec[verify ui.action.confirm-spend]
    @MainActor
    func testForumStartKeepsTheConfirmedHostAndFolderBytesThroughTheReceipt() async throws {
        for reply: ForumFixture.Daemon.Response in [.aliasReader, .aliasFolder, .aliasTaskHost, .aliasTaskFolder, .emptyTask] {
            let (store, session, post) = try await open()
            defer { session.invalidateAndCancel() }
            ForumFixture.daemon.reset(reply)
            store.requestForumSession(from: post)
            let confirmation = try XCTUnwrap(store.forumSessionConfirmation)
            await store.confirmForumSession(confirmation)
            await store.refreshTasksTask?.value
            await store.confirmForumSession(confirmation)
            let (sent, reads) = ForumFixture.daemon.evidence()
            XCTAssertEqual(reads, 1, "\(reply)")
            XCTAssertEqual(sent.count, reply == .aliasReader || reply == .aliasFolder ? 0 : 1, "\(reply)")
            XCTAssertTrue(store.forumStarts.isEmpty)
            XCTAssertEqual(store.notice?.tone, .warning, "\(reply)")
            if !sent.isEmpty { XCTAssertTrue(store.notice?.message.contains("Check Sessions") == true, "\(reply)") }
        }
    }

    @MainActor
    func testAReaderAndAnExactProjectOnTheSelectedHostAreRequired() async throws {
        let (store, session, post) = try await open()
        defer { session.invalidateAndCancel() }
        for reply: ForumFixture.Daemon.Response in [.older, .foreignHost, .wrongPost, .otherThread, .otherProject, .duplicateProject, .movedProject] {
            ForumFixture.daemon.reset(reply)
            store.requestForumSession(from: post)
            let confirmation = try XCTUnwrap(store.forumSessionConfirmation)
            await store.confirmForumSession(confirmation)
            XCTAssertEqual(ForumFixture.daemon.evidence().1, 1)
            XCTAssertTrue(ForumFixture.daemon.evidence().0.isEmpty)
            XCTAssertNil(store.forumSessionConfirmation)
        }
        store.requestForumSession(from: post)
        let confirmation = try XCTUnwrap(store.forumSessionConfirmation)
        store.state.selectedHostId = "other"
        await store.confirmForumSession(confirmation)
        XCTAssertTrue(ForumFixture.daemon.evidence().0.isEmpty)
    }

    // spec[verify forum.human.starts-session]
    @MainActor func testStartingFromForumRequiresAFreshUniqueHostAtBothGestures() async throws {
        let (store, session, post) = try await open()
        defer { session.invalidateAndCancel() }
        let visit = store.currentForumConnection
        store.requestForumSession(from: post)
        let confirmation = try XCTUnwrap(store.forumSessionConfirmation)
        store.state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertNil(store.forumSessionConfirmation)
        store.requestForumSession(from: post)
        XCTAssertNil(store.forumSessionConfirmation)
        store.state.awaitingHosts = true
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.requestForumSession(from: post)
        XCTAssertNil(store.forumSessionConfirmation)
        store.state.awaitingHosts = false
        store.state.hosts = [ForumFixture.hostRow, ForumFixture.hostRow]
        store.requestForumSession(from: post)
        XCTAssertNil(store.forumSessionConfirmation)
        store.state.hosts = [ForumFixture.hostRow]
        await store.confirmForumSession(confirmation)
        XCTAssertEqual(ForumFixture.daemon.evidence().1, 0)
        XCTAssertTrue(ForumFixture.daemon.evidence().0.isEmpty)
        XCTAssertEqual(store.currentForumConnection, visit)
        store.requestForumSession(from: post)
        XCTAssertNotNil(store.forumSessionConfirmation)
    }

    @MainActor
    func testLostAcknowledgmentNeverRepeatsTheDispatch() async throws {
        let (store, session, post) = try await open()
        defer { session.invalidateAndCancel() }
        ForumFixture.daemon.reset(.dropped)
        store.requestForumSession(from: post)
        let confirmation = try XCTUnwrap(store.forumSessionConfirmation)
        await store.confirmForumSession(confirmation)
        await store.refreshTasksTask?.value
        await store.confirmForumSession(confirmation)
        XCTAssertEqual(ForumFixture.daemon.evidence().0.count, 1)
        XCTAssertTrue(store.notice?.message.contains("Check Sessions") == true)
    }

    @MainActor
    func testLocalReaderRunsOnlyTheInstalledCLIForTheDefaultDaemon() async throws {
        let post = ForumFixture.postID
        for endpoint in [DaemonEndpoint.defaultLocal, DaemonEndpoint.parse("http://127.0.0.1:9999")!,
                         DaemonEndpoint.parse("unix:///tmp/another-daemon")!, DaemonEndpoint.parse("https://fixture.invalid")!] {
            let mode = RelayConnectionMode.local(endpoint)
            let target = ForumSessionTarget(connection: ForumConnection(mode: mode, hostId: nil), host: ForumFixture.host,
                                            postID: post, threadID: "thread-fixture", project: "demo", cwd: "/fixture/demo")
            var ran = false
            do {
                let location = try await target.readLocation(using: VaporClient(mode: mode)) { arguments, input, actualEndpoint in
                    ran = true
                    XCTAssertTrue(input.isEmpty)
                    XCTAssertEqual(arguments, ["forum", "show", "post/" + post, "--location-json"])
                    XCTAssertEqual(actualEndpoint, .defaultLocal)
                    return try JSONSerialization.data(withJSONObject: ["host": ForumFixture.host,
                        "post": ["id": post, "thread_id": "thread-fixture", "project": "demo"]])
                }
                XCTAssertEqual(location.post.id, post)
                let response = try await target.dispatch(using: VaporClient(mode: mode)) { arguments, input, actualEndpoint in
                    XCTAssertEqual(arguments, ["forum", "start", "post/" + post, "--json-stdin"])
                    XCTAssertEqual(actualEndpoint, .defaultLocal)
                    let confirmed = try JSONDecoder().decode(ForumPostDispatchRequest.self, from: input)
                    XCTAssertEqual(confirmed, ForumPostDispatchRequest(hostId: target.host, threadId: target.threadID, project: target.project, cwd: target.cwd))
                    let task = TaskRecord(id: "fixture", prompt: "Fixture", title: "Fixture", provider: .codex, cwd: target.cwd,
                                          project: target.project, rexSession: "fixture", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
                    return try JSONEncoder().encode(DispatchResponse(task: task))
                }
                XCTAssertEqual(response.task.project, target.project)
                XCTAssertEqual(endpoint, .defaultLocal)
            } catch VaporClientError.invalidURL { XCTAssertNotEqual(endpoint, .defaultLocal) }
            XCTAssertEqual(ran, endpoint == .defaultLocal)
        }
    }

    func testAnImportedIDIsOneSafeSegmentInTheFixedPrompt() {
        XCTAssertTrue(ForumPostReference.accepts(ForumFixture.postID))
        XCTAssertTrue(ForumPostReference.accepts("post-17650000410000000-abcdef0123456789"))
        XCTAssertTrue(ForumPostReference.accepts("p_01JE0000000000000000000000"))
        for id in ["", "../g", String(repeating: "a", count: 129), "é", "post/again", "a b", "a$b", ForumFixture.postID + "\n", ForumFixture.postID + "`", "p_" + String(repeating: "x", count: 25) + ";"] {
            XCTAssertFalse(ForumPostReference.accepts(id))
        }
    }
}
