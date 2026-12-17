// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import os
import SwiftUI
import VaporUI
import XCTest
@testable import VaporApp
@testable import VaporMacCore

@MainActor
private final class ForumIndex: ObservableObject {
    @Published var snapshot: ForumSnapshot
    @Published var thread: String?
    @Published var question: String?
    @Published var filter = ""
    @Published var host = "east"
    @Published var readState: ForumReadState = .ready

    init() throws {
        let titles = ["Plan the beta", "Invite testers", "Review the keyboard shortcuts", "Check notifications",
                      "Compare weekly reports", "Collect feedback", "Test the camera", "Review offline mode",
                      "Check app icons", "Preview release notes", "Approve translations", "Verify the release build"]
        let threads = titles.enumerated().map { index, title in
            ForumThread(id: "t\(index)", project: "Notebook", title: title, status: "open",
                        authorLabel: "Riley", createdAt: 1, updatedAt: UInt64(titles.count - index))
        }
        let posts = ["Which build should we test on the phone?", "Use build 106 for the release check.",
                     "I’ll check sign-in on a fresh install.", "Try opening a saved note offline.",
                     "That worked. I’ll reconnect and compare the changes.", "Check the phone and the Mac.",
                     "Both devices show the same text."].enumerated().map { index, text in
            ForumPost(id: "p\(index)", threadId: "t11", project: "Notebook",
                      authorLabel: index.isMultiple(of: 2) ? "Riley" : "Kim", bodyMd: text, createdAt: UInt64(index + 1))
        }
        let question = try JSONDecoder().decode(ForumQuestion.self, from: Data(#"""
        {"id":"q","project":"Notebook","question":"Ready to share?","audience":"owner","author":"Riley","created_at_secs":1,"updated_at_secs":1}
        """#.utf8))
        snapshot = ForumSnapshot(threads: threads, posts: posts, questions: [question])
    }
}

private struct ForumIndexView: View {
    @ObservedObject var index: ForumIndex
    let client: VaporClient?

    var body: some View {
        VaporForumWorkspaceView(snapshot: index.snapshot, selectedThreadId: $index.thread, filter: $index.filter,
                                selectedQuestion: $index.question, client: client, hostId: index.host,
                                readState: index.readState)
    }
}

/// Hold catalog discovery until the reader has scrolled in the bundled Forum.
private final class ForumCatalogTransport: URLProtocol, @unchecked Sendable {
    static let pending = OSAllocatedUnfairLock(initialState: ForumCatalogTransport?.none)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.url?.path, "/v1/ui/pages")
        Self.pending.withLock { $0 = self }
    }
    override func stopLoading() {}

    func complete() throws {
        let url = try XCTUnwrap(request.url)
        let pages = #"[{"id":"forum","title":"Forum","plugin_id":"@vapor/forum"},{"id":"notes","title":"Notes","plugin_id":"fixture/notes"}]"#
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(pages.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ThreadTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return XCTFail("Expected a Forum URL") }
        let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let hasStart = fields.contains(URLQueryItem(name: "post", value: "p2"))
        let nextStatus = ["denied.example": 403, "gone.example": 404, "expired.example": 401,
                          "busy.example": 503, "changed.example": 200][url.host ?? ""]
        let scoped = request.httpMethod == "GET" && url.path == "/v1/forum"
            && (nextStatus != nil || ["reader.example", "legacy-host.example", "legacy-relay.example"].contains(url.host ?? ""))
            && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture"
            && fields.contains(URLQueryItem(name: "project", value: "demo"))
            && fields.contains(URLQueryItem(name: "host_id", value: "east"))
            && fields.contains(URLQueryItem(name: "thread", value: "t"))
            && (hasStart ? fields.count == 5 && fields.contains(URLQueryItem(name: "offset", value: "0")) : fields.count == 3)
        XCTAssertTrue(scoped)
        let text: String
        if url.host == "legacy-host.example" {
            text = #"{"kind":"thread_view","thread_id":"t","posts":[{"id":"p","author":"Old host","body":"First page"}]}"#
        } else if nextStatus != nil {
            // Ninety source lines defer formatting, but 45 paragraphs fit
            // one Markdown page. Only the host continuation should fire.
            let body = hasStart ? "Changed" : String(repeating: "First reply.\\n\\n", count: 45)
            text = #"{"kind":"thread_view","thread_id":"t","posts":[{"id":"p","author":"Preview","body":"\#(body)"}],"next":{"post":"p2","offset":0}}"#
        } else if hasStart && url.host != "legacy-relay.example" {
            text = #"{"kind":"thread_view","thread_id":"t","start":{"post":"p2","offset":0},"posts":[{"id":"p2","author":"Later","body":"**More replies**"}]}"#
        } else {
            text = #"{"kind":"thread_view","thread_id":"t","posts":[{"id":"p","author":"Preview","body":"```vapor-view-v1\n{}\n```"}],"next":{"post":"p2","offset":0}}"#
        }
        let status = hasStart ? nextStatus ?? 200 : 200
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: scoped ? status : 403,
                                                              httpVersion: "HTTP/1.1", headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class ForumPagingTests: XCTestCase {
    private func reader(posts: [[String: Any]], client: VaporClient? = nil, questions: [[String: Any]] = [],
                        decisions: [[String: Any]] = [], selected: String? = "t") throws -> NSWindow {
        let data = try JSONSerialization.data(withJSONObject: [
            "tasks": [], "questions": questions, "decisions": decisions, "posts": posts,
            "threads": [["id": "t", "project": "demo", "title": "Build **report**", "status": "open",
                         "created_by": "Agent", "created_at_secs": 1, "updated_at_secs": 30]]
        ])
        let snapshot = try JSONDecoder().decode(ForumSnapshot.self, from: data)
        let root = VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: .constant(selected), filter: .constant(""),
                                            threadClient: client, hostId: "east",
                                            postActions: { _ in AnyView(Text("Quote saved post")) })
        return hiddenWindow(root)
    }

    private func hiddenWindow(_ root: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 355, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: root.environment(\.accessibilityEnabled, true))
        return window
    }

    private func find(_ id: String, in element: AnyObject) -> AnyObject? {
        guard !(element is NSScroller), element.accessibilityRole?() != .scrollBar else { return nil }
        if element.accessibilityIdentifier?() == id || element.accessibilityLabel?() == id { return element }
        if let object = element as? NSObject, object.responds(to: NSSelectorFromString("accessibilityValue")),
           object.value(forKey: "accessibilityValue") as? String == id { return element }
        for child in element.accessibilityChildrenInNavigationOrder?() ?? element.accessibilityChildren?() ?? [] {
            if let match = find(id, in: child as AnyObject) { return match }
        }
        return nil
    }
    private func waitFor(_ id: String, in view: NSView) throws -> AnyObject {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            view.layoutSubtreeIfNeeded()
            if let match = find(id, in: view) { return match }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        } while Date() < deadline
        return try XCTUnwrap(find(id, in: view), id)
    }

    private func viewport(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? VaporOverlayScrollView { return scroll }
        for child in view.subviews {
            if let scroll = viewport(child) { return scroll }
        }
        return nil
    }

    private func scrollToContinuation(in host: NSView) throws -> (NSClipView, CGFloat) {
        let scroll = try XCTUnwrap(viewport(host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        let deadline = Date().addingTimeInterval(2)
        while document.bounds.height < 2 * clip.bounds.height && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            host.layoutSubtreeIfNeeded()
        }
        let bottom = try XCTUnwrap(document.bounds.height > clip.bounds.height * 1.5
            ? document.bounds.height - clip.bounds.height : nil, "The reply must extend past the prefetch area")
        XCTAssertEqual(clip.bounds.minY, 0, accuracy: 1)
        XCTAssertNil(find("More text", in: host))
        XCTAssertNotNil(find("More replies", in: host))
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(clip)
        return (clip, bottom)
    }

    private func threadList(in view: NSView, at offset: CGFloat? = nil, line: UInt = #line) throws -> NSScrollView {
        _ = try waitFor("vapor.forum.thread.t11", in: view)
        // The accessibility tree can precede measurement of the new document.
        let deadline = Date().addingTimeInterval(2)
        repeat {
            view.layoutSubtreeIfNeeded()
            if let scroll = viewport(view), let document = scroll.documentView,
               document.bounds.height > scroll.contentView.bounds.height + 300,
               offset.map({ abs(scroll.contentView.bounds.minY - $0) <= 1 }) ?? true { return scroll }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        } while Date() < deadline
        let scroll = try XCTUnwrap(viewport(view))
        let height = try XCTUnwrap(scroll.documentView).bounds.height
        XCTAssertGreaterThan(height, scroll.contentView.bounds.height + 300, line: line)
        if let offset { XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1, line: line) }
        return scroll
    }

    private func showLastThread(in view: NSView) throws -> CGFloat {
        let scroll = try threadList(in: view)
        let clip = scroll.contentView
        let bottom = try XCTUnwrap(scroll.documentView).bounds.height - clip.bounds.height
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(clip)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, bottom, accuracy: 1)
        return bottom
    }

    // spec[verify field.forum.discussions] spec[verify ui.navigation.compact-detail]
    func testReturningFromALateThreadRestoresTheForumIndexAfterRefresh() throws {
        VaporFonts.register()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThreadTransport.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://reader.example")!, token: "fixture"),
                                 session: session)
        let index = try ForumIndex()
        let window = hiddenWindow(ForumIndexView(index: index, client: client))
        window.setContentSize(NSSize(width: 360, height: 520))
        window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        defer { window.close() }
        XCTAssertFalse(window.isVisible)
        let view = try XCTUnwrap(window.contentView)
        func capture(_ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let url = URL(fileURLWithPath: folder).appendingPathComponent("forum-\(name).png")
            try SnapshotRenderer.writePNG(view, to: url, size: view.bounds.size)
        }
        let position = try showLastThread(in: view)
        try capture("list-later")
        XCTAssertTrue(try waitFor("vapor.forum.thread.t11", in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("Which build should we test on the phone?", in: view)
        XCTAssertNil(find("vapor.forum.thread.t11", in: view))
        XCTAssertEqual(try XCTUnwrap(viewport(view)).contentView.bounds.minY, 0, accuracy: 1)
        try capture("detail-top")
        // Require a new asynchronous projection without changing the index layout.
        index.snapshot.posts.removeFirst()
        XCTAssertTrue(try waitFor("vapor.forum.back", in: view).accessibilityPerformPress?() == true)
        _ = try threadList(in: view, at: position)
        XCTAssertNil(find("vapor.forum.back", in: view))
        try capture("list-restored")
    }

    // spec[verify field.forum.discussions] spec[verify ui.navigation.compact-detail]
    func testThreadReturnsToItsPlaceAfterNewThreadsArriveAboveIt() throws {
        let index = try ForumIndex()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThreadTransport.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://reader.example")!, token: "fixture"),
                                 session: session)
        let window = hiddenWindow(ForumIndexView(index: index, client: client))
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        let position = try showLastThread(in: view)
        let id = "vapor.forum.thread.t11"
        func visibleRowTop() throws -> CGFloat {
            let clip = try XCTUnwrap(viewport(view)).contentView
            let frame = try XCTUnwrap(try waitFor(id, in: view).accessibilityFrame?())
            let rect = clip.convert(window.convertFromScreen(frame), from: nil)
            XCTAssertTrue(clip.bounds.intersects(rect), "Thread outside the clip \(clip.bounds) at \(rect)")
            return rect.minY - clip.bounds.minY
        }
        let top = try visibleRowTop()
        XCTAssertTrue(try waitFor(id, in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("Which build should we test on the phone?", in: view)
        let newer = (0..<6).map { n in
            ForumThread(id: "new-\(n)", project: "Notebook", title: "Review the latest beta feedback for round \(n)",
                        status: "open", authorLabel: "Kim", createdAt: 20, updatedAt: UInt64(30 - n))
        }
        index.snapshot.threads.insert(contentsOf: newer, at: 0)
        index.thread = nil  // External Back.
        let scroll = try threadList(in: view)
        let deadline = Date().addingTimeInterval(2)
        while scroll.contentView.bounds.minY <= position + 250 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            view.layoutSubtreeIfNeeded()
        }
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, position + 250)
        XCTAssertEqual(try visibleRowTop(), top, accuracy: 1)
    }

    // spec[verify field.forum.discussions] spec[verify ui.navigation.compact-detail]
    func testQuestionReturnsToItsPlaceAfterNewQuestionsArriveAboveIt() throws {
        // Peer questions occupy real rows but only the owner's question has
        // a View question action. Threads below it keep it away from the end.
        func peers(_ numbers: Range<Int>) -> [ForumQuestion] {
            numbers.map { n in
                ForumQuestion(id: "peer-\(n)", project: "Notebook", responder: "peer",
                              question: "Does build \(n) work offline?", author: "Kim", answer: nil,
                              answeredBy: nil, keptDecisionId: nil, createdAt: 2, updatedAt: UInt64(n))
            }
        }
        let index = try ForumIndex()
        index.snapshot.questions.insert(contentsOf: peers(2..<11), at: 0)
        let window = hiddenWindow(ForumIndexView(index: index, client: nil))
        defer { window.close() }
        XCTAssertFalse(window.isVisible)
        let view = try XCTUnwrap(window.contentView)
        func buttonFrame(in clip: NSClipView) throws -> CGRect {
            let frame = try XCTUnwrap(try waitFor("View question", in: view).accessibilityFrame?())
            return clip.convert(window.convertFromScreen(frame), from: nil)
        }

        let list = try threadList(in: view)
        let clip = list.contentView
        let button = try buttonFrame(in: clip)
        XCTAssertGreaterThan(button.minY, clip.bounds.maxY)
        clip.scroll(to: NSPoint(x: 0, y: button.midY - clip.bounds.height / 2))
        list.reflectScrolledClipView(clip)
        let position = clip.bounds.minY
        let before = try buttonFrame(in: clip)
        XCTAssertTrue(clip.bounds.contains(before))
        XCTAssertTrue(try waitFor("View question", in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("vapor.forum.back", in: view)
        XCTAssertEqual(index.question, "q")
        _ = try waitFor("Ready to share?", in: view)
        XCTAssertNil(find("View question", in: view))

        index.snapshot.questions.insert(contentsOf: peers(11..<20), at: 0)
        XCTAssertTrue(try waitFor("vapor.forum.back", in: view).accessibilityPerformPress?() == true)
        let restored = try threadList(in: view).contentView
        let deadline = Date().addingTimeInterval(2)
        while restored.bounds.minY <= position + restored.bounds.height && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            view.layoutSubtreeIfNeeded()
        }
        XCTAssertGreaterThan(restored.bounds.minY, position + restored.bounds.height)
        let after = try buttonFrame(in: restored)
        XCTAssertTrue(restored.bounds.contains(after))
        XCTAssertLessThan(abs((after.midY - restored.bounds.minY) - (before.midY - position)), 1)
    }

    // spec[verify field.forum.discussions]
    func testLocalCatalogDiscoveryKeepsTheSameStockForumIndexAndReader() throws {
        for reading in [false, true] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ForumCatalogTransport.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                ForumCatalogTransport.pending.withLock { $0 = nil }
            }
            let client = VaporClient(mode: .local(.defaultLocal), session: session)
            let index = try ForumIndex()
            let window = hiddenWindow(ForumIndexView(index: index, client: client))
            defer { window.close() }
            let view = try XCTUnwrap(window.contentView)
            let position = try showLastThread(in: view)
            XCTAssertNil(find("vapor.workspace.pages", in: view))
            if reading {
                XCTAssertTrue(try waitFor("vapor.forum.thread.t11", in: view).accessibilityPerformPress?() == true)
                _ = try waitFor("Which build should we test on the phone?", in: view)
            }
            let active = try XCTUnwrap(viewport(view))
            let deadline = Date().addingTimeInterval(2)
            while ForumCatalogTransport.pending.withLock({ $0 == nil }) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            try XCTUnwrap(ForumCatalogTransport.pending.withLock { $0 }).complete()
            _ = try waitFor("vapor.workspace.pages", in: view)
            XCTAssertTrue(viewport(view) === active)
            if reading {
                _ = try waitFor("Which build should we test on the phone?", in: view)
                index.thread = nil
            }
            _ = try threadList(in: view, at: position)
        }
    }

    // spec[verify field.forum.discussions]
    func testQuestionBackPreservesOnlyTheSameVisibleForumIndex() throws {
        let index = try ForumIndex()
        let window = hiddenWindow(ForumIndexView(index: index, client: nil))
        window.setContentSize(NSSize(width: 760, height: 480))
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        let position = try showLastThread(in: view)
        index.question = "q"
        _ = try waitFor("vapor.forum.back", in: view)
        XCTAssertEqual(try XCTUnwrap(viewport(view)).contentView.bounds.minY, 0, accuracy: 1)
        index.question = nil  // External Back and the phone's edge swipe clear the binding.
        _ = try threadList(in: view, at: position)
        index.filter = "Notebook"
        _ = try threadList(in: view, at: 0)
        _ = try showLastThread(in: view)
        index.host = "west"
        _ = try threadList(in: view, at: 0)
        _ = try showLastThread(in: view)
        index.readState = .restricted
        _ = try waitFor("vapor.forum.readStatus", in: view)
        XCTAssertNil(find("vapor.forum.thread.t11", in: view))
        index.readState = .ready
        _ = try threadList(in: view, at: 0)
    }

    // spec[verify field.forum.discussions] spec[verify markdown.rich.shared]
    func testForumListFormatsDecisionsAndPeerQuestionsWithoutChangingAttribution() throws {
        let window = try reader(posts: [], questions: [
            ["id": "q", "project": "demo", "audience": "peer", "author": "Agent **A**",
             "question": "Use `staging`?", "created_at_secs": 1, "updated_at_secs": 1]
        ], decisions: [
            ["id": "d", "project": "demo", "title": "## Use `main`", "status": "kept",
             "summary": "First **stable** build", "author": "Owner", "created_at_secs": 1, "updated_at_secs": 1]
        ], selected: nil)
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        _ = try waitFor("Use main", in: view)
        _ = try waitFor("First stable build", in: view)
        _ = try waitFor("Use staging?", in: view)
        _ = try waitFor("by Agent **A**", in: view)
        XCTAssertNil(find("Answer", in: view))
        XCTAssertNil(find("View question", in: view))
    }

    // spec[verify field.forum.discussions] spec[verify markdown.rich.shared]
    func testThreadOpensOnItsPostsAndKeepsProjectQuestionsSeparate() throws {
        let window = try reader(posts: [
            ["id": "p", "thread_id": "t", "project": "demo", "author": "On the build",
             "created_at_secs": 1, "body": "Upload **done**."]
        ], questions: [
            ["id": "q", "project": "demo", "audience": "owner", "author": "Agent",
             "question": "Check **release**?", "answer": "Check the `log`.", "created_at_secs": 1, "updated_at_secs": 2]
        ])
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        _ = try waitFor("Build report", in: view)
        _ = try waitFor("On the build", in: view)
        XCTAssertNil(find("Question · demo", in: view))
        XCTAssertTrue(try waitFor("vapor.forum.projectContext", in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("Check release?", in: view)
        _ = try waitFor("Check the log.", in: view)
    }

    // spec[verify field.forum.discussions] spec[verify markdown.rich.shared]
    func testOnlyAnExactKeptAnswerReplacesItsDuplicateDecision() throws {
        let question: [String: Any] = ["id": "q", "project": "demo", "audience": "owner", "author": "Agent",
            "question": "Use `staging`?", "answer": "**Yes**.", "answered_by": "Owner", "promoted_decision_id": "d",
            "created_at_secs": 1, "updated_at_secs": 2]
        let decision: [String: Any] = ["id": "d", "project": "demo", "title": "Use `staging`?", "status": "kept",
            "summary": "**Yes**.", "author": "Owner", "created_at_secs": 2, "updated_at_secs": 2]
        for change in [[:], ["id": "other"], ["author": "Other"], ["summary": "**Wait**."], ["title": "Use `test`?"]] {
            let row = decision.merging(change) { _, new in new }
            let window = try reader(posts: [], questions: [question], decisions: [row])
            defer { window.close() }
            let view = try XCTUnwrap(window.contentView)
            XCTAssertTrue(try waitFor("vapor.forum.projectContext", in: view).accessibilityPerformPress?() == true)
            _ = try waitFor("Use staging?", in: view)
            _ = try waitFor("Yes.", in: view)
            _ = try waitFor(change.isEmpty ? "Kept decision" : "Answered", in: view)
            XCTAssertEqual(find("KEPT DECISIONS", in: view) == nil, change.isEmpty)
            if change["title"] != nil { _ = try waitFor("Use test?", in: view) }
            if change["summary"] != nil { _ = try waitFor("Wait.", in: view) }
        }
    }

    // spec[verify forum.view.documents]
    func testLongOfflineThreadAppendsWithoutMountingEveryPostAtOpen() throws {
        let posts: [[String: Any]] = (0..<30).map { row in
            ["id": "p\(row)", "thread_id": "t", "project": "demo", "author": "Agent \(row)",
             "created_at_secs": row, "body": String(repeating: "Project update ", count: 65)]
        }
        let window = try reader(posts: posts)
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        _ = try waitFor("Agent 0", in: view)
        XCTAssertNil(find("Agent 29", in: view))
        XCTAssertTrue(try waitFor("vapor.forum.nextBelow", in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("Agent 12", in: view)
        _ = try waitFor("Agent 0", in: view)
        XCTAssertNil(find("Agent 29", in: view))
        XCTAssertTrue(try waitFor("vapor.forum.nextBelow", in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("Agent 29", in: view)
        _ = try waitFor("Agent 0", in: view)
        XCTAssertNil(find("vapor.forum.nextBelow", in: view))
    }

    // spec[verify forum.view.documents] spec[verify markdown.rich.shared]
    func testHostPreviewReadsAndReturnsWithoutAttachingSavedPostActions() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThreadTransport.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://reader.example")!, token: "fixture"),
                                 session: session)
        let window = try reader(posts: [["id": "p", "thread_id": "t", "project": "demo", "author": "Saved",
                                         "created_at_secs": 1, "body": "**Saved reply**"]], client: client)
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        func press(_ id: String) throws {
            XCTAssertTrue(try waitFor(id, in: view).accessibilityPerformPress?() == true)
        }
        _ = try waitFor("Quote saved post", in: view)
        _ = try waitFor("vapor.forum.markdown", in: view)
        try press("vapor.forum.hostPages")
        _ = try waitFor("Preview", in: view)
        XCTAssertNil(find("Quote saved post", in: view))
        XCTAssertNil(find("vapor.forum.markdown", in: view))
        _ = try waitFor("```vapor-view-v1\n{}\n```", in: view)
        _ = try waitFor("Later", in: view)
        _ = try waitFor("More replies", in: view)
        XCTAssertNil(find("**More replies**", in: view))
        XCTAssertNil(find("vapor.forum.next", in: view))
        XCTAssertNil(find("Quote saved post", in: view))
        XCTAssertNil(find("vapor.forum.markdown", in: view))
        _ = try waitFor("Preview", in: view)
        try press("vapor.forum.savedPosts")
        _ = try waitFor("Quote saved post", in: view)
        _ = try waitFor("vapor.forum.markdown", in: view)
        XCTAssertNil(find("Preview", in: view))
    }

    // spec[verify forum.view.documents]
    func testInterruptedReadKeepsItsPlaceButDenialsAndChangedPagesRestartThePreview() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThreadTransport.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        for host in ["denied.example", "gone.example", "expired.example", "changed.example", "busy.example"] {
            let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://" + host)!, token: "fixture")
            let window = try reader(posts: [], client: VaporClient(mode: mode, session: session))
            defer { window.close() }
            if host == "gone.example" { window.setContentSize(NSSize(width: 760, height: 480)) }
            let view = try XCTUnwrap(window.contentView)
            XCTAssertTrue(try waitFor("vapor.forum.hostPages", in: view).accessibilityPerformPress?() == true)
            _ = try waitFor("Preview", in: view)
            let (clip, bottom) = try scrollToContinuation(in: view)
            let retry = try waitFor("Retry", in: view)
            XCTAssertNil(find("Changed", in: view), host)
            if host == "busy.example" {
                XCTAssertNotNil(find("Preview", in: view), host)
                XCTAssertEqual(clip.bounds.minY, bottom, accuracy: 1, host)
            } else {
                XCTAssertNil(find("Preview", in: view), host)
                XCTAssertNil(find("vapor.forum.nextBelow", in: view), host)
                XCTAssertEqual(clip.bounds.minY, 0, accuracy: 1, host)
                XCTAssertTrue(retry.accessibilityPerformPress?() == true)
                _ = try waitFor("Preview", in: view)
                _ = try waitFor("vapor.forum.nextBelow", in: view)
            }
        }
    }

    // spec[verify forum.page.search]
    func testDeniedSearchMatchDropsTheTitleAndSnippetUntilANewSearch() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThreadTransport.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://denied.example")!, token: "fixture")
        let scope = FieldSubject(kind: .session, id: "s", host: "east", project: "demo")
        let finder = ForumPostFinder(scope: scope, client: VaporClient(mode: mode, session: session),
                                     snapshot: .init(), phrase: "creek") { _, _ in
            let data = Data("""
            {"host_id":"east","project":"demo","mode":"lexical","partial":false,
             "hits":[{"id":"p2","thread_id":"t","title":"Route notes","snippet":"Follow the creek."}]}
            """.utf8)
            return try ForumPostSearch.decode(data, scope: scope, semantic: false)
        }
        let window = hiddenWindow(finder)
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        XCTAssertTrue(try waitFor("vapor.forum.find", in: view).accessibilityPerformPress?() == true)
        XCTAssertTrue(try waitFor("vapor.forum.match.p2", in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("This post is unavailable. Search again for current matches.", in: view)
        XCTAssertNil(find("Route notes", in: view))
        XCTAssertNil(find("vapor.forum.match.p2", in: view))
        XCTAssertTrue(try waitFor("vapor.forum.find", in: view).accessibilityPerformPress?() == true)
        _ = try waitFor("vapor.forum.match.p2", in: view)
    }

    // spec[verify forum.view.documents]
    func testOldHostsAndRelaysNeverPresentTheFirstPageAsTheNextPage() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThreadTransport.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        for host in ["legacy-host.example", "legacy-relay.example"] {
            let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://" + host)!, token: "fixture")
            let window = try reader(posts: [], client: VaporClient(mode: mode, session: session))
            defer { window.close() }
            let view = try XCTUnwrap(window.contentView)
            XCTAssertTrue(try waitFor("vapor.forum.hostPages", in: view).accessibilityPerformPress?() == true)
            if host == "legacy-host.example" {
                _ = try waitFor("Old host", in: view)
                _ = try waitFor("The host offered one page. Older hosts may omit replies.", in: view)
            } else {
                _ = try waitFor("This page is unavailable. Older hosts and relays may return only the first page.", in: view)
                _ = try waitFor("Preview", in: view)
                _ = try waitFor("Retry", in: view)
                XCTAssertNil(find("Later", in: view))
            }
            XCTAssertNil(find("vapor.forum.next", in: view))
            _ = try waitFor("vapor.forum.savedPosts", in: view)
        }
    }
}
