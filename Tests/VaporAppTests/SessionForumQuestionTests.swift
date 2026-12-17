// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
@testable import VaporMacCore
#if DEBUG
@testable import VaporApp
#endif
import XCTest
@testable import VaporUI

@MainActor
final class SessionForumQuestionTests: XCTestCase {
    private func task(_ mission: String = "book", project: String = "Café", created: UInt64 = 8,
                      state: TaskState = .exited, attention: TaskAttention? = nil,
                      headline: String = "", updated: UInt64 = 12) -> TaskRecord {
        TaskRecord(id: "pass", prompt: "", title: "", provider: .codex, cwd: "/work", project: project,
                   rexSession: "", sessionId: "wrapper", state: state, headline: headline, createdAtSecs: created,
                   updatedAtSecs: updated, hostId: "studio", attention: attention,
                   facets: ["vapor.mission": ["mission_id": .string(mission), "run_id": "pass", "question_id": "wrong-id"]])
    }

    private func client(_ account: String = "one") -> VaporClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionQuestionProtocol.self]
        return VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: account),
                           session: URLSession(configuration: configuration))
    }

    // spec[verify field.forum.discussions]
    func testOnlyTheSelectedMissionPassCanOpenAQuestion() async throws {
        let client = client()
        let source = try XCTUnwrap(SessionQuestionPass(task(), mode: client.mode))
        let first = try await source.read(using: client)
        XCTAssertEqual(first, .older("newer"))
        let opened = try await source.read(after: "newer", using: client)
        guard case .opened(let question) = opened else { return XCTFail("Missing answer") }
        XCTAssertEqual(question.id, "q-pass")
        XCTAssertEqual(question.answer, "**Ship**")
        let recent = try XCTUnwrap(SessionQuestionPass(task("recent"), mode: client.mode))
        let automatic = try await recent.read(using: client)
        XCTAssertEqual(automatic, opened)
    }

    #if DEBUG
    // spec[verify field.forum.discussions]
    func testAnOffPageReplyDistinguishesASaveFromAHostConfirmation() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let thread = ForumThread(id: "t", project: "docs", title: "Review", status: "open",
                                 authorLabel: "Owner", createdAt: 1, updatedAt: 13)
        let posts = (1...13).map { ForumPost(id: "p\($0)", threadId: thread.id, project: thread.project,
                                           authorLabel: "Author \($0)", bodyMd: "Reply", createdAt: UInt64($0)) }
        let snapshot = ForumSnapshot(threads: [thread], posts: posts)
        XCTAssertEqual(snapshot.postPages(for: thread).count, 2)
        let local = ForumReplyReceipt(thread: thread, id: posts[12].id)
        let remote = ForumReplyReceipt(posts[12])
        for (receipt, expected) in [(remote, "Reply posted"), (local, "Reply saved on this device")] {
            let view = VStack {
                ForumThreadReader(thread: thread, snapshot: snapshot, client: nil, hostId: nil,
                                  scroll: VaporScrollController(), postActions: nil, lastReply: receipt)
            }.environment(\.accessibilityEnabled, true)
            let host = NSHostingView(rootView: view)
            let frame = NSRect(x: 0, y: 0, width: 320, height: 1600)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            defer { window.contentView = nil }
            window.contentView = host
            host.frame = frame
            let more = try SnapshotRenderer.element(in: host, text: "More posts", enabled: true)
            let notices: Set<String> = ["Reply posted", "Reply saved on this device"]
            let first = labels(in: host)
            XCTAssertEqual(first.intersection(notices), [expected])
            XCTAssertTrue(first.contains("Author 1"))
            XCTAssertFalse(first.contains("Author 13"))
            XCTAssertEqual(more.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: host, text: "Author 13")
            let continued = labels(in: host)
            XCTAssertTrue(continued.contains("Author 1"))
            XCTAssertTrue(continued.intersection(notices).isEmpty)
            XCTAssertFalse(continued.contains("More posts"))
        }
    }

    // spec[verify field.forum.discussions]
    func testSelectedPassOffersAnExplicitMissionAnswerAtBothWidths() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let client = client()
        let row = task("unanswered")
        for width in [320, 740] {
            var requests = [MissionAnswerReview]()
            let panel = VStack {
                Text("Session").sessionForumQuestion(task: row, client: client) { requests.append($0) }
            }.environment(\.accessibilityEnabled, true)
            let host = NSHostingView(rootView: panel)
            // The session header alone can shrink an offscreen window before the lookup completes.
            host.sizingOptions = []
            let frame = NSRect(x: 0, y: 0, width: width, height: 560)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            defer { window.contentView = nil }
            window.contentView = host
            host.frame = frame
            _ = try SnapshotRenderer.element(in: host, text: "Forum question")
            let button = try SnapshotRenderer.element(in: host, text: "Answer in Mission", enabled: true)
            XCTAssertEqual(host.visibleRect.size, frame.size)
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            XCTAssertEqual(requests.map(\.host), ["studio"])
            XCTAssertEqual(requests.map(\.mission), ["unanswered"])
            let studio = HostSummary(hostId: "studio", name: "Desk", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
            var closed = false
            let page = VaporMissionWorkspace(client: client, hosts: [studio], host: nil, projects: [], online: true,
                                             allowFieldReads: false, seed: nil, answerReview: try XCTUnwrap(requests.first),
                                             answerAuthorized: { true }, close: { closed = true }, openSession: { _ in })
            let editor = NSHostingView(rootView: page.environment(\.accessibilityEnabled, true))
            editor.sizingOptions = []
            window.contentView = editor
            editor.frame = frame
            _ = try SnapshotRenderer.element(in: editor, text: "Answer", inScroll: true)
            let send = try SnapshotRenderer.element(in: editor, text: "Send answer", inScroll: true)
            XCTAssertEqual(editor.visibleRect.size, frame.size)
            XCTAssertEqual(send.isAccessibilityEnabled?(), false)
            _ = try SnapshotRenderer.element(in: editor, text: "Desk")
            let management: Set<String> = ["Expand Forum", "Pause", "Edit brief", "Brief"]
            let visible = labels(in: editor)
            XCTAssertTrue(visible.contains("Send answer"))
            XCTAssertEqual(visible.intersection(management), [])
            let back = try SnapshotRenderer.element(in: editor, text: "Back", enabled: true)
            XCTAssertEqual(back.accessibilityPerformPress?(), true)
            XCTAssertTrue(closed)

            let normal = VaporMissionWorkspace(client: client, hosts: [studio], host: nil, projects: [], online: true,
                                               allowFieldReads: false, seed: nil, initialMission: "unanswered",
                                               close: {}, openSession: { _ in })
            let detail = NSHostingView(rootView: normal.environment(\.accessibilityEnabled, true))
            detail.sizingOptions = []
            window.contentView = detail
            detail.frame = frame
            _ = try SnapshotRenderer.element(in: detail, text: "Send answer", inScroll: true)
            XCTAssertEqual(labels(in: detail).intersection(management), management)
        }
    }

    // spec[verify field.tab.several] spec[verify field.agent.tabs+2]
    func testPanelPinsAndSelectionStayBoundToTheRecordAndRevision() throws {
        let subject = FieldSubject(kind: .session, id: "session", host: "studio", project: "demo")
        let reading = FieldForumReading(subject, mode: .local(.defaultLocal))
        func panel(_ tabs: [String], revision: Int, focus: String? = nil) throws -> ConversationPanel {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: ConversationPanel.query(subject)) as? [String: Any])
            object["tabs"] = tabs.map { ["id": $0, "app": "forum", "title": $0, "target": "thread-" + $0] }
            object["revision"] = revision
            object["focus"] = focus
            return try ConversationPanel.read(JSONSerialization.data(withJSONObject: object), for: subject)
        }
        let initial = try panel(["first", "last"], revision: 0)
        reading.folded = true
        reading.apply(initial)
        XCTAssertEqual(reading.thread, "thread-first")
        XCTAssertFalse(reading.folded)
        reading.select(initial.tabs.last)
        reading.thread = "another-post"
        reading.folded = true
        reading.apply(try panel(["last", "first"], revision: 1))
        XCTAssertEqual(reading.thread, "another-post")
        XCTAssertTrue(reading.folded)
        reading.apply(try panel(["last", "first"], revision: 2, focus: "first"))
        XCTAssertEqual(reading.thread, "thread-first")
        XCTAssertFalse(reading.folded)
        reading.apply(try panel(["stale"], revision: 1))
        XCTAssertEqual(reading.tab?.id, "first")
        let empty = try panel([], revision: 3)
        reading.apply(empty)
        XCTAssertNil(reading.thread)
        let edited = try XCTUnwrap(empty.adding(.forum))
        XCTAssertEqual(edited.revision, 3)
        XCTAssertEqual(edited.tabs.first?.id, edited.focus)
        XCTAssertEqual(edited.removing(try XCTUnwrap(edited.tabs.first)), empty)
        XCTAssertThrowsError(try panel(["duplicate", "duplicate"], revision: 4))
        XCTAssertThrowsError(try panel(["unsafe/path"], revision: 4))
        XCTAssertThrowsError(try panel(["good"], revision: 4, focus: "missing"))
        let other = FieldSubject(kind: .mission, id: "session", host: "studio", project: "demo")
        XCTAssertThrowsError(try ConversationPanel.read(JSONEncoder().encode(edited), for: other))
    }

    // spec[verify field.panel.above-title]
    func testForumPanelStaysAboveTheSelectionWhenTheHostIsUnavailable() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let subject = FieldSubject(kind: .session, id: "item", host: "studio", project: "demo")
        for width: CGFloat in [306, 810] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 540)
            let root = VaporFieldDetail(subject: subject, client: nil, projects: []) {
                Text("Selected session")
            }
                .environment(\.accessibilityEnabled, true)
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame = frame
            defer { window.contentView = nil }
            for action in ["Expand Forum", "Collapse Forum"] {
                let button = try SnapshotRenderer.element(in: host, text: action, enabled: true)
                let hit = try XCTUnwrap(button.accessibilityFrame?())
                XCTAssertGreaterThanOrEqual(hit.height, 30)
                let selected = try SnapshotRenderer.element(in: host, text: "Selected session")
                let title = try XCTUnwrap(selected.accessibilityFrame?())
                XCTAssertGreaterThan(hit.minY, title.maxY)
                if action == "Collapse Forum" {
                    XCTAssertGreaterThan(window.frame.maxY - hit.maxY, 140)
                }
                XCTAssertTrue(labels(in: host).isDisjoint(with: ["Saved Fuel points", "Show Field", "Hide Field", "Refresh"]))
                XCTAssertEqual(button.accessibilityPerformPress?(), true)
            }
            _ = try SnapshotRenderer.element(in: host, text: "Expand Forum", enabled: true)
        }
    }

    private func labels(in root: NSObject) -> Set<String> {
        var labels = Set<String>()
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: NSObject) {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return }
            for key in [#selector(NSView.accessibilityLabel), #selector(NSView.accessibilityValue)] {
                if node.responds(to: key), let label = node.perform(key)?.takeUnretainedValue() as? String {
                    labels.insert(label)
                }
            }
            let key = #selector(NSView.accessibilityChildren)
            guard node.responds(to: key), let children = node.perform(key)?.takeUnretainedValue() as? NSArray else { return }
            for case let child as NSObject in children { visit(child) }
        }
        visit(root)
        return labels
    }
    #endif

    func testOnlyTheSameSelectedPassCanOpenAnUnansweredOwnerQuestion() async throws {
        let client = client()
        let row = task("unanswered")
        let source = try XCTUnwrap(SessionQuestionPass(row, mode: client.mode))
        guard case .opened(let question) = try await source.read(using: client) else { return XCTFail("No question") }
        let review = try XCTUnwrap(MissionAnswerReview(source, question: question))
        let host = HostSummary(hostId: "studio", name: "Desk", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [row], hosts: [host])
        func allows(_ selected: TaskRecord?) -> Bool { review.canOpen(selected, in: state, mode: client.mode) }
        XCTAssertTrue(allows(row))
        XCTAssertFalse(allows(nil))
        XCTAssertFalse(allows(task()))
        XCTAssertFalse(allows(task("unanswered", project: "Cafe\u{301}")))
        XCTAssertFalse(allows(task("unanswered", created: 9)))
        XCTAssertFalse(review.canOpen(row, in: state, mode: self.client("other").mode))
        state.tasks.append(row)
        XCTAssertFalse(allows(row))
        state.tasks = [row]
        state.hosts.append(host)
        XCTAssertFalse(allows(row))
        state.hosts = [host]
        state.selectedHostId = "other"
        XCTAssertFalse(allows(row))
        state.selectedHostId = nil
        state.subscriptionRequired = true
        XCTAssertFalse(allows(row))
        state.subscriptionRequired = false
        state.connection = .disconnected
        XCTAssertFalse(allows(row))
        for mission in ["recent", "agent"] {
            let other = try XCTUnwrap(SessionQuestionPass(task(mission), mode: client.mode))
            guard case .opened(let question) = try await other.read(using: client) else { return XCTFail("No question") }
            XCTAssertNil(MissionAnswerReview(other, question: question))
        }
    }

    func testDoNotGuessFromAProjectOrADifferentPass() async throws {
        let client = client()
        for mission in ["no-project", "other-project", "other-wake", "no-launch", "bad-id", "missing"] {
            let source = try XCTUnwrap(SessionQuestionPass(task(mission), mode: client.mode))
            let result = try await source.read(using: client)
            XCTAssertEqual(result, .absent, mission)
        }
        for mission in ["other-host", "question-host", "question-project", "wrong-id"] {
            let source = try XCTUnwrap(SessionQuestionPass(task(mission), mode: client.mode))
            do {
                _ = try await source.read(using: client)
                XCTFail("A mismatched reply escaped its original scope")
            } catch VaporClientError.invalidResponse {}
        }
    }

    func testReadOnAttentionOrCompletionWithoutFollowingEveryActivityUpdate() throws {
        let mode = client().mode
        let active = try XCTUnwrap(SessionQuestionPass(task(state: .working), mode: mode))
        XCTAssertEqual(active, SessionQuestionPass(task(state: .working, headline: "Reading", updated: 13), mode: mode))
        let attention = TaskAttention(kind: .question, message: "Ship?", sinceSecs: 20)
        let waiting = try XCTUnwrap(SessionQuestionPass(task(state: .working, attention: attention), mode: mode))
        XCTAssertNotEqual(waiting, active)
        XCTAssertEqual(waiting, SessionQuestionPass(task(state: .waiting, attention: attention, updated: 21), mode: mode))
        let idle = try XCTUnwrap(SessionQuestionPass(task(state: .idle), mode: mode))
        XCTAssertNotEqual(active, idle)
        XCTAssertNotEqual(idle, SessionQuestionPass(task(state: .exited), mode: mode))
    }

    func testReplacingTheSessionOrAccountDiscardsTheReader() async throws {
        let first = client()
        let next = client("two")
        let source = try XCTUnwrap(SessionQuestionPass(task(), mode: first.mode))
        XCTAssertNotEqual(source, SessionQuestionPass(task(project: "Cafe\u{301}"), mode: first.mode))
        XCTAssertNotEqual(source, SessionQuestionPass(task(created: 9), mode: first.mode))
        XCTAssertNotEqual(source, SessionQuestionPass(task(), mode: next.mode))
        var row = task()
        row.hostId = nil
        XCTAssertNil(SessionQuestionPass(row, mode: first.mode))
        row.hostId = "elsewhere"
        XCTAssertNotEqual(source, SessionQuestionPass(row, mode: first.mode))
        row.hostId = "studio"
        row.facets["vapor.mission"] = ["mission_id": "book", "run_id": "wrapper"]
        XCTAssertNil(SessionQuestionPass(row, mode: first.mode))
        row.facets = ["plugin": ["question_id": "q-pass", "mission_id": "book", "run_id": "pass"]]
        XCTAssertNil(SessionQuestionPass(row, mode: first.mode))
        XCTAssertNil(SessionQuestionPass(task(project: "*"), mode: first.mode))
        do {
            _ = try await source.read(using: next)
            XCTFail("A previous account's question reached a new account")
        } catch VaporClientError.invalidResponse {}
    }
}

