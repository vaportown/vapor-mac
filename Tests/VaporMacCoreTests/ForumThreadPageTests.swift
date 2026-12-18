// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class ForumThreadPageTests: XCTestCase {
    private let thread = ForumThread(id: "t", project: "c++&rust", title: "Test", status: "open",
                                     authorLabel: "A", createdAt: 1, updatedAt: 2)

    // spec[verify forum.view.documents]
    func testLocalPagesKeepWholePostsAndSkipOtherThreadsAndProjects() throws {
        let large = String(repeating: "🌱", count: 45_000)
        func post(_ id: String, _ body: String, _ time: UInt64, project: String? = nil, threadId: String = "t") -> ForumPost {
            .init(id: id, threadId: threadId, project: project ?? thread.project,
                  authorLabel: "A", bodyMd: body, createdAt: time)
        }
        let snapshot = ForumSnapshot(threads: [thread], posts: [
            post("c", "after", 3), post("x", "private", 1, project: "other"),
            post("y", "private", 1, threadId: "elsewhere"), post("a", "first", 1), post("b", large, 2)
        ])
        let pages = snapshot.postPages(for: thread)
        XCTAssertEqual(pages.map { $0.map(\.id) }, [["a"], ["b"], ["c"]])
        XCTAssertEqual(pages[1][0].bodyMd, large)
        let dense = ForumSnapshot(threads: [thread], posts: (1...200).map { post("p\($0)", "note", UInt64($0)) })
        XCTAssertEqual(dense.postPages(for: thread).flatMap { $0 }, dense.posts)
        XCTAssertGreaterThan(dense.postPages(for: thread).count, 1)
    }

    // spec[verify forum.page.search] spec[verify forum.page.diagrams]
    func testSavedMatchesReachAnIllustratedPostBeyondTheFirstPageAndKeepTheWholeThread() throws {
        let diagram = """
        ## Harbor route

        ```vapor-sketch
        {"layout":"sketch","id":"trip","width":640,"height":160,"ariaLabel":"A direct crossing.",
        "items":[{"kind":"arrow","points":[[80,80],[560,80]]}]}
        ```
        """
        let posts: [ForumPost] = (1...15).reversed().map { index in
            let body: String = switch index {
            case 13: diagram
            case 2: "Route to the harbor"
            default: "Note \(index)"
            }
            return ForumPost(id: "p\(index)", threadId: thread.id, project: thread.project, authorLabel: "A",
                             bodyMd: body, createdAt: UInt64(index))
        }
        var snapshot = ForumSnapshot(threads: [thread], posts: posts)
        snapshot.posts.append(.init(id: "outside", threadId: thread.id, project: "other", authorLabel: "B",
                                    bodyMd: "Harbor route", createdAt: 18))
        let matches = try XCTUnwrap(snapshot.savedMatches(threadID: thread.id, filter: " ROUTE\nharbor "))
        XCTAssertEqual(matches.preview.bodyMd, diagram)
        XCTAssertEqual(snapshot.postPages(for: thread, matches: matches).map { $0.map(\.id) }, [["p13", "p2"]])
        XCTAssertEqual(snapshot.postPages(for: thread).map(\.count), [12, 3])
        XCTAssertNil(snapshot.savedMatches(threadID: thread.id, filter: "Test"))
        XCTAssertNil(snapshot.savedMatches(threadID: thread.id, filter: "route note"))
        XCTAssertNil(snapshot.savedMatches(threadID: thread.id, filter: " \t"))
    }

    // spec[verify forum.page.search]
    func testSavedMatchesRejectEditedReusedRemovedAndAmbiguousPosts() throws {
        func post(_ body: String = "Open café", at time: UInt64 = 2) -> ForumPost {
            .init(id: "p", threadId: thread.id, project: thread.project, authorLabel: "A",
                  bodyMd: body, createdAt: time)
        }
        var snapshot = ForumSnapshot(threads: [thread], posts: [post()])
        let matches = try XCTUnwrap(snapshot.savedMatches(threadID: thread.id, filter: "open"))
        for replacements in [[], [post("Open cafe\u{301}")], [post(at: 3)], [post(), post("Collision")]] {
            snapshot.posts = replacements
            XCTAssertTrue(snapshot.postPages(for: thread, matches: matches).isEmpty)
        }
        XCTAssertNil(snapshot.savedMatches(threadID: thread.id, filter: "open"))
        snapshot.posts = [post()]
        snapshot.threads.append(thread)
        XCTAssertNil(snapshot.savedMatches(threadID: thread.id, filter: "open"))
    }

    func testPreviewBindsTheHostProjectAndThreadAndEscapesTheCursor() throws {
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let client = VaporClient(mode: mode)
        let cursor = ForumThreadPreview.Cursor(post: "p-1", offset: 13)
        let request = try client.buildForumThreadRequest(thread, hostId: "east", start: cursor)
        let url = try XCTUnwrap(request.url)
        XCTAssertTrue(url.absoluteString.contains("c%2B%2B%26rust"))
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value) }),
                       ["project": thread.project, "thread": "t", "host_id": "east", "post": "p-1", "offset": "13"])
        XCTAssertThrowsError(try client.buildForumThreadRequest(thread, hostId: nil, start: nil))
        XCTAssertThrowsError(try client.buildForumThreadRequest(thread, hostId: "east", start: .init(post: "../q", offset: 0)))
    }

    func testOnlyLoopbackOrAnAuthenticatedHostCanOfferAThreadRead() {
        let local = VaporClient(mode: .local(.defaultLocal))
        let remote = VaporClient(mode: .local(DaemonEndpoint.parse("http://elsewhere.example:81")!))
        let signedOut = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://relay.example")!, token: ""))
        XCTAssertTrue(local.canReadForumThread(thread, hostId: nil))
        XCTAssertFalse(local.canReadForumThread(thread, hostId: " "))
        XCTAssertFalse(remote.canReadForumThread(thread, hostId: "east"))
        XCTAssertFalse(signedOut.canReadForumThread(thread, hostId: "east"))
        for project in ["", "  ", "*"] {
            let unscoped = ForumThread(id: "t", project: project, title: "T", status: "open",
                                       authorLabel: "A", createdAt: 1, updatedAt: 2)
            XCTAssertFalse(local.canReadForumThread(unscoped, hostId: nil))
        }
    }

    func testPreviewRejectsTooManyRowsAndAnEmptyCursorLoop() throws {
        let rows = (0..<201).map { ["id": "p\($0)", "author": "A", "body": "x"] }
        let overLimit = try JSONSerialization.data(withJSONObject: ["kind": "thread_view", "thread_id": "t", "posts": rows])
        XCTAssertThrowsError(try ForumThreadPreview.decode(overLimit, thread: thread, start: nil))
        let loop = #"{"kind":"thread_view","thread_id":"t","posts":[],"next":{"post":"p","offset":0}}"#
        XCTAssertThrowsError(try ForumThreadPreview.decode(Data(loop.utf8), thread: thread, start: nil))
    }

    // spec[verify forum.view.documents] spec[verify markdown.rich.shared]
    func testHostPreviewFormatsOnlyWholeProseBetweenByteCursors() throws {
        let bodies = ["**end**", "[guide](https://example.org)", " \"literal\"", "  {\"title\":\"**raw**\"}",
                      "\n[\"**raw**\"]", "Note\n```vapor-view-v1\n{}\n```", "```vapor-view-v1\n" + String(repeating: "x", count: 8192),
                      "```swift\nlet x = 1\n```", "[link](incomplete"]
        let rows: [[String: Any]] = bodies.enumerated().map {
            ["id": "p\($0.offset)", "author": "A", "body": $0.element, "rendersMarkdown": true]
        }
        func preview(start: UInt64, next: [String: Any]) throws -> ForumThreadPreview {
            let data = try JSONSerialization.data(withJSONObject: [
                "kind": "thread_view", "thread_id": "t", "posts": rows, "next": next,
                "start": ["post": "p0", "offset": start] as [String: Any]
            ])
            return try ForumThreadPreview.decode(data, thread: thread, start: .init(post: "p0", offset: start))
        }
        let split = try preview(start: 4, next: ["post": "p8", "offset": bodies[8].utf8.count])
        XCTAssertEqual(split.posts.map(\.body), bodies)
        XCTAssertEqual(split.posts.map(\.rendersMarkdown), [false, true, true, false, false, false, false, true, false])
        let whole = try preview(start: 0, next: ["post": "other", "offset": 0])
        XCTAssertEqual(whole.posts.first?.rendersMarkdown, true)
        XCTAssertEqual(whole.posts.last?.rendersMarkdown, true)
    }

    func testSplitPreviewRequiresAnExactInclusiveAnchorAndPositiveUTF8Progress() throws {
        let prefix = #"{"kind":"thread_view","thread_id":"t","posts":[{"id":"p","author":"A","body":"🌱"}],"next":{"post":"p","offset":4}}"#
        func decode(_ text: String, from cursor: ForumThreadPreview.Cursor? = nil) throws -> ForumThreadPreview {
            try ForumThreadPreview.decode(Data(text.utf8), thread: thread, start: cursor)
        }
        let first = try decode(prefix)
        XCTAssertEqual(first.posts.map(\.rendersMarkdown), [false])
        let cursor = try XCTUnwrap(first.next)
        XCTAssertEqual(cursor, .init(post: "p", offset: 4))
        let tail = #"{"kind":"thread_view","thread_id":"t","start":{"post":"p","offset":4},"posts":[{"id":"p","author":"A","body":"tail"},{"id":"q","author":"B","body":"end"}]}"#
        let page = try decode(tail, from: cursor)
        XCTAssertEqual(page.posts.map(\.body), ["tail", "end"])
        XCTAssertEqual(page.posts.map(\.rendersMarkdown), [false, true])
        XCTAssertNil(page.next)
        XCTAssertThrowsError(try decode(tail))
        XCTAssertThrowsError(try decode(prefix, from: cursor))
        for invalid in [prefix.replacingOccurrences(of: "🌱", with: "X"),
                        prefix.replacingOccurrences(of: "thread_view", with: "thread"),
                        prefix.replacingOccurrences(of: #""thread_id":"t""#, with: #""thread_id":"other""#),
                        prefix.replacingOccurrences(of: #""post":"p""#, with: #""post":"other""#),
                        prefix.replacingOccurrences(of: #""offset":4"#, with: #""offset":0"#),
                        prefix + String(repeating: " ", count: 128 * 1024)] {
            XCTAssertThrowsError(try decode(invalid))
        }
        XCTAssertThrowsError(try decode(tail.replacingOccurrences(of: #""id":"q""#, with: #""id":"p""#), from: cursor))
    }

    // spec[verify forum.view.documents]
    func testOnlyAnUnchangedFirstPageQualifiesAsALegacyReplay() throws {
        let text = #"{"kind":"thread_view","thread_id":"t","posts":[{"id":"a","author":"Agent","body":"Café"}],"next":{"post":"b","offset":0}}"#
        let first = try ForumThreadPreview.decode(Data(text.utf8), thread: thread, start: nil)
        let next = try XCTUnwrap(first.next)
        func replay(_ input: String) throws -> ForumThreadPreview {
            try ForumThreadPreview.decode(Data(input.utf8), thread: thread, start: next, firstPage: first)
        }
        XCTAssertThrowsError(try replay(text)) { XCTAssertTrue($0 is ForumThreadPreview.RepeatedFirstPage) }
        for changed in [
            text.replacingOccurrences(of: "Agent", with: "Reviewer"),
            text.replacingOccurrences(of: "Café", with: "Cafe\u{301}"),
            text.replacingOccurrences(of: #""thread_id":"t""#, with: #""thread_id":"other""#),
            text.replacingOccurrences(of: #""post":"b""#, with: #""post":"c""#)
        ] {
            XCTAssertThrowsError(try replay(changed)) {
                guard case VaporClientError.invalidResponse = $0 else { return XCTFail("Expected an invalid response") }
            }
        }
    }

    // spec[verify forum.page.search]
    func testForumSearchScopesTheWordsAndOpensTheExactMatchingPost() throws {
        let host = VaporClient(mode: .local(.defaultLocal))
        let scope = FieldSubject(kind: .session, id: "a", host: "east", project: thread.project)
        let request = try host.buildPostSearch(scope, text: "  C++ & Rust  ", semantic: true)
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.path, "/v1/forum/search/posts")
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value) }),
                       ["project": thread.project, "host_id": "east", "q": "C++ & Rust", "semantic": "true", "limit": "20"])
        XCTAssertThrowsError(try host.buildPostSearch(scope, text: "x\ny", semantic: true))
        XCTAssertThrowsError(try host.buildPostSearch(scope, text: String(repeating: "x", count: 513), semantic: false))
        let wire = #"{"host_id":"east","project":"c++&rust","mode":"lexical","partial":true,"hits":[{"id":"p","thread_id":"t","title":"A","snippet":"B"}]}"#
        let results = try ForumPostSearch.decode(Data(wire.utf8), scope: scope, semantic: true)
        XCTAssertTrue(results.partial)
        XCTAssertEqual(results.mode, "lexical")
        let hit = try XCTUnwrap(results.hits.first)
        let page = try host.buildForumThreadRequest(results.thread(hit), hostId: scope.host, start: hit.cursor)
        XCTAssertTrue(try XCTUnwrap(page.url).absoluteString.contains("post=p&offset=0"))
        for invalid in [wire.replacingOccurrences(of: "east", with: "west"),
                        wire.replacingOccurrences(of: "lexical", with: "semantic"),
                        wire.replacingOccurrences(of: "c++&rust", with: "*"),
                        wire.replacingOccurrences(of: #""p""#, with: #""../p""#)] {
            XCTAssertThrowsError(try ForumPostSearch.decode(Data(invalid.utf8), scope: scope, semantic: false))
        }
    }
}
