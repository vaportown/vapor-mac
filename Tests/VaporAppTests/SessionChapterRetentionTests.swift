// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionChapterRetentionTests: XCTestCase {
    @MainActor private final class History {
        let page: Data
        var reads = 0
        var waiting = true

        init(_ row: SessionSummary) throws {
            let fields: [String: Any] = [
                "state": "ready", "host_id": row.hostID, "task_id": row.taskID, "session_id": try XCTUnwrap(row.sessionID),
                "trail_session_id": try XCTUnwrap(row.selection.trailID), "source": "supplied_digests", "earlier": [],
                "chapters": [["first_turn": row.chapter.first, "last_turn": row.chapter.last, "summary": row.chapter.summary]],
                "latest_turn": ["turn": row.latest.turn, "exchange_id": row.latest.exchangeID, "summary": row.latest.summary],
                "pending_from": try XCTUnwrap(row.pendingFrom)
            ]
            page = try JSONSerialization.data(withJSONObject: fields)
        }

        func load(_ query: SessionChapterRequest) async throws -> SessionChapters? {
            reads += 1
            switch reads {
            case 2:
                let end = ContinuousClock.now + .seconds(5)
                while waiting && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
                guard !waiting else { throw URLError(.timedOut) }
            case 3: throw URLError(.timedOut)
            case 4: return try query.read(Data(#"{"state":"unavailable","reason":"scope_changed"}"#.utf8))
            default: break
            }
            return try query.read(page)
        }
    }

    // spec[verify session.content.relay-opt-in] spec[verify session.summary.relay-form]
    func testSharingDistinguishesAnActivityPageFromAnUnavailableOrReplacedConversation() async throws {
        let fixture = try ReaderScrollFixture()
        let task = fixture.tasks[0], row = fixture.replies[0]
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: row.hostID)
        let request = try XCTUnwrap(SessionChapterRequest(task: task, features: host, local: true))
        let scope = try XCTUnwrap(SharedChapterScope(task))
        let binding = try scope.binding(owner: "fixture-owner")
        let trail = try XCTUnwrap(row.selection.trailID)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: History(row).page) as? [String: Any])
        // Nearby reads never request a cross-conversation timeline.
        fields["earlier"] = nil
        @MainActor func check(_ response: [String: Any]) async throws -> ChapterShareCheck {
            let data = try JSONSerialization.data(withJSONObject: response)
            return try await ChapterShareCheck.run(validate: { task }, binding: { binding }, read: { try request.read(data) })
        }
        let ready = try await check(fields)
        XCTAssertEqual(ready, .ready(binding: binding, trail: trail))
        let page = try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: fields)))
        let shared = try SharedChapterHistory(page, prompt: task.prompt)
        // The chapter contains links. Its redaction must not block the separate, permitted result.
        XCTAssertNil(shared.chapters.last?.summary)
        XCTAssertEqual(try SharedChapterHistory.read(shared.encode(), expand: nil).latest, row.latest.summary)
        let status = "The first turn has no generated summary."
        let excerpt = "Excerpt · private reply."
        let refused = "Summary unavailable. This turn exceeds the helper fuel limit."
        for (chapter, latest, expected) in [
            (status, refused, ChapterShareCheck.noSummary), (status, excerpt, .noSummary),
            (status, task.prompt, .noSummary), ("/private/path", "Recorded.", ready),
            ("Checked the archive.", excerpt, ready), ("Checked the archive.", refused, ready)
        ] {
            var first = fields
            first["pending_from"] = 2
            first["chapters"] = [["first_turn": 1, "last_turn": 1, "summary": chapter]]
            first["latest_turn"] = ["turn": 1, "exchange_id": "e1", "summary": latest]
            let decision = try await check(first)
            XCTAssertEqual(decision, expected)
        }
        // A withheld latest turn does not retire older, expandable history.
        var older = fields
        older["pending_from"] = 3
        older["chapters"] = [["first_turn": 1, "last_turn": 2, "summary": "/private/path"]]
        older["latest_turn"] = ["turn": 2, "exchange_id": "e2", "summary": refused]
        let expandable = try await check(older)
        XCTAssertEqual(expandable, ready)
        let expandablePage = try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: older)))
        let overview = try SharedChapterHistory(expandablePage, prompt: task.prompt)
        XCTAssertNil(overview.latest)
        XCTAssertNil(overview.chapters.last?.summary)
        XCTAssertTrue(try SharedChapterHistory.read(overview.encode(), expand: nil).permits(1))
        fields["source"] = "indexed_activity"
        let activity = try await check(fields)
        XCTAssertEqual(activity, .noSummary)
        fields["source"] = "supplied_digests"
        fields["chapters"] = []
        fields["latest_turn"] = nil
        fields["pending_from"] = 1
        let empty = try await check(fields)
        XCTAssertEqual(empty, .noSummary)
        do {
            _ = try await check(["state": "unavailable", "reason": "reader_busy"])
            XCTFail("A failed read cannot confirm that a summary is missing.")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        fields["trail_session_id"] = "codex:" + String(repeating: "0", count: 24)
        do {
            _ = try await check(fields)
            XCTFail("A different conversation cannot supply the sharing status.")
        } catch SessionChapterRequest.ReadFailure.conversationChanged {}
    }

    // spec[verify session.live.revocation] spec[verify session.content.relay-opt-in]
    func testRetiringAShareDuringEitherLookupRejectsTheResult() async throws {
        let fixture = try ReaderScrollFixture()
        let task = fixture.tasks[0], row = fixture.replies[0]
        let scope = try XCTUnwrap(SharedChapterScope(task))
        let binding = try scope.binding(owner: "fixture-owner")
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: row.hostID)
        let request = try XCTUnwrap(SessionChapterRequest(task: task, features: host, local: true))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: History(row).page) as? [String: Any])
        fields["earlier"] = nil
        for source in ["indexed_activity", "supplied_digests"] {
            fields["source"] = source
            let page = try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: fields)))
            for retireAt in 0...2 {
                var reads = 0
                let visit = UUID()
                var current = visit
                let grant = SharedChapterAccess(scope: scope) { current = UUID() }
                if retireAt == 0 { grant.revoke() }
                do {
                    _ = try await ChapterShareCheck.run(validate: {
                        guard visit == current else { throw CancellationError() }
                        return task
                    }, binding: {
                        reads += 1
                        if retireAt == 1 { grant.revoke() }
                        return binding
                    }, read: {
                        reads += 1
                        grant.revoke()
                        return page
                    })
                    XCTFail("Neither a sharing code nor a notice belongs to the next visit.")
                } catch is CancellationError {}
                XCTAssertEqual(reads, retireAt)
            }
        }
    }

    // spec[ref summary.reader.disclosure] spec[ref summary.final.fallback]
    func testOneSummaryCueWhileHistoryLoadsAndWhenANewerRawReplyReplacesTheLastTurn() throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(policy) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("An invisible chapter reader is required") }
        VaporFonts.register()
        let fixture = try ReaderScrollFixture(linkedReply: true)
        let host = DaemonFeatures(version: nil, features: [
            "history-session-summaries-v2", "history-reply-excerpt-v1", "history-chapters-v1",
            "history-session-timeline-v1", "history-turn-original-v1"
        ], host: "studio")
        let query = try XCTUnwrap(SessionChapterRequest(task: fixture.tasks[0], features: host, local: true))
        let row = fixture.replies[0]
        let history = try XCTUnwrap(query.localHistory(expanding: nil).read(History(row).page))
        let display = SessionChapterDisplay(summary: row)
        func page(history: SessionChapters?, reply: LastReply?) -> some View {
            let compact = CurrentChapterText(display: display, request: query, reply: reply)
            return SessionChapterList(result: history, request: query, expanded: .constant(nil), preview: nil,
                                      reply: reply, fallback: history == nil ? compact : nil)
                .environment(VaporOverlayCoordinator())
                .environment(\.accessibilityEnabled, true)
                .transaction { $0.disablesAnimations = true }
        }
        let frame = CGRect(x: 0, y: 0, width: 360, height: 2400)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: page(history: history, reply: nil))
        view.sizingOptions = []
        view.frame = frame
        window.contentView = view
        for reply in [nil, try XCTUnwrap(LastReply(row, request: query))] {
            for result in [history, nil, history] {
                view.rootView = page(history: result, reply: reply)
                view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                var pending: [NSObject] = [view]
                var seen = Set<ObjectIdentifier>()
                var labels: [String] = []
                var headings: [String] = []
                while seen.count < 512, let item = pending.popLast() {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    let spoken = [#selector(NSView.accessibilityLabel), #selector(NSView.accessibilityValue)]
                        .compactMap { key -> String? in
                            item.responds(to: key) ? item.perform(key)?.takeUnretainedValue() as? String : nil
                        }.joined(separator: " ")
                    if spoken.contains("Summary") { labels.append(spoken) }
                    if !spoken.isEmpty && spoken.count < 85 { headings.append(spoken) }
                    pending.append(contentsOf: SnapshotRenderer.accessibilityChildren(of: item))
                }
                XCTAssertTrue(pending.isEmpty, "Check the entire accessibility tree for repeated labels")
                XCTAssertEqual(labels.count, 1, "history \(result != nil), raw reply \(reply != nil), labels \(headings)")
            }
        }
    }

    // spec[ref session.timeline.chapter-reader] spec[ref summary.final.fallback] spec[ref session.live.revocation]
    func testKeepReadingTheCurrentChapterWhileItsNextReplyIsChecked() async throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(policy) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("An invisible chapter reader is required") }
        VaporFonts.register()
        let fixture = try ReaderScrollFixture(linkedReply: true)
        let flags = ["history-session-summaries-v2", "history-reply-excerpt-v1", "history-chapters-v1",
                     "history-session-timeline-v1", "history-turn-original-v1"]
        let host = DaemonFeatures(version: nil, features: flags, host: "studio")
        let request = try XCTUnwrap(SessionChapterRequest(task: fixture.tasks[0], features: host, local: true))
        let history = try History(fixture.replies[0])
        let reading = VaporReadingPosition()
        func panel(_ index: Int) -> some View {
            VaporSmoothScrollView(controller: reading.controller, wheelTargetsViewport: true) {
                VStack(alignment: .leading, spacing: 12) {
                    SessionChapterPanel(request: request, updatedAt: 0, summary: fixture.replies[index],
                                        check: .init(revision: 0, eligible: false), load: history.load)
                        .id(request)
                        .vaporListRow("chapters")
                    Color.clear.frame(height: 430)
                }
                .vaporReadingDocument(reading, scope: request)
            }
            .environment(VaporOverlayCoordinator())
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        }
        let frame = CGRect(x: 0, y: 0, width: 360, height: 560)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: panel(0))
        view.sizingOptions = []
        view.frame = frame
        window.contentView = view

        func paragraphs(_ node: NSView) -> [NSTextView] {
            if let text = node as? NSTextView { return [text] }
            return node.subviews.flatMap(paragraphs)
        }
        func control(_ id: String? = nil, text: String? = nil) -> AnyObject? {
            var pending: [NSObject] = [view]
            var seen = Set<ObjectIdentifier>()
            while seen.count < 512, let item = pending.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                func read(_ key: Selector) -> String? {
                    item.responds(to: key) ? item.perform(key)?.takeUnretainedValue() as? String : nil
                }
                if id == nil || read(#selector(NSView.accessibilityIdentifier)) == id,
                   text == nil || read(#selector(NSView.accessibilityValue)) == text || read(#selector(NSView.accessibilityLabel)) == text {
                    return item
                }
                pending.append(contentsOf: SnapshotRenderer.accessibilityChildren(of: item))
            }
            return nil
        }
        func wait(_ step: Int?, reads: Int, confirmed: Bool, error: Bool = false,
                  file: StaticString = #filePath, line: UInt = #line) async throws -> [NSTextView] {
            let deadline = ContinuousClock.now + .seconds(3)
            var settled = 0
            repeat {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(6))
                let texts = paragraphs(view)
                let current = texts.filter { $0.string.contains("Checked build ") }
                let correctReply = step.map { step in
                    texts.contains { $0.string.contains("Passed step \(100 + step).") }
                } ?? texts.isEmpty
                let ready = history.reads == reads && correctReply && current.count == (step == nil ? 0 : 8)
                    && (control("vapor.chapter.1") != nil) == confirmed
                    && (control(text: "Couldn’t load chapter history.") != nil) == error
                settled = ready ? settled + 1 : 0
                if settled == 3 { return current }
            } while ContinuousClock.now < deadline
            XCTFail("Expected the current excerpt and the authorized chapter controls", file: file, line: line)
            throw CancellationError()
        }

        let first = try await wait(0, reads: 1, confirmed: true)
        // This reader is ineligible for original-turn reads. Expanding the
        // current disclosure changes only its local controls.
        let original = try XCTUnwrap(control("vapor.session.original", text: "Collapsed"))
        XCTAssertEqual(original.accessibilityPerformPress?(), true)
        _ = try await wait(0, reads: 1, confirmed: true)
        XCTAssertNotNil(control("vapor.session.original", text: "Expanded"))
        let passage = try XCTUnwrap(first.first { $0.string.contains("Checked build 4 ") })
        reading.controller.scrollTo(y: 140, animated: false)
        let selection = NSRange(location: 0, length: 7)
        passage.setSelectedRange(selection)
        _ = try await wait(0, reads: 1, confirmed: true)
        XCTAssertEqual(try XCTUnwrap(passage.enclosingScrollView).contentView.bounds.minY, 140, accuracy: 0.5)
        let start = passage.convert(passage.bounds, to: view).minY
        func check(_ current: [NSTextView], file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertNotNil(control("vapor.session.original", text: "Collapsed"), file: file, line: line)
            XCTAssertEqual(current.map(ObjectIdentifier.init), first.map(ObjectIdentifier.init), file: file, line: line)
            let sameLine = try XCTUnwrap(current.first { $0.string.contains("Checked build 4 ") }, file: file, line: line)
            XCTAssertEqual(sameLine.selectedRange(), selection, file: file, line: line)
            XCTAssertEqual(sameLine.convert(sameLine.bounds, to: view).minY, start, accuracy: 0.5, file: file, line: line)
        }
        view.rootView = panel(1)
        try check(await wait(1, reads: 2, confirmed: false))
        history.waiting = false
        try check(await wait(1, reads: 2, confirmed: true))
        view.rootView = panel(2)
        try check(await wait(2, reads: 3, confirmed: false, error: true))
        view.rootView = panel(3)
        _ = try await wait(nil, reads: 4, confirmed: false, error: true)
        XCTAssertNil(control("vapor.session.original"))
        XCTAssertNil(passage.window)
        view.rootView = panel(4)
        let updated = try await wait(4, reads: 5, confirmed: true)
        XCTAssertFalse(updated.contains { $0 === passage })
        XCTAssertFalse(window.isVisible)
    }
}