private final class SessionQuestionProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, (url.pathComponents.count == 5 || url.path == "/v1/missions/unanswered"),
              url.host == "example.invalid", request.httpMethod == "GET",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(.init(name: "host_id", value: "studio")) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let key = url.pathComponents[2] == "missions" ? url.pathComponents[3] : url.lastPathComponent
        let host = key == "other-host" ? "elsewhere" : "studio"
        let project = key == "other-project" ? "Cafe\u{301}" : "Café"
        var reply: [String: Any] = ["host": host]
        if url.path == "/v1/missions/unanswered" {
            reply = ["id": key, "host": host, "revision": 1, "status": "active", "pending_wake": false,
                     "balance_microfuel": 25, "goals": [],
                     "brief": ["title": "Review", "project": project, "cwd": "/work", "instructions": "Check the text.",
                               "work_class": "taste", "daily_microfuel": 40, "estimate_microfuel": 20, "capacity_microfuel": 80,
                               "wake": ["kind": "question", "question_id": "open"]]]
        } else if url.path == "/v1/missions/\(key)/passes" {
            let newer = key == "book" && !items.contains(.init(name: "after", value: "newer"))
            let question: String = switch key {
            case "unanswered": "open"
            case "agent": "agent"
            case "bad-id": ".."
            case "question-host": "other-host"
            case "question-project": "other-project"
            case "wrong-id": "wrong-id"
            default: "q-pass"
            }
            let wake = ["kind": key == "other-wake" ? "manual" : "question", "question_id": question]
            var pass: [String: Any] = ["id": newer || key == "missing" ? "newer" : "pass",
                "mission_id": key, "started_at_secs": 6, "reserved_microfuel": 2, "estimated_settlement": false,
                "launch_claimed": key != "no-launch", "routes": [], "checkpoint": ["result": "Done", "next_wake": wake]]
            if key != "no-project" { pass["project"] = project }
            reply["passes"] = [pass]
            if newer { reply["next_cursor"] = "newer" }
        } else if url.path == "/v1/forum/questions/\(key)", items.contains(.init(name: "project", value: "Café")) {
            var question: [String: Any] = ["id": key == "wrong-id" ? "q-other" : key, "project": project, "audience": "owner",
                                 "author": "manager", "question": "Ship?", "created_at_secs": 9, "updated_at_secs": 11]
            if key == "agent" { question["audience"] = "agent" }
            else if key != "open" { question["answer"] = "**Ship**" }
            reply["question"] = question
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }
}
