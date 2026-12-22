// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import Observation
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

private final class NoSessionNetwork: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

@MainActor
final class SessionSummaryCacheTests: XCTestCase {
    private let features = DaemonFeatures(version: "fixture", features: ["history-session-summaries-v2"], host: "studio")

    // spec[verify session.grid.activity] spec[verify markdown.source.utf8]
    func testGridLabelsFollowOnlyVisibleAuthorizedBytesAndExpireWithTheirSource() throws {
        func read(_ result: String, _ response: String, host: String = "studio") throws -> SessionSummary {
            let service = DaemonFeatures(version: "fixture", features: features.features, host: host)
            let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task("book")], features: service, local: true))
            let payload = try data(request, pending: true, preview: true, result: result, response: response)
            return try XCTUnwrap(request.read(payload).first)
        }
        var calls = [String]()
        func render(_ source: String) -> String {
            calls.append(source)
            return VaporMarkdownPreview.cardText(source)
        }
        let label = "Excerpt · **Checks** passed."
        let row = try read(label, "See **café**.")
        XCTAssertNil(SessionGridSummary(row, visible: false, render: render).result)
        XCTAssertTrue(calls.isEmpty)
        let first = SessionGridSummary(row, render: render)
        XCTAssertEqual(first.result, "Excerpt · Checks passed.")
        XCTAssertEqual(first.pending, "See café.")
        XCTAssertEqual(calls, ["**Checks** passed.", "See **café**."])
        calls.removeAll()
        XCTAssertEqual(SessionGridSummary(row, replacing: first, render: render), first)
        let corrected = try read(label, "See **cafe\u{301}**.")
        let live = SessionGridSummary(corrected, replacing: first, render: render)
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(try XCTUnwrap(live.pending).utf8.elementsEqual("See cafe\u{301}.".utf8))
        let expired = live.withoutPreview()
        XCTAssertNil(expired.pending)
        XCTAssertNil(expired.summary.pendingTurn)
        XCTAssertEqual(expired.result, first.result)
        calls.removeAll()
        let late = SessionGridSummary(row, replacing: expired, includePreview: false, render: render)
        XCTAssertNil(late.pending)
        let unavailable = try read("Summary unavailable. Turn failed.", "Waiting")
        XCTAssertNil(SessionGridSummary(unavailable, includePreview: false, render: render).result)
        XCTAssertTrue(calls.isEmpty)
        let other = try read(label, "See **café**.", host: "elsewhere")
        _ = SessionGridSummary(other, replacing: first, render: render)
        XCTAssertEqual(calls.count, 2)
    }

    // spec[verify summary.pending.accessible]
    func testTheChapterReaderDrawsTextInStaticCaptures() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let example = SnapshotRenderer.chapterExample()
        let url = temporarySnapshotURL()
        try SnapshotRenderer.renderPNG(view: example.makeView(), to: url, size: example.size)
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        // A window expanded by a minimum-width probe captured only the
        // background. Check both halves without depending on exact fonts.
        for half in 0..<2 {
            let start = half * image.pixelsHigh / 2
            let middle = image.pixelsHigh / 2
            var light = 0
            for y in stride(from: start, to: start + middle, by: 5) {
                if light > 20 { break }
                for x in stride(from: 24, to: image.pixelsWide - 24, by: 5) {
                    if let c = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       c.redComponent > 0.5, c.alphaComponent > 0.5 { light += 1 }
                }
            }
            XCTAssertGreaterThan(light, 20, "Missing chapter text in half \(half)")
        }
    }

    #if DEBUG
    // spec[verify summary.pending.original] spec[verify summary.pending.accessible]
    func testCompactChapterReaderReplacesPendingAndWithdrawnText() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = try SnapshotRenderer.renderChapterChanges(to: folder)
        var expected: [(name: String, width: Int, height: Int)] = []
        for state in ["pending", "complete", "withdrawn", "rebound", "waiting", "delayed",
                      "recovered", "older", "confirmed", "newer-reply"] {
            expected.append(("session-chapters-\(state)", 640, 1280))
        }
        for width in [320, 410] {
            expected.append(("session-menu-tools-\(width)", width * 2, 208))
            expected.append(("session-menu-paused-\(width)", width * 2, 208))
        }
        for state in ["expanded", "folded", "withdrawn", "recovered"] {
            expected.append(("session-original-\(state)", 640, 800))
        }
        for width in [320, 560] {
            expected.append(("session-steer-\(width)", width * 2, 388))
            expected.append(("session-steer-retry-\(width)", width * 2, 388))
        }
        for width in [320, 560] {
            expected.append(("session-review-\(width)", width * 2, 680))
            expected.append(("session-answer-\(width)", width * 2, 680))
        }
        expected.append(("session-peer-answer-320", 640, 680))
        expected.append(("session-reply-submitted", 640, 480))
        expected.append(("session-reply-next", 640, 480))
        XCTAssertEqual(paths, expected.map { folder.appendingPathComponent($0.name + ".png").path })
        var screens = Set<Data>()
        for (path, screen) in zip(paths, expected) {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            XCTAssertTrue(screens.insert(bytes).inserted, "The reader did not change at " + path)
            let image = try XCTUnwrap(NSBitmapImageRep(data: bytes))
            XCTAssertEqual(image.pixelsWide, screen.width, screen.name)
            XCTAssertEqual(image.pixelsHigh, screen.height, screen.name)
        }
    }

    private func inspect<Panel: View>(_ panel: Panel, width: CGFloat = 320, _ verify: @escaping (NSView) throws -> Void) throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let size = CGSize(width: width, height: 400)
        let view = panel.frame(width: size.width, height: size.height, alignment: .topLeading)
            .environment(\.accessibilityEnabled, true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) } }
        try SnapshotRenderer.renderPNG(view: view, to: url, size: size, prepare: verify)
    }

    func testSeparateReplyRowsWithTheSameTextCountTwice() throws {
        let result = "The packages passed."
        try inspect(VStack {
            SessionSummaryBody(text: result)
            SessionSummaryBody(text: result)
        }) { host in
            let matches = SnapshotRenderer.chapterText(in: host).filter { $0.contains(result) }
            XCTAssertEqual(matches.count, 2)
        }
    }

    // spec[verify session.timeline.from-trail] spec[verify summary.pending.original]
    func testTheReaderWithdrawsUnverifiedTextUntilRetryConfirmsTheConversation() throws {
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v2"], host: "studio")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [task("book")], features: host, local: true))
        let compact = try XCTUnwrap(batch.read(data(batch, pending: true, preview: true)).first)
        let request = try XCTUnwrap(SessionChapterRequest(task: task("book"), features: host, local: true))
        // An ordinary read timeout gives no evidence of a conversation change.
        let timeout = SessionChapterPanel(request: request, updatedAt: 1, summary: compact) { _ in throw URLError(.timedOut) }
        try inspect(timeout, width: 560) { host in
            _ = try SnapshotRenderer.element(in: host, text: "Couldn’t load chapter history.")
            _ = try SnapshotRenderer.element(in: host, text: "The packages passed.")
            _ = try SnapshotRenderer.element(in: host, text: "Check signatures")
        }
        var attempt = 0
        let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: compact) { query in
            attempt += 1
            // The wrapper, title, and latest turn match even on a different conversation.
            let page: [String: Any] = [
                "host_id": "studio", "task_id": "book", "state": "ready", "source": "supplied_digests",
                "trail_session_id": attempt == 1 ? "codex:be091036101ef54cb90cfb22" : "codex:22635b11502532f4bbc60355",
                "chapters": [["first_turn": 1, "last_turn": 3, "title": "Check build book", "summary": "Tested the packages."]],
                "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": "The packages passed."]
            ]
            return try query.read(JSONSerialization.data(withJSONObject: page))
        }
        try inspect(panel) { host in
            let retry = try SnapshotRenderer.element(in: host, text: "Retry chapter history", enabled: true)
            XCTAssertNoThrow(try SnapshotRenderer.rejectChapterText(["Tested the packages.", "The packages passed.", "Check signatures"], in: host))
            _ = try SnapshotRenderer.element(in: host, text: "Couldn’t load chapter history.")
            XCTAssertEqual(retry.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.chapter.1", enabled: true)
            _ = try SnapshotRenderer.element(in: host, text: "The packages passed.")
            XCTAssertEqual(SessionDisplay(self.task("book"), summary: compact).title, "Check the build")
            _ = try SnapshotRenderer.element(in: host, text: "Check build book · Turns 1–3", enabled: true)
            try SnapshotRenderer.rejectChapterText(["Current chapter · Turns 1–3"], in: host)
            XCTAssertEqual(attempt, 2)
        }
    }

    @Observable fileprivate final class Visit {
        var selected = true
    }

    private struct Reader: View {
        let visit: Visit
        let panel: SessionChapterPanel
        let cache: SessionSummaryCache
        let id: String

        var body: some View {
            var reader = panel
            reader.check = visit.selected ? cache.readerCheck(for: id, active: true) : nil
            return VStack {
                Text(visit.selected ? "Selected session" : "Changing selection")
                reader
            }
        }
    }

    // spec[verify session.summary.older-daemon] spec[verify summary.pending.original]
    // spec[verify session.timeline.chapter-reader]
    func testLegacyBatchSupportLeavesVerifiedDetailButNoOriginal() throws {
        for version in ["0.7.33", "0.7.34"] { try checkLocalDetail(version: version) }
    }

    private func checkLocalDetail(version: String) throws {
        let host = DaemonFeatures(version: version, features: ["history-chapters-v1", "history-session-summaries-v1"], host: "studio")
        let row = task("book")
        let request = try XCTUnwrap(SessionChapterRequest(task: row, features: host, local: true))
        var time = ContinuousClock.now
        let cache = SessionSummaryCache(read: { _ in XCTFail("Unexpected compact read"); return Data() },
                                        wait: { _ in }, now: { time })
        let surface = UUID()
        cache.setVisible([row.hostIdentity], in: surface)
        cache.update(local: true, features: host, tasks: [row])
        XCTAssertNil(cache.refresh)
        var attempts = 0
        let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: nil,
                                        fallbackTitle: TaskPresentation.title(row)) { query in
            attempts += 1
            if attempts == 2 { throw URLError(.timedOut) }
            if attempts == 3 { return nil }
            XCTAssertEqual(attempts, 1, "A clock tick from another selection started a fresh read")
            let page: [String: Any] = [
                "host_id": "studio", "task_id": "book", "state": "ready", "source": "supplied_digests",
                "trail_session_id": "codex:22635b11502532f4bbc60355",
                "chapters": [["first_turn": 1, "last_turn": 1, "title": "Release readiness", "summary": "Read the release notes."]],
                "latest_turn": ["turn": 1, "exchange_id": "e1", "summary": "Verified the release."],
                "pending_from": 2, "pending_turn": ["turn": 2, "exchange_id": "e2", "request": "Private request", "response": ""]
            ]
            return try query.read(JSONSerialization.data(withJSONObject: page))
        }
        let visit = Visit()
        try inspect(Reader(visit: visit, panel: panel, cache: cache, id: row.hostIdentity)) { view in
            _ = try SnapshotRenderer.element(in: view, text: "Verified the release.")
            XCTAssertNoThrow(try SnapshotRenderer.element(in: view, text: "Release readiness · Turn 1"), "Vapor \(version)")
            XCTAssertNil(cache.chapterTitle(row))
            XCTAssertNil(cache.summary(row))
            try SnapshotRenderer.rejectChapterText(["Private request"], in: view)
            time += .seconds(19)
            cache.recheckIfDue { true }
            time += .seconds(1)
            cache.recheckIfDue { false }
            XCTAssertEqual(cache.readerCheck(for: row.hostIdentity, active: true).revision, 0)
            XCTAssertFalse(cache.readerCheck(for: row.hostIdentity, active: false).eligible)
            cache.recheckIfDue { true }
            _ = try SnapshotRenderer.element(in: view, text: "Couldn’t load chapter history.")
            let withdrawn = ["Release readiness", "Verified the release.", "Private request"]
            try SnapshotRenderer.rejectChapterText(withdrawn, in: view)
            time += .seconds(20)
            cache.recheckIfDue { true }
            _ = try SnapshotRenderer.element(in: view, text: "Chapter history is unavailable for this session.")
            try SnapshotRenderer.rejectChapterText(withdrawn, in: view)
            XCTAssertNil(cache.chapterTitle(row))
            XCTAssertEqual(attempts, 3)
            // The panel can lag keyboard navigation. A return to the same
            // row must not replay a clock tick from a different selection.
            visit.selected = false
            _ = try SnapshotRenderer.element(in: view, text: "Changing selection")
            time += .seconds(20)
            cache.recheckIfDue { true }
            visit.selected = true
            _ = try SnapshotRenderer.element(in: view, text: "Selected session")
            _ = try SnapshotRenderer.element(in: view, text: "Chapter history is unavailable for this session.")
            XCTAssertEqual(attempts, 3)
        }
        cache.setVisible(["other"], in: surface)
        cache.update(local: true, features: host, tasks: [row])
        XCTAssertFalse(cache.readerCheck(for: row.hostIdentity, active: true).eligible)
        cache.setVisible([row.hostIdentity], in: surface)
        cache.update(local: false, features: host, tasks: [row])
        XCTAssertFalse(cache.readerCheck(for: row.hostIdentity, active: true).eligible)
    }

    // spec[verify session.timeline.chapter-reader] spec[verify session.summary.generated+2]
    func testForegroundReaderRecoversAfterTimeoutWithoutPollingAHealthyDigest() throws {
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v2"], host: "studio")
        let row = task("book")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [row], features: host, local: true))
        let compact = try XCTUnwrap(batch.read(data(batch)).first)
        let request = try XCTUnwrap(SessionChapterRequest(task: row, features: host, local: true))
        var time = ContinuousClock.now
        let cache = SessionSummaryCache(read: { request in try self.data(request) }, wait: { _ in }, now: { time })
        cache.setVisible([row.hostIdentity], in: UUID())
        cache.update(local: true, features: host, tasks: [row])
        var attempts = 0
        let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: compact) { query in
            attempts += 1
            if attempts == 1 { throw URLError(.timedOut) }
            let page: [String: Any] = [
                "host_id": "studio", "task_id": "book", "state": "ready", "source": "supplied_digests",
                "trail_session_id": "codex:22635b11502532f4bbc60355",
                "chapters": [["first_turn": 1, "last_turn": 3, "title": "Check build book", "summary": "Tested the packages."]],
                "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": "The packages passed."]
            ]
            return try query.read(JSONSerialization.data(withJSONObject: page))
        }
        try inspect(Reader(visit: Visit(), panel: panel, cache: cache, id: row.hostIdentity)) { view in
            _ = try SnapshotRenderer.element(in: view, text: "Couldn’t load chapter history.")
            time += .seconds(20)
            cache.recheckIfDue { false }
            _ = try SnapshotRenderer.element(in: view, text: "Couldn’t load chapter history.")
            XCTAssertEqual(attempts, 1)
            cache.recheckIfDue { true }
            _ = try SnapshotRenderer.element(in: view, id: "vapor.chapter.1", enabled: true)
            time += .seconds(20)
            cache.recheckIfDue { true }
            try SnapshotRenderer.rejectChapterText(["Couldn’t load chapter history.", "Reload chapter history", "Retry chapter history"], in: view)
            XCTAssertEqual(attempts, 2)
        }
    }

    // spec[verify session.timeline.chapter-reader] spec[verify session.summary.generated+2]
    func testAChangeToOnlyAnEarlierCollapsedChapterWithdrawsItsVisibleSummary() throws {
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v2"], host: "studio")
        let row = task("book")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [row], features: host, local: true))
        let compact = try XCTUnwrap(batch.read(data(batch, first: 3)).first)
        let request = try XCTUnwrap(SessionChapterRequest(task: row, features: host, local: true))
        var time = ContinuousClock.now
        let cache = SessionSummaryCache(read: { request in try self.data(request, first: 3) }, wait: { _ in }, now: { time })
        cache.setVisible([row.hostIdentity], in: UUID())
        cache.update(local: true, features: host, tasks: [row])
        var attempts = 0
        let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: compact) { query in
            attempts += 1
            XCTAssertNil(query.expand)
            let page: [String: Any] = [
                "host_id": "studio", "task_id": "book", "state": "ready", "source": "supplied_digests",
                "trail_session_id": "codex:22635b11502532f4bbc60355",
                "chapters": [
                    ["first_turn": 1, "last_turn": 2, "title": attempts == 1 ? "First draft" : "Updated",
                     "summary": attempts == 1 ? "Original passage." : "Revised passage."],
                    ["first_turn": 3, "last_turn": 3, "title": "Check build book", "summary": "Tested the packages."]
                ],
                "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": "The packages passed."]
            ]
            return try query.read(JSONSerialization.data(withJSONObject: page))
        }
        try inspect(Reader(visit: Visit(), panel: panel, cache: cache, id: row.hostIdentity), width: 560) { view in
            let earlier = try SnapshotRenderer.element(in: view, id: "vapor.chapter.previous", enabled: true)
            try SnapshotRenderer.rejectChapterText(["Original passage.", "First draft"], in: view)
            XCTAssertEqual(earlier.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: view, text: "Original passage.")
            time += .seconds(20)
            cache.recheckIfDue { true }
            _ = try SnapshotRenderer.element(in: view, text: "Revised passage.")
            _ = try SnapshotRenderer.element(in: view, text: "The packages passed.")
            try SnapshotRenderer.rejectChapterText(["Original passage.", "First draft"], in: view)
            XCTAssertEqual(attempts, 2)
        }
    }

    // spec[verify session.timeline.from-trail]
    func testMissionReloadKeepsTheFirstVerifiedReceipt() throws {
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "studio")
        let wrapper = "mission-" + String(repeating: "a", count: 32)
        var mission = task("book", session: wrapper)
        mission.facets.removeValue(forKey: "vapor.native_session")
        let request = try XCTUnwrap(SessionChapterRequest(task: mission, features: host, local: true))
        var attempt = 0
        let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: nil) { query in
            attempt += 1
            let page: [String: Any] = [
                "host_id": "studio", "task_id": "book", "session_id": wrapper, "state": "ready", "source": "indexed_activity",
                "trail_session_id": attempt == 1 ? "codex:22635b11502532f4bbc60355" : "codex:be091036101ef54cb90cfb22",
                "chapters": [["first_turn": 1, "last_turn": 1, "summary": "1 finished turn"]],
                "latest_turn": ["turn": 1, "exchange_id": "end", "summary": attempt == 1 ? "Completed." : "Interrupted."]
            ]
            return try query.read(JSONSerialization.data(withJSONObject: page))
        }
        var time = ContinuousClock.now
        let cache = SessionSummaryCache(read: { _ in XCTFail("Unexpected compact read"); return Data() },
                                        wait: { _ in }, now: { time })
        cache.setVisible([mission.hostIdentity], in: UUID())
        cache.update(local: true, features: host, tasks: [mission])
        try inspect(Reader(visit: Visit(), panel: panel, cache: cache, id: mission.hostIdentity)) { host in
            _ = try SnapshotRenderer.element(in: host, text: "Completed.")
            try SnapshotRenderer.rejectChapterText(["Reload chapter history", "Retry chapter history"], in: host)
            time += .seconds(20)
            cache.recheckIfDue { true }
            _ = try SnapshotRenderer.element(in: host, text: "Couldn’t load chapter history.")
            try SnapshotRenderer.rejectChapterText(["Completed.", "Interrupted."], in: host)
        }
    }

    func testOnlyRecordedTurnSentencesBecomeActivityCounts() throws {
        func parsed(_ text: String, source: SessionChapters.Source = .activity) throws -> RecordedSessionActivity? {
            let row: [String: Any] = ["turn": 2, "exchange_id": "last", "summary": text]
            let data = try JSONSerialization.data(withJSONObject: row)
            let turn = try JSONDecoder().decode(SessionChapters.Turn.self, from: data)
            return RecordedSessionActivity(turn, source: source)
        }
        let empty = "Completed. Recorded 0 usage records and 0 tool actions."
        let completed = try XCTUnwrap(parsed(empty))
        XCTAssertEqual(completed.title, "Turn 2 completed")
        XCTAssertNil(completed.counts)
        let failed = try XCTUnwrap(parsed("Failed. Recorded 0 usage records and 1 tool action."))
        XCTAssertEqual(failed.title, "Turn 2 failed")
        XCTAssertEqual(failed.counts, "1 tool action")
        let stopped = try XCTUnwrap(parsed("Interrupted. Recorded 2 usage records and 0 tool actions."))
        XCTAssertEqual(stopped.title, "Turn 2 interrupted")
        XCTAssertEqual(stopped.counts, "2 usage records")
        XCTAssertNil(try parsed(empty, source: .summaries))
        for other in [empty + " Keep this sentence.", "Completed.", "Interrupted.", "No output.",
                      "Failed. Recorded 1 usage record and 1 tool actions.",
                      "Started. Recorded 1 usage record and 2 tool actions.",
                      "Failed. Recorded -1 usage record and 0 tool actions."] {
            XCTAssertNil(try parsed(other))
        }
    }

    func testRecordedTurnsExpandWithoutEmptyCountsOrDuplicateLabels() throws {
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "studio")
        let request = try XCTUnwrap(SessionChapterRequest(task: task("book"), features: features, local: true))
        let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: nil, fallbackTitle: nil) { query in
            let counts = "0 usage records and 0 tool actions."
            let first: [String: Any] = ["turn": 1, "exchange_id": "first", "summary": "Failed. Recorded " + counts]
            let last: [String: Any] = ["turn": 2, "exchange_id": "last", "summary": "Interrupted. Recorded " + counts]
            var chapter: [String: Any] = ["first_turn": 1, "last_turn": 2,
                "summary": "2 finished turns with 0 usage records and 0 tool actions recorded."]
            var page: [String: Any] = ["state": "ready", "host_id": "studio", "task_id": "book",
                "trail_session_id": "codex:22635b11502532f4bbc60355", "source": "indexed_activity"]
            if query.expand == 1 {
                chapter["turns"] = [first, last]
            } else {
                page["latest_turn"] = last
            }
            page["chapters"] = [chapter]
            return try query.read(JSONSerialization.data(withJSONObject: page))
        }
        try inspect(panel) { host in
            _ = try SnapshotRenderer.element(in: host, text: "Turn 2 interrupted")
            let button = try SnapshotRenderer.element(in: host, text: "Turns 1–2", enabled: true)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: host, text: "Turn 1 failed")
            _ = try SnapshotRenderer.element(in: host, text: "Turn 2 interrupted")
            try SnapshotRenderer.rejectChapterText(["0 usage", "0 tool", "Latest activity", "Recorded activity",
                                                    "Current chapter"], in: host)
        }
    }

    // spec[verify session.timeline.chapter-reader] spec[verify summary.final.fallback]
    func testHistoryKeepsTheLastSummarizedTurnWhenANewerReplyArrives() throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden test") }
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-summaries-v2",
            "history-reply-excerpt-v1"], host: "studio")
        let selected = task("proof", session: "pane")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [selected], features: features, local: true))
        let trail = try XCTUnwrap(batch.tasks.first?.trailID)
        let request = try XCTUnwrap(SessionChapterRequest(task: selected, features: features, local: true))
        for last in [1, 3] {
            let turns: [[String: Any]] = (1...last).map { number in
                ["turn": number, "exchange_id": "e\(number)", "summary": "Checked page \(number)."]
            }
            let chapter: [String: Any] = ["first_turn": 1, "last_turn": last, "summary": "Reviewed the layout."]
            let scope: [String: Any] = ["task_id": selected.id, "session_id": "pane", "trail_session_id": trail,
                                       "source": "supplied_digests", "pending_from": last + 1]
            var row = scope
            row["chapter"] = chapter
            row["latest_turn"] = turns.last
            row["reply_excerpt"] = ["turn": 5, "exchange_id": "e5", "summary": "Uploaded the proof."]
            let data = try JSONSerialization.data(withJSONObject: ["host_id": batch.hostID, "sessions": [row]])
            let summary = try XCTUnwrap(batch.read(data).first)
            let idle = task("proof", session: "pane", headline: summary.latest.summary, state: .idle)
            XCTAssertTrue(SessionDetailView.repeatsResult(idle.headline, for: idle, alongside: summary))
            var reads = [Int?]()
            let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: summary) { query in
                reads.append(query.expand)
                var page = scope
                page["state"] = "ready"
                page["host_id"] = batch.hostID
                var current = chapter
                if query.expand == 1 { current["turns"] = turns } else { page["latest_turn"] = turns.last }
                page["chapters"] = [current]
                return try query.read(JSONSerialization.data(withJSONObject: page))
            }
            let gap = "No summary yet for turn \(last + 1)."
            try inspect(panel, width: 440) { host in
                // The compact row can already show the gap before the page arrives.
                _ = try SnapshotRenderer.element(in: host, id: "vapor.chapter.gap", text: gap)
                let current = SnapshotRenderer.chapterText(in: host)
                XCTAssertEqual(current.filter { $0 == gap }.count, 1)
                XCTAssertEqual(current.filter { $0 == "Checked page \(last)." }.count, 1)
                XCTAssertEqual(current.filter { $0 == "Uploaded the proof." }.count, 1)
                XCTAssertEqual(current.filter { $0.contains("Summary") }.count, 1)
                let digest = try SnapshotRenderer.element(in: host, text: "Turn \(last)")
                let reply = try SnapshotRenderer.element(in: host, text: "Latest reply")
                XCTAssertGreaterThan(try XCTUnwrap(digest.accessibilityFrame?()).minY,
                                     try XCTUnwrap(reply.accessibilityFrame?()).maxY)
                if last > 1 {
                    let open = try SnapshotRenderer.element(in: host, id: "vapor.chapter.1", enabled: true)
                    XCTAssertEqual(open.accessibilityPerformPress?(), true)
                    _ = try SnapshotRenderer.element(in: host, text: "Checked page 1.")
                }
                let visible = SnapshotRenderer.chapterText(in: host)
                for number in 1...last {
                    XCTAssertEqual(visible.filter { $0 == "Checked page \(number)." }.count, 1)
                }
                XCTAssertEqual(visible.filter { $0 == "Uploaded the proof." }.count, 1)
                XCTAssertEqual(reads, last == 1 ? [nil] : [nil, 1])
            }
            // Older hosts may serve the batch without a chapter endpoint.
            let compact = CurrentChapterText(display: SessionChapterDisplay(summary: summary),
                                             reply: LastReply(summary, request: nil))
            try inspect(compact) { host in
                _ = try SnapshotRenderer.element(in: host, text: "Checked page \(last).")
                _ = try SnapshotRenderer.element(in: host, text: "Uploaded the proof.")
                _ = try SnapshotRenderer.element(in: host, text: gap)
                XCTAssertEqual(SnapshotRenderer.chapterText(in: host).filter { $0 == gap }.count, 1)
            }
        }
        // A reply on an activity-only page belongs to the same exchange.
        let indexed = try XCTUnwrap(batch.read(data(batch, replies: batch.replyIDs)).first)
        let compact = CurrentChapterText(display: SessionChapterDisplay(summary: indexed), request: request,
                                         reply: LastReply(indexed, request: request))
        try inspect(compact) { host in
            _ = try SnapshotRenderer.element(in: host, text: "The package passed.")
            try SnapshotRenderer.rejectChapterText(["Completed.", "Turn 3"], in: host)
        }
    }

    // spec[verify session.timeline.chapter-reader] spec[verify session.summary.generated+2]
    func testOneGeneratedTurnKeepsItsChapterAndLongerActivityExpands() throws {
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "studio")
        let request = try XCTUnwrap(SessionChapterRequest(task: task("book"), features: host, local: true))
        for activity in [false, true] {
            let title = activity ? "2 finished turns" : "Reviewed the release notes."
            let latest = activity ? "Interrupted." : "Found a missing example."
            let panel = SessionChapterPanel(request: request, updatedAt: 1, summary: nil, fallbackTitle: "Check the build") { query in
                let turn: [String: Any] = ["turn": activity ? 2 : 1, "exchange_id": "end", "summary": latest]
                var chapter: [String: Any] = ["first_turn": 1, "last_turn": activity ? 2 : 1, "summary": title]
                chapter["title"] = activity ? "Activity only" : "Check the build"
                var page: [String: Any] = ["state": "ready", "host_id": "studio", "task_id": "book",
                    "trail_session_id": "codex:22635b11502532f4bbc60355", "source": activity ? "indexed_activity" : "supplied_digests"]
                if query.expand == 1 {
                    chapter["turns"] = [["turn": 1, "exchange_id": "first", "summary": "Completed."], turn]
                } else {
                    page["latest_turn"] = turn
                }
                page["chapters"] = [chapter]
                return try query.read(JSONSerialization.data(withJSONObject: page))
            }
            try inspect(panel) { host in
                _ = try SnapshotRenderer.element(in: host, text: title)
                _ = try SnapshotRenderer.element(in: host, text: latest)
                if activity {
                    let button = try SnapshotRenderer.element(in: host, text: "Turns 1–2", enabled: true)
                    XCTAssertEqual(button.accessibilityPerformPress?(), true)
                    _ = try SnapshotRenderer.element(in: host, text: "Completed.")
                    _ = try SnapshotRenderer.element(in: host, text: latest)
                } else {
                    _ = try SnapshotRenderer.element(in: host, text: "Current chapter · Turn 1")
                }
            }
        }
    }
    #endif

    #if DEBUG
    // spec[verify session.timeline.composer]
    func testSelectedDetailKeepsReplyWithItsTurnUntilTheHostDisconnects() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoSessionNetwork.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let inputs = SessionInputs { arguments, body, _ in
            guard arguments == ["sessions", "input", "read", "--stdin"] else {
                XCTFail("A stale or unsent draft must never reach the host.")
                throw CancellationError()
            }
            let target: [String: Any] = [
                "subject": try JSONSerialization.jsonObject(with: body),
                "instance": String(repeating: "a", count: 32),
                "generation": String(repeating: "b", count: 32)
            ]
            return try JSONSerialization.data(withJSONObject: ["target": target, "idle": true, "prompt_revision": 1])
        }
        let store = PoolStore(session: session,
            environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1",
                          "VAPOR_MAC_LOG_PATH": dir.appendingPathComponent("log").path,
                          "VAPOR_MAC_STATE_PATH": dir.appendingPathComponent("state").path],
            loadCloudToken: { nil }, connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
            sessionInputs: inputs, summaryRead: { try self.data($0) })
        let row = TaskRecord(id: "book", prompt: "Check both packages", title: "Test the release", provider: .codex,
            cwd: "/example", project: "demo", rexSession: "shell", sessionId: "wrap", pid: 41,
            state: .idle, headline: "Finished the run.", createdAtSecs: store.nowSecs - 120,
            updatedAtSecs: store.nowSecs - 60, hostId: "studio",
            facets: self.task("book").facets)
        store.isMainWindowOpen = true
        defer { store.isMainWindowOpen = false }
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [HostSummary(hostId: "studio", name: "Studio", online: true,
                                        lastSeenSecs: 2, projectCount: 1, activeTasks: 1)]
        store.state.tasks = [row]
        store.sessionsLoaded = true
        store.daemonFeatures = .init(version: "fixture", features: [
            SessionApprovalMount.feature, SessionInput.feature, "history-session-summaries-v2"
        ], host: "studio")
        let model = MainWindowModel(defaults: nil)
        model.select(row.hostIdentity, store: store)
        let detail = SessionDetailView(task: row, store: store, model: model)
        let editor = inputs.editor(try XCTUnwrap(detail.inputMount))
        let draft = "Check the signatures too"
        editor.draft = draft
        let surface = UUID()
        store.summaries.setVisible([row.hostIdentity], in: surface)
        defer { store.summaries.setVisible([], in: surface) }
        store.summaries.update(store: store, force: true)
        await store.summaries.refresh?.value
        XCTAssertTrue(store.canReadLocalChapters)
        XCTAssertNotNil(store.summaries.summary(row))
        let view = detail.background(VaporTheme.panelBg).preferredColorScheme(.dark)
            .environment(\.scenePhase, .inactive)
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        let out = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) } ?? dir
        func field(in host: NSView) -> VaporComposerTextView? {
            SnapshotRenderer.visibleReply(in: host, placeholder: "Reply to this session")
        }
        @discardableResult
        func checkConnected(_ host: NSView) throws -> AnyObject {
            XCTAssertFalse(host.window?.isVisible ?? true)
            let send = try SnapshotRenderer.element(in: host, id: "vapor.session.input.send", text: "Reply", enabled: true)
            XCTAssertTrue(editor.canSubmit)
            _ = try SnapshotRenderer.element(in: host, text: "Latest turn 3")
            try SnapshotRenderer.rejectChapterText(["Disconnected"], in: host)
            let matches = SnapshotRenderer.chapterText(in: host).filter { $0.contains("The packages passed.") }
            XCTAssertEqual(matches.count, 1)
            let input = try XCTUnwrap(field(in: host))
            XCTAssertEqual(input.string, draft)
            let box = input.convert(input.bounds, to: host)
            XCTAssertTrue(host.bounds.contains(box))
            XCTAssertTrue(host.isFlipped ? box.midY > host.bounds.midY : box.midY < host.bounds.midY)
            return send
        }
        // Keep the same compact window alive while the batch read resumes on
        // the main actor. A synchronous render callback cannot await that task.
        var compact: NSWindow?
        try SnapshotRenderer.renderPNG(view: view, to: out.appendingPathComponent("connected-wide.png"),
                                       size: CGSize(width: 560, height: 480)) { host in
            try checkConnected(host)
        }
        try SnapshotRenderer.renderPNG(view: view, to: out.appendingPathComponent("connected-withdrawn.png"),
                                       size: CGSize(width: 320, height: 480)) { host in
            let send = try checkConnected(host)
            compact = host.window
            try SnapshotRenderer.writePNG(host, to: out.appendingPathComponent("connected-compact.png"),
                                          size: host.bounds.size)
            store.state.connection = .disconnected
            XCTAssertNil(detail.inputMount)
            _ = send.accessibilityPerformPress?()
            _ = try SnapshotRenderer.element(in: host, text: "Disconnected")
            XCTAssertNil(field(in: host))
            try SnapshotRenderer.rejectChapterText(["Ready", "The packages passed.", "Tested the packages.", draft], in: host)
            XCTAssertNil(store.summaries.summary(row))
            XCTAssertEqual(editor.draft, draft)
        }
        let window = try XCTUnwrap(compact)
        defer { window.contentView = nil }
        let host = try XCTUnwrap(window.contentView)
        store.state.connection = .connected(hasInitialSnapshot: true)
        XCTAssertTrue(inputs.editor(try XCTUnwrap(detail.inputMount)) === editor)
        let read = try XCTUnwrap(store.summaries.refresh)
        await read.value
        XCTAssertNotNil(store.summaries.summary(row))
        try checkConnected(host)
        try SnapshotRenderer.writePNG(host, to: out.appendingPathComponent("connected-restored.png"),
                                      size: host.bounds.size)
    }
    #endif

    // spec[verify summary.reader.recovery] spec[verify session.grid.private]
    func testOnlyTheVisibleReaderKeepsItsChaptersWithoutATitleOrGridCard() async throws {
        let row = task("reader", session: "one")
        let other = task("other", session: "two")
        let viewport = UUID(), grid = UUID()
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1", SessionSummaryRequest.boundFeature],
                                  host: "studio")
        var calls: [[String]] = []
        let cache = SessionSummaryCache(read: { request in
            calls.append(request.tasks.map(\.taskID))
            return try self.data(request)
        }, wait: { _ in })
        let clip = CGRect(x: 0, y: 0, width: 320, height: 440)
        let frames = [row.hostIdentity: CGRect.zero, other.hostIdentity: clip]
        let cards = SessionFrames.visible(frames, reader: nil, in: clip)
        XCTAssertEqual(cards, [other.hostIdentity])
        cache.setVisible(cards, in: grid)
        func show(_ reader: TaskRecord, in area: CGRect) {
            let visible = SessionFrames.visible([:], reader: reader.hostIdentity, in: area)
            cache.setVisible(visible, in: viewport, reading: true)
            cache.update(local: true, features: host, tasks: [other, row])
        }
        show(row, in: clip)
        await cache.refresh?.value
        XCTAssertEqual(calls, [[row.id], [other.id]])
        XCTAssertEqual(cache.summary(row)?.latest.summary, "The packages passed.")
        XCTAssertTrue(cache.readerCheck(for: row.hostIdentity, active: true).eligible)
        cache.setVisible([], in: grid)
        show(row, in: clip)
        await cache.refresh?.value
        XCTAssertNil(cache.summary(other))
        XCTAssertEqual(cache.summary(row)?.chapter.summary, "Tested the packages.")

        show(other, in: clip)
        XCTAssertNil(cache.summary(row))
        await cache.refresh?.value
        XCTAssertEqual(cache.chapterTitle(other), "Check build other")
        show(other, in: .zero)
        XCTAssertNil(cache.summary(other))
        XCTAssertFalse(cache.readerCheck(for: other.hostIdentity, active: true).eligible)
        XCTAssertNil(cache.refresh)
    }

    // spec[verify markdown.source.utf8] spec[verify summary.reader.recovery]
    func testReaderPublishesEachByteCorrectionToTheTitleAndPendingTurn() throws {
        let row = task("book", session: "one")
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: [row])
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [row], features: features, local: true))
        let original = String(decoding: try data(batch, pending: true, preview: true), as: UTF8.self)
        let composed = "Caf\u{e9}", decomposed = "Cafe\u{301}"
        XCTAssertEqual(composed, decomposed)
        let fields: [(String, (SessionSummary) -> String?)] = [
            ("Check build book", { $0.chapter.title }),
            ("e4", { $0.pendingTurn?.exchangeID }),
            ("Check signatures", { $0.pendingTurn?.request }),
            ("One package", { $0.pendingTurn?.response })
        ]
        let cache = store.summaries
        for (field, read) in fields {
            func replace(with text: String) throws {
                let reply = original.replacingOccurrences(of: "\"" + field + "\"", with: "\"" + text + "\"")
                cache.installFixture(try batch.read(Data(reply.utf8)), store: store)
                let summary = try XCTUnwrap(cache.summary(row))
                XCTAssertTrue(SessionIdentity.same(read(summary), text), field)
            }
            try replace(with: composed)
            let revision = cache.titleRevision
            try replace(with: decomposed)
            if field == "Check build book" {
                XCTAssertTrue(SessionIdentity.same(cache.chapterTitle(row), decomposed))
                XCTAssertNotEqual(cache.titleRevision, revision)
            } else {
                XCTAssertEqual(cache.titleRevision, revision)
            }
        }
    }

    func testVisibleConversationCanLeadWithoutPullingTheScrollingGridForward() async throws {
        let start = ContinuousClock.now
        var now = start
        let grid = UUID(), header = UUID()
        let selected = task("reader", session: "one")
        let neighbor = task("other", session: "two")
        var calls: [[String]] = []
        var issued: [Duration] = []
        let cache = SessionSummaryCache(read: { request in
            calls.append(request.tasks.map(\.taskID))
            issued.append(start.duration(to: now))
            return try self.data(request)
        }, wait: { delay in now = now.advanced(by: delay) }, now: { now })
        let host = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature,
                                                          SessionSummaryRequest.replyFeature], host: "studio")
        let tasks = [neighbor, selected]
        cache.setVisible(["reader", "other"], in: grid)
        cache.setVisible(["reader"], in: header, reading: true)
        cache.update(local: true, features: host, tasks: tasks)
        await cache.refresh?.value
        XCTAssertEqual(calls, [["reader"], ["other"]])
        XCTAssertEqual(issued, [.zero, .milliseconds(140)])
        XCTAssertNotNil(cache.summary(selected))
        XCTAssertNotNil(cache.summary(neighbor))

        // Reordering the grid cannot start another conversation read.
        cache.update(local: true, features: host, tasks: [selected, neighbor])
        await cache.refresh?.value
        XCTAssertEqual(calls.count, 2)
        cache.setVisible([], in: grid)
        cache.update(local: true, features: host, tasks: tasks, force: true)
        await cache.refresh?.value
        XCTAssertEqual(issued.last, .milliseconds(140))
        XCTAssertNil(cache.summary(neighbor))

        // Force does not bypass the shared maximum rate. A closed panel
        // reverts to the ordinary single group, even with only one cell.
        cache.update(local: true, features: host, tasks: tasks, force: true)
        await cache.refresh?.value
        XCTAssertEqual(issued, [.zero, .milliseconds(140), .milliseconds(140), .milliseconds(280)])
        cache.setVisible([], in: header)
        cache.setVisible(["reader", "other"], in: grid)
        cache.update(local: true, features: host, tasks: tasks, force: true)
        await cache.refresh?.value
        XCTAssertEqual(calls.last, ["other", "reader"])
        XCTAssertEqual(issued.last, .milliseconds(420))
    }

    // spec[verify summary.reader.recovery] spec[verify summary.pending.original]
    func testAStalledGridCannotDelayTheNextSelectedSessionCheck() async throws {
        let selected = task("reader", session: "selected")
        let grid = (0..<33).map { task("grid-\($0)", session: "neighbor-\($0)") }
        let host = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature,
                                                          SessionSummaryRequest.replyFeature], host: "studio")
        for first in ["pending", "missing", "timeout", "revoked"] {
            let start = ContinuousClock.now
            var now = start
            let started = AsyncStream<Void>.makeStream()
            let checked = AsyncStream<Void>.makeStream()
            // A broken schedule must fail instead of leaving either reader waiting.
            let limit = Task {
                try await Task.sleep(for: .seconds(4))
                started.continuation.finish()
                checked.continuation.finish()
            }
            defer { limit.cancel() }
            weak var visible: SessionSummaryCache?
            var times: [Duration] = []
            var batches: [[String]] = []
            let cache = SessionSummaryCache(read: { request in
                let ids = request.tasks.map(\.taskID)
                if ids == [selected.id] {
                    times.append(start.duration(to: now))
                    if times.count == 1 {
                        if first == "timeout" { throw URLError(.timedOut) }
                        if first == "missing" { return try self.data(request, omitting: [selected.id]) }
                        return try self.data(request, pending: true, preview: true)
                    }
                    if first == "revoked" { visible?.update(local: false, features: nil, tasks: []) }
                    return try self.data(request, latest: 4)
                }
                batches.append(ids)
                if batches.count == 1 {
                    now = start.advanced(by: .seconds(2))
                    withObservationTracking {
                        _ = visible?.summary(selected)
                    } onChange: {
                        checked.continuation.finish()
                    }
                    started.continuation.finish()
                    visible?.recheckIfDue { false }
                    visible?.recheckIfDue { true }
                    visible?.recheckIfDue { true }
                    for await _ in checked.stream {}
                    XCTAssertEqual(times, [.zero, .seconds(2)], first)
                    XCTAssertEqual(visible?.summary(selected)?.latest.turn, first == "revoked" ? nil : 4, first)
                    now = start.advanced(by: .seconds(7))
                }
                return try self.data(request)
            }, wait: { delay in
                if delay == .seconds(2) { for await _ in started.stream {} }
            }, now: { now })
            visible = cache
            cache.setVisible([selected.hostIdentity], in: UUID(), reading: true)
            cache.setVisible(Set(grid.map(\.hostIdentity)), in: UUID())
            cache.update(local: true, features: host, tasks: grid + [selected])
            let initial = cache.refresh
            await initial?.value
            await cache.refresh?.value
            XCTAssertEqual(times, [.zero, .seconds(2)], first)
            if first == "revoked" {
                XCTAssertTrue(initial?.isCancelled == true)
                XCTAssertNil(cache.refresh)
                XCTAssertNil(cache.summary(selected))
                XCTAssertNil(cache.summary(grid[0]))
                XCTAssertEqual(batches.map(\.count), [32])
                continue
            }
            XCTAssertEqual(batches.map(\.count), [32, 1])
            XCTAssertEqual(batches.flatMap { $0 }, grid.map(\.id))
            XCTAssertEqual(cache.summary(selected)?.latest.turn, 4)
            XCTAssertNil(cache.summary(selected)?.pendingTurn)
            XCTAssertEqual(cache.summary(grid[32])?.latest.turn, 3)
        }
    }

    // spec[verify summary.reader.recovery] spec[verify summary.final.fallback]
    func testOpeningAGridSessionChecksOnceForALateSummary() async {
        let selected = task("reader", session: "one", state: .idle)
        let neighbor = task("quiet", session: "two", state: .idle)
        for initial in ["missing", "activity", "reply", "behind", "current", "still missing"] {
            let start = ContinuousClock.now
            var now = start
            var reads: [[String]] = []
            let cache = SessionSummaryCache(read: { request in
                reads.append(request.tasks.map(\.taskID))
                if initial == "still missing" || (now == start && initial == "missing") {
                    return try self.data(request, omitting: [selected.id])
                }
                if now > start { return try self.data(request, latest: 4) }
                return try self.data(request, pending: initial == "behind", indexed: initial == "activity",
                                     replies: initial == "reply" ? [selected.id] : [], following: [selected.id])
            }, wait: { _ in }, now: { now })
            cache.setVisible([selected.hostIdentity, neighbor.hostIdentity], in: UUID())
            cache.update(local: true, features: localReplies, tasks: [selected, neighbor])
            await cache.refresh?.value
            cache.setVisible([selected.hostIdentity], in: UUID(), reading: true)
            cache.update(local: true, features: localReplies, tasks: [selected, neighbor])
            await cache.refresh?.value
            XCTAssertEqual(reads.prefix(2).map { $0 }, [["reader", "quiet"], ["reader"]], initial)
            if initial == "reply" { XCTAssertEqual(cache.summary(selected)?.replyExcerpt, "The package passed.") }
            if initial == "behind" { XCTAssertEqual(cache.summary(selected)?.pendingFrom, 4) }
            reads.removeAll()
            now += .seconds(2)
            cache.recheckIfDue { false }
            await cache.refresh?.value
            XCTAssertTrue(reads.isEmpty, initial)
            for _ in 0..<2 {
                cache.recheckIfDue { true }
                await cache.refresh?.value
                XCTAssertEqual(reads, initial == "current" ? [] : [["reader"]], initial)
                now += .seconds(2)
            }
            XCTAssertEqual(cache.summary(selected)?.latest.turn,
                           initial == "still missing" ? nil : initial == "current" ? 3 : 4, initial)
            XCTAssertEqual(cache.summary(neighbor)?.latest.turn, 3, initial)
        }
    }

    // spec[verify summary.reader.recovery] spec[verify summary.final.fallback]
    func testScrollingCannotRescheduleTheSelectedReadersNextCheck() async throws {
        let working = task("reader", session: "one")
        let idle = task("reader", session: "one", state: .idle)
        let grid = UUID()
        let neighbors = [task("first", session: "two"), task("second", session: "three")]
        for completion in [false, true] {
            let start = ContinuousClock.now
            var now = start
            var reads: [[String]] = []
            let cache = SessionSummaryCache(read: { request in
                let ids = request.tasks.map(\.taskID)
                reads.append(ids)
                if ids == ["first"], !completion { now = start.advanced(by: .seconds(18)) }
                let due = now >= start.advanced(by: .seconds(completion ? 2 : 20))
                return try self.data(request, latest: due ? 4 : 3)
            }, wait: { _ in }, now: { now })
            cache.setVisible([working.hostIdentity], in: UUID(), reading: true)
            cache.setVisible(["first"], in: grid)
            cache.update(local: true, features: localReplies, tasks: neighbors + [completion ? working : idle])
            await cache.refresh?.value
            if completion {
                cache.update(local: true, features: localReplies, tasks: neighbors + [idle])
                await cache.refresh?.value
            }
            XCTAssertEqual(cache.summary(idle)?.latest.turn, 3)
            reads.removeAll()
            now += .seconds(1)
            cache.setVisible(["second"], in: grid)
            cache.update(local: true, features: localReplies, tasks: neighbors + [idle])
            await cache.refresh?.value
            XCTAssertEqual(reads, [["second"]])
            now += .seconds(1)
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads, [["second"], ["reader"]])
            XCTAssertEqual(cache.summary(idle)?.latest.turn, 4)
            XCTAssertEqual(cache.summary(neighbors[1])?.latest.turn, 3)
        }
    }

    // spec[verify summary.final.fallback]
    func testScrollingPreservesTheSelectedCompletionWithoutBroadeningAGridRetry() async {
        let working = task("reader", session: "one")
        let idle = task("reader", session: "one", state: .idle)
        let grid = UUID()
        let neighbors = [task("first", session: "two"), task("second", session: "three"),
                         task("steady", session: "four")]
        for force in [false, true] {
            let start = ContinuousClock.now
            var now = start
            var reads: [[String]] = []
            let cache = SessionSummaryCache(read: { request in
                reads.append(request.tasks.map(\.taskID))
                return try self.data(request, latest: now == start ? 3 : 4, omitting: now == start ? ["second"] : [])
            }, wait: { _ in }, now: { now })
            cache.setVisible([working.hostIdentity], in: UUID(), reading: true)
            cache.setVisible(["first", "steady"], in: grid)
            cache.update(local: true, features: localReplies, tasks: neighbors + [working])
            await cache.refresh?.value
            reads.removeAll()
            cache.update(local: true, features: localReplies, tasks: neighbors + [idle])
            cache.setVisible(["second", "steady"], in: grid)
            cache.update(local: true, features: localReplies, tasks: neighbors + [idle], force: force)
            await cache.refresh?.value
            XCTAssertEqual(reads, [["reader"], ["second", "steady"]])
            XCTAssertNil(cache.summary(neighbors[1]))
            XCTAssertEqual(cache.summary(idle)?.latest.turn, 3)
            now += .seconds(2)
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads.dropFirst(2).map { $0 }, force ? [["second"]] : [["reader"], ["second"]])
            XCTAssertEqual(cache.summary(neighbors[1])?.latest.turn, 4)
            XCTAssertEqual(cache.summary(neighbors[2])?.latest.turn, 3)
            XCTAssertEqual(cache.summary(idle)?.latest.turn, force ? 3 : 4)
        }
    }

    // spec[verify summary.reader.recovery] spec[verify session.timeline.chapter-reader]
    func testExplicitHistoryRetryRecoversOnlyTheSelectedMissingSummary() async throws {
        let selected = task("book", session: "one")
        let neighbor = task("other", session: "two", state: .exited)
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1",
            SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        var clock = ContinuousClock.now
        var calls: [[String]] = []
        var ready = false
        let cache = SessionSummaryCache(read: { request in
            calls.append(request.tasks.map(\.taskID))
            return try self.data(request, omitting: ready ? [] : ["book"])
        }, wait: { _ in }, now: { clock })
        cache.setVisible([neighbor.hostIdentity], in: UUID())
        cache.setVisible([selected.hostIdentity], in: UUID(), reading: true)
        cache.update(local: true, features: host, tasks: [neighbor, selected])
        await cache.refresh?.value
        clock += .seconds(2)
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(calls, [["book"], ["other"], ["book"]])
        XCTAssertNil(cache.summary(selected))
        let original = try XCTUnwrap(cache.summary(neighbor))
        ready = true
        let check = cache.readerCheck(for: selected, active: true, retryWhile: { true })
        let afterPublication = await check.retry?()
        XCTAssertEqual(afterPublication, false, "Only the new summary can start the next history read")
        XCTAssertEqual(calls, [["book"], ["other"], ["book"], ["book"]])
        XCTAssertEqual(cache.summary(selected)?.latest.summary, "The packages passed.")
        XCTAssertEqual(cache.summary(neighbor), original)
        let afterUpdate = await check.retry?()
        XCTAssertEqual(afterUpdate, false, "An old button cannot load history for an updated row")
        XCTAssertEqual(calls.count, 4, "A verified row needs only the history read")
        clock += .seconds(18)
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(calls.count, 6)
        XCTAssertEqual(calls.suffix(2).map { $0 }, [["book"], ["other"]])
    }

    // spec[verify summary.reader.recovery] spec[verify session.timeline.chapter-reader]
    func testRetryCanCatchUpToVerifiedHistoryWithoutReadingTheGrid() async throws {
        let selected = task("book", session: "one", state: .idle)
        let other = task("other", session: "two", state: .idle)
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1",
            SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        var calls: [[String]] = []
        var ready = false
        let cache = SessionSummaryCache(read: { request in
            calls.append(request.tasks.map(\.taskID))
            return try self.data(request, replies: ready ? [] : ["book"])
        }, wait: { _ in })
        cache.setVisible([other.hostIdentity], in: UUID())
        cache.setVisible([selected.hostIdentity], in: UUID(), reading: true)
        cache.update(local: true, features: host, tasks: [selected, other])
        await cache.refresh?.value
        let old = try XCTUnwrap(cache.summary(selected))
        XCTAssertEqual(old.replyExcerpt, "The package passed.")
        let query = try XCTUnwrap(SessionChapterRequest(task: selected, features: host, local: true))
        let fields: [String: Any] = [
            "state": "ready", "host_id": "studio", "task_id": "book", "session_id": "one",
            "trail_session_id": try XCTUnwrap(old.selection.trailID), "source": "supplied_digests",
            "chapters": [["first_turn": 1, "last_turn": 3, "title": "Check build book", "summary": "Tested the packages."]],
            "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": "The packages passed."]
        ]
        let page = try XCTUnwrap(query.read(JSONSerialization.data(withJSONObject: fields)))
        XCTAssertNil(SessionChapterDisplay(summary: old, history: page, displayedHead: old.head, request: query).history)
        XCTAssertTrue(SessionChapterPanel.compactMayLag(old, behind: page))
        let check = cache.readerCheck(for: selected, active: true, retryWhile: { true })
        ready = true
        let continueOld = await check.retry?()
        XCTAssertEqual(continueOld, false)
        let fresh = try XCTUnwrap(cache.summary(selected))
        XCTAssertNotNil(SessionChapterDisplay(summary: fresh, history: page, displayedHead: fresh.head, request: query).history)
        let stale = await check.retry?()
        XCTAssertEqual(stale, false)
        XCTAssertEqual(calls, [["book"], ["other"], ["book"]])
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [selected], features: host, local: true))
        let later = try XCTUnwrap(batch.read(data(batch, latest: 4)).first)
        let live = try XCTUnwrap(batch.read(data(batch, pending: true, preview: true)).first)
        XCTAssertFalse(SessionChapterPanel.compactMayLag(later, behind: page))
        XCTAssertFalse(SessionChapterPanel.compactMayLag(live, behind: page))
        XCTAssertFalse(SessionChapterPanel.compactMayLag(old, behind: nil))
    }

    // spec[verify summary.reader.recovery]
    func testRetryPausesForTheSelectedAutomaticReadEvenWhenTheHeadDoesNotChange() async throws {
        @MainActor final class Observed {
            var started = false
            var finished = false
            var gridChanged = false
        }
        let observed = Observed()
        let selected = task("book", session: "one", state: .idle)
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1",
            SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        var now = ContinuousClock.now
        var reads = 0
        weak var visible: SessionSummaryCache?
        var prior: SessionSummaryCache.ReaderCheck?
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            if reads == 2 {
                let busy = withObservationTracking {
                    visible?.readerCheck(for: selected, active: true, retryWhile: { true })
                } onChange: {
                    MainActor.assumeIsolated { observed.finished = true }
                }
                XCTAssertTrue(observed.started)
                XCTAssertEqual(busy?.eligible, true)
                XCTAssertNil(busy?.retry)
                let stale = await prior?.retry?()
                XCTAssertEqual(stale, false)
                XCTAssertEqual(reads, 2)
            }
            return try self.data(request, replies: ["book"])
        }, wait: { _ in }, now: { now })
        visible = cache
        cache.setVisible([selected.hostIdentity], in: UUID(), reading: true)
        cache.update(local: true, features: features, tasks: [selected])
        await cache.refresh?.value
        let head = try XCTUnwrap(cache.summary(selected)?.head)
        prior = withObservationTracking {
            cache.readerCheck(for: selected, active: true, retryWhile: { true })
        } onChange: {
            MainActor.assumeIsolated { observed.started = true }
        }
        withObservationTracking {
            _ = cache.summary(selected)
            _ = cache.readerCheck(for: selected.hostIdentity, active: true)
        } onChange: {
            MainActor.assumeIsolated { observed.gridChanged = true }
        }
        XCTAssertNotNil(prior?.retry)
        now += .seconds(2)
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(observed.finished)
        XCTAssertFalse(observed.gridChanged)
        XCTAssertEqual(cache.summary(selected)?.head, head)
        let ready = cache.readerCheck(for: selected, active: true, retryWhile: { true })
        let confirmed = await ready.retry?()
        XCTAssertEqual(confirmed, true)
        XCTAssertEqual(reads, 3)
    }

    func testExplicitRetryRequiresTheSameVisibleRowEvenAcrossWithdrawalAndRestore() async throws {
        let row = task("book", session: "one", state: .idle)
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1",
            SessionSummaryRequest.boundFeature], host: "studio")
        var clock = ContinuousClock.now
        var reads = 0
        var active = true
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            if reads == 2 { active = false }
            return try self.data(request, wrongTrail: reads == 6, omitting: reads == 4 ? ["book"] : [])
        }, wait: { _ in }, now: { clock })
        cache.setVisible([row.hostIdentity], in: UUID(), reading: true)
        cache.update(local: true, features: host, tasks: [row])
        await cache.refresh?.value
        let original = try XCTUnwrap(cache.summary(row))
        let check = cache.readerCheck(for: row, active: true, retryWhile: { active })
        let deactivated = await check.retry?()
        XCTAssertEqual(deactivated, false)
        active = true
        let same = await check.retry?()
        XCTAssertEqual(same, true, "Only a confirmed unchanged row may continue reading the same history.")
        for _ in 0..<2 {
            clock += .seconds(20)
            cache.recheckIfDue { true }
            await cache.refresh?.value
        }
        XCTAssertEqual(cache.summary(row), original)
        let retired = await check.retry?()
        XCTAssertEqual(retired, false)
        XCTAssertEqual(reads, 5)
        let refused = await cache.readerCheck(for: row, active: true, retryWhile: { true }).retry?()
        XCTAssertEqual(refused, false)
        XCTAssertNil(cache.summary(row))
        XCTAssertNil(cache.chapterTitle(row))
        XCTAssertEqual(reads, 6)
    }


    func testExplicitHistoryRetryRejectsDetachedReboundOrRevokedReaders() async throws {
        let selected = task("book", session: "one")
        let other = task("other", session: "two")
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1",
            SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        var active = true
        var calls = 0
        var onRead: (() -> Void)?
        let cache = SessionSummaryCache(read: { request in
            calls += 1
            onRead?()
            return try self.data(request, omitting: onRead == nil ? ["book"] : [])
        }, wait: { _ in })
        let surface = UUID()
        func show(_ visible: Bool) {
            cache.setVisible(visible ? [selected.hostIdentity] : [], in: surface, reading: true)
            cache.update(local: true, features: host, tasks: [selected, other])
        }
        show(true)
        await cache.refresh?.value
        let old = cache.readerCheck(for: selected, active: true, retryWhile: { active })
        show(false)
        show(true)
        await cache.refresh?.value
        let rebound = await old.retry?()
        XCTAssertEqual(rebound, false)
        XCTAssertNil(cache.readerCheck(for: other, active: true, retryWhile: { true }).retry)
        XCTAssertNil(cache.readerCheck(for: task("book", session: "different"), active: true, retryWhile: { true }).retry)
        let check = cache.readerCheck(for: selected, active: true, retryWhile: { active })
        active = false
        let inactive = await check.retry?()
        XCTAssertEqual(inactive, false)
        XCTAssertEqual(calls, 2)
        active = true
        onRead = { active = false }
        let deactivated = await check.retry?()
        XCTAssertEqual(deactivated, false)
        XCTAssertEqual(calls, 3)
        XCTAssertNil(cache.summary(selected))
        active = true
        onRead = { show(false) }
        let detached = await check.retry?()
        XCTAssertEqual(detached, false)
        XCTAssertEqual(calls, 4)
        XCTAssertNil(cache.summary(selected))
        XCTAssertNil(cache.chapterTitle(selected))
        onRead = nil
        let legacy = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "studio")
        cache.setVisible([selected.hostIdentity], in: surface, reading: true)
        cache.update(local: true, features: legacy, tasks: [selected])
        let historyOnly = cache.readerCheck(for: selected, active: true, retryWhile: { true })
        XCTAssertEqual(historyOnly.eligible, true)
        XCTAssertNil(historyOnly.retry)
        XCTAssertEqual(calls, 4)
    }

    func testExplicitHistoryRetryAllowsHistoryOnlyForAConfirmedMiss() async throws {
        let selected = task("book", session: "one")
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1",
            SessionSummaryRequest.boundFeature], host: "studio")
        var calls = 0
        let cache = SessionSummaryCache(read: { request in
            calls += 1
            switch calls {
            case 1, 2: return try self.data(request, omitting: ["book"])
            case 3: throw URLError(.timedOut)
            case 4: return try self.data(request, wrongTrail: true)
            default: return try self.data(request)
            }
        }, wait: { _ in })
        cache.setVisible([selected.hostIdentity], in: UUID(), reading: true)
        cache.update(local: true, features: host, tasks: [selected])
        await cache.refresh?.value
        let check = cache.readerCheck(for: selected, active: true, retryWhile: { true })
        var outcomes: [Bool?] = []
        for _ in 0..<4 { outcomes.append(await check.retry?()) }
        XCTAssertEqual(outcomes, [true, false, false, false])
        XCTAssertEqual(cache.summary(selected)?.latest.summary, "The packages passed.")
        XCTAssertEqual(calls, 5)
    }

    // spec[verify summary.pending.original]
    func testExplicitHistoryRetryDoesNotReviveLateOriginals() async throws {
        let selected = task("book", session: "one")
        let host = DaemonFeatures(version: nil, features: ["history-chapters-v1",
            SessionSummaryRequest.boundFeature], host: "studio")
        var clock = ContinuousClock.now
        var calls = 0
        let cache = SessionSummaryCache(read: { request in
            calls += 1
            switch calls {
            case 1: return try self.data(request, omitting: ["book"])
            case 2:
                clock += .seconds(5)
                return try self.data(request, pending: true, preview: true)
            default: return try self.data(request, latest: 4)
            }
        }, wait: { _ in }, now: { clock })
        cache.setVisible([selected.hostIdentity], in: UUID(), reading: true)
        cache.update(local: true, features: host, tasks: [selected])
        await cache.refresh?.value
        let afterPublication = await cache.readerCheck(for: selected, active: true, retryWhile: { true }).retry?()
        XCTAssertEqual(afterPublication, false)
        XCTAssertEqual(cache.summary(selected)?.pendingFrom, 4)
        XCTAssertNil(cache.summary(selected)?.pendingTurn)
        clock += .seconds(2)
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(cache.summary(selected)?.latest.turn, 4)
    }

    func testOpenReaderSurvivesGridChurnAndKeepsTheOriginalPreviewDeadline() async throws {
        let selected = task("reader", session: "one")
        let tasks = [selected, task("first"), task("second")]
        let grid = UUID()
        let host = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature,
                                                          SessionSummaryRequest.replyFeature], host: "studio")
        var now = ContinuousClock.now
        var reads: [[String]] = []
        var replace: (() -> Void)?
        var observeFirstPaint: (() -> Void)?
        let cache = SessionSummaryCache(read: { request in
            reads.append(request.tasks.map(\.taskID))
            if reads.count == 1 {
                replace?()
                now = now.advanced(by: .seconds(5))
                return try self.data(request, pending: true, preview: true)
            }
            if reads.count == 2 { observeFirstPaint?() }
            return try self.data(request)
        }, wait: { delay in now = now.advanced(by: delay) }, now: { now })
        cache.setVisible(["reader"], in: UUID(), reading: true)
        cache.setVisible(["first"], in: grid)
        var observed = false
        observeFirstPaint = { [weak cache] in
            observed = true
            XCTAssertNotNil(cache?.summary(selected))
            XCTAssertNil(cache?.summary(selected)?.pendingTurn)
        }
        replace = { [weak cache] in
            cache?.setVisible(["second"], in: grid)
            cache?.update(local: true, features: host, tasks: tasks)
        }
        cache.update(local: true, features: host, tasks: tasks)
        let first = cache.refresh
        await first?.value
        await cache.refresh?.value
        XCTAssertTrue(observed)
        XCTAssertEqual(reads.prefix(2).map { $0 }, [["reader"], ["second"]])
        XCTAssertEqual(reads.filter { $0 == ["reader"] }.count, 2)
        XCTAssertFalse(reads.contains(["first"]))
        XCTAssertNil(cache.summary(selected)?.pendingTurn)
        XCTAssertNotNil(cache.summary(tasks[2]))
    }

    func testAnOpenReaderRetriesOneTimeoutButNeverAChangedHostResponse() async throws {
        let selected = task("reader", session: "one")
        for timeout in [true, false] {
            var now = ContinuousClock.now
            var reads = 0
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                if reads == 1 { return try self.data(request) }
                if timeout { throw URLError(.timedOut) }
                return Data(#"{"host_id":"somewhere-else","sessions":[]}"#.utf8)
            }, wait: { delay in now = now.advanced(by: delay) }, now: { now })
            cache.setVisible(["reader"], in: UUID(), reading: true)
            cache.update(local: true, features: features, tasks: [selected])
            await cache.refresh?.value
            XCTAssertNotNil(cache.summary(selected))
            cache.update(local: true, features: features, tasks: [selected], force: true)
            await cache.refresh?.value
            XCTAssertNil(cache.summary(selected))
            XCTAssertNil(cache.chapterTitle(selected))
            for active in [false, true, true] {
                now = now.advanced(by: .seconds(2))
                cache.recheckIfDue { active }
                await cache.refresh?.value
                XCTAssertEqual(reads, active && timeout ? 3 : 2)
            }
        }
    }

    func testReaderNeverReusesTextAcrossAHostChangeOrAnEmptyResult() async throws {
        let selected = task("reader", session: "one")
        let surface = UUID()
        var count = 0
        var now = ContinuousClock.now
        let cache = SessionSummaryCache(read: { request in
            count += 1
            return try self.data(request, omitting: count == 2 ? ["reader"] : [])
        }, wait: { delay in now = now.advanced(by: delay) }, now: { now })
        let host = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature,
                                                          SessionSummaryRequest.replyFeature], host: "studio")
        cache.setVisible(["reader"], in: surface, reading: true)
        cache.update(local: true, features: host, tasks: [selected])
        await cache.refresh?.value
        XCTAssertNotNil(cache.summary(selected))
        cache.update(local: true, features: host, tasks: [selected], force: true)
        await cache.refresh?.value
        XCTAssertNil(cache.summary(selected))
        now = now.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(count, 3)
        XCTAssertNotNil(cache.summary(selected))
        cache.update(local: true, features: host, tasks: [selected], force: true)
        let abandoned = cache.refresh
        cache.update(local: false, features: nil, tasks: [selected])
        await abandoned?.value
        XCTAssertNil(cache.summary(selected))
        XCTAssertNil(cache.chapterTitle(selected))
        XCTAssertEqual(count, 3)
    }

    private func task(_ id: String, session: String? = nil, updated: UInt64 = 2,
                      headline: String = "Reading files", state: TaskState = .working,
                      prompt: String = "Check the build", attention: TaskAttention? = nil) -> TaskRecord {
        TaskRecord(id: id, prompt: prompt, title: "", provider: .codex, cwd: "/example",
                   project: "demo", rexSession: "shell", sessionId: session, state: state, headline: headline,
                   createdAtSecs: 1, updatedAtSecs: updated, attention: attention, facets: ["vapor.native_session": .object([
                       "provider": .string("codex"), "id": .string("11111111-1111-1111-1111-111111111111")
                   ])])
    }

    private func data(_ request: SessionSummaryRequest, pending: Bool = false, preview: Bool = false,
                      latest: Int = 3, first: Int = 1, indexed: Bool = false, exchange: String? = nil, wrongTrail: Bool = false,
                      replies: Set<String> = [], following: Set<String>? = nil, omitting: Set<String> = [],
                      result: String = "The packages passed.", response: String = "One package") throws -> Data {
        let rows: [[String: Any]] = request.tasks.compactMap { id in
            guard !omitting.contains(id.taskID) else { return nil }
            var row: [String: Any] = [
                "task_id": id.taskID, "source": indexed ? "indexed_activity" : "supplied_digests",
                "chapter": ["first_turn": first, "last_turn": latest, "title": "Check build \(id.taskID)", "summary": "Tested the packages."],
                "latest_turn": ["turn": latest, "exchange_id": exchange ?? "e\(latest)", "summary": result]
            ]
            row["session_id"] = id.sessionID
            row["trail_session_id"] = wrongTrail && id.taskID == "book" ? "codex:be091036101ef54cb90cfb22" : id.trailID
            if replies.contains(id.taskID) {
                row["source"] = "indexed_activity"
                row["chapter"] = ["first_turn": 1, "last_turn": latest, "summary": "Three turns."]
                row["latest_turn"] = ["turn": latest, "exchange_id": "e3", "summary": "Completed."]
                row["reply_excerpt"] = ["turn": latest, "exchange_id": "e3", "summary": "The package passed."]
            }
            if pending, following?.contains(id.taskID) != false { row["pending_from"] = 4 }
            if preview, following?.contains(id.taskID) != false { row["pending_turn"] = ["turn": 4, "exchange_id": "e4", "request": "Check signatures", "response": response] }
            return row
        }
        return try JSONSerialization.data(withJSONObject: ["host_id": request.hostID, "sessions": rows])
    }

    func testOnlyACompletedVerbatimHeadlineCanMoveIntoTheSummary() throws {
        let result = "The packages passed."
        let ready = task("book", headline: result, state: .idle)
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [ready], features: features, local: true))
        let summary = try XCTUnwrap(request.read(data(request)).first)
        func repeated(_ row: TaskRecord) throws -> Bool {
            let report = try XCTUnwrap(TaskPresentation.statusText(row))
            return SessionDetailView.repeatsResult(report, for: row, alongside: summary)
        }
        XCTAssertTrue(try repeated(ready))
        XCTAssertTrue(try repeated(task("book", headline: "Tested the packages.", state: .exited)))
        XCTAssertFalse(try repeated(task("book", headline: result, state: .failed)))
        XCTAssertFalse(try repeated(task("book", headline: result, state: .waiting)))
        XCTAssertFalse(try repeated(task("book", headline: "The packages\npassed.", state: .idle)))
        XCTAssertFalse(try repeated(task("book", headline: "Another build passed.", state: .idle)))
        var landing = ready
        landing.facets[TaskLanding.facetKey] = .object(["pr": .int(42), "phase": .string("merged")])
        XCTAssertNotNil(TaskPresentation.landingStatus(landing))
        XCTAssertFalse(SessionDetailView.repeatsResult(result, for: landing, alongside: summary))
    }

    // spec[verify summary.final.fallback] spec[verify summary.pending.original]
    func testAnotherPreviewCannotDelayTheOneRetryForAFinishedNeighbor() async throws {
        let active = task("done", session: "w1")
        let idle = task("done", session: "w1", headline: "Ready", state: .idle)
        let following = task("preview", session: "w2")
        let settled = task("other", session: "w3")
        let host = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        for missing in [false, true] {
            let start = ContinuousClock.now
            var now = start
            var reads: [[String]] = []
            var times: [Duration] = []
            let cache = SessionSummaryCache(read: { request in
                reads.append(request.tasks.map(\.taskID))
                times.append(start.duration(to: now))
                switch reads.count {
                case 1: return try self.data(request)
                case 2:
                    let result = missing ? try XCTUnwrap(SessionSummaryRequest(following: ["preview", "other"], in: request)) : request
                    return try self.data(result, pending: true, preview: true, following: ["preview"])
                case 3: return try self.data(request, pending: true, preview: true, exchange: "replacement", following: ["preview"])
                default: return try self.data(request, latest: 4)
                }
            }, wait: { delay in now = now.advanced(by: delay) }, now: { now })
            let all = ["done", "preview", "other"]
            cache.setVisible(Set(all), in: UUID())
            for first in [active, idle] {
                cache.update(local: true, features: host, tasks: [first, following, settled])
                await cache.refresh?.value
            }
            XCTAssertEqual(reads, [all, all, ["done", "preview"], ["preview"]])
            XCTAssertEqual(cache.summary(idle)?.latest.exchangeID, "replacement")
            XCTAssertEqual(cache.summary(settled)?.latest.turn, 3)
            XCTAssertEqual(times.dropFirst(2).first, .milliseconds(2280))
            now = now.advanced(by: .seconds(2))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads.count, 4, "The first narrowed read covered the early retry")
        }
    }

    // spec[verify session.grid.activity] spec[verify summary.reader.recovery]
    func testOnePendingTurnDoesNotPollItsThirtyOneSettledNeighbors() async {
        let tasks = (0..<32).map { task("row-\($0)", session: "wrapper-\($0)") }
        let all = tasks.map(\.id)
        let host = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        var reads: [[String]] = []
        var clock = ContinuousClock.now
        let cache = SessionSummaryCache(read: { request in
            let ids = request.tasks.map(\.taskID)
            reads.append(ids)
            XCTAssertEqual(request.replyIDs, Set(ids))
            switch reads.count {
            case 1: return try self.data(request, pending: true, preview: true, following: ["row-3"])
            case 2: return try self.data(request, pending: true, following: ["row-3"])
            case 3: return try self.data(request, latest: 4)
            default: return Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
            }
        }, wait: { delay in clock = clock.advanced(by: delay) }, now: { clock })
        cache.setVisible(Set(all), in: UUID())
        cache.update(local: true, features: host, tasks: tasks)
        await cache.refresh?.value
        XCTAssertEqual(reads, [all, ["row-3"], ["row-3"]])
        XCTAssertEqual(cache.summary(tasks[3])?.latest.turn, 4)
        XCTAssertEqual(cache.summary(tasks[0])?.latest.turn, 3)
        clock = clock.advanced(by: .seconds(16))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads.last, all)
        XCTAssertNil(cache.summary(tasks[0]))
    }

    // spec[verify summary.pending.original] spec[verify summary.reader.recovery]
    func testSettledRowsAreCheckedOnScheduleDuringAnExtendedPreview() async {
        let tasks = [task("steady"), task("updating")]
        var clock = ContinuousClock.now
        var reads: [[String]] = []
        let cache = SessionSummaryCache(read: { request in
            let ids = request.tasks.map(\.taskID)
            reads.append(ids)
            return try self.data(request, pending: reads.count < 12, preview: reads.count < 12,
                                 following: ["updating"])
        }, wait: { delay in clock = clock.advanced(by: delay) }, now: { clock })
        cache.setVisible(["steady", "updating"], in: UUID())
        cache.update(local: true, features: features, tasks: tasks)
        await cache.refresh?.value
        XCTAssertEqual(reads.count, 12)
        XCTAssertEqual(reads.enumerated().compactMap { $1.contains("steady") ? $0 : nil }, [0, 10])
        XCTAssertEqual(reads.filter { $0.contains("updating") }.count, 12)
        XCTAssertNil(cache.summary(tasks[1])?.pendingTurn)
    }

    // spec[verify summary.pending.original] spec[verify session.grid.private]
    func testFollowUpCannotAddReadersOrRequestNewOriginals() throws {
        let tasks = [task("a", session: "first"), task("b", session: "second")]
        let host = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        let original = try XCTUnwrap(SessionSummaryRequest(tasks: tasks, features: host, local: true, visible: ["a"]))
        XCTAssertEqual(original.replyIDs, ["a"])
        let hidden = try XCTUnwrap(SessionSummaryRequest(following: ["b", "foreign"], in: original))
        XCTAssertEqual(hidden.tasks, [original.tasks[1]])
        XCTAssertEqual(hidden.hostID, original.hostID)
        XCTAssertTrue(hidden.replyIDs.isEmpty)
        XCTAssertNil(SessionSummaryRequest(following: ["a"], in: hidden))
    }

    // spec[verify summary.final.fallback]
    func testAnUnchangedPreviousTurnAlsoGetsTheEarlyCompletionCheck() async throws {
        try await checkPreviousTurn(pending: false)
    }

    // spec[verify summary.final.fallback]
    func testPendingMetadataCanArriveBeforeTheReply() async throws {
        try await checkPreviousTurn(pending: true)
    }

    // spec[verify summary.final.fallback]
    func testDifferentExchangeAtTheSameTurnNeedsNoExtraRead() async throws {
        let host = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let active = task("work", session: "pane")
        let idle = task("work", session: "pane", headline: "Ready", state: .idle)
        var clock = ContinuousClock.now
        var reads = 0
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            return try self.data(request, exchange: reads == 1 ? "previous" : "replacement")
        }, wait: { _ in }, now: { clock })
        cache.setVisible([active.id], in: UUID())
        for row in [active, idle] {
            cache.update(local: true, features: host, tasks: [row])
            await cache.refresh?.value
        }
        XCTAssertEqual(cache.summary(idle)?.latest.exchangeID, "replacement")
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads, 2)
    }

    private func checkPreviousTurn(pending: Bool) async throws {
        let host = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let active = task("work", session: "pane")
        let idle = task("work", session: "pane", headline: "Ready", state: .idle)
        var clock = ContinuousClock.now
        var reads = 0
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            return try self.data(request, pending: pending && reads == 2, latest: reads < 3 ? 3 : 4)
        }, wait: { _ in }, now: { clock })
        cache.setVisible([active.id], in: UUID())
        for row in [active, idle] {
            cache.update(local: true, features: host, tasks: [row])
            await cache.refresh?.value
        }
        XCTAssertEqual(cache.summary(idle)?.pendingFrom, pending ? 4 : nil)
        XCTAssertEqual(cache.summary(idle)?.latest.turn, 3)
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(cache.summary(idle)?.latest.turn, 4)
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads, 3)
    }

    // spec[verify session.grid.activity] spec[verify summary.final.fallback]
    // spec[verify summary.final.fallback]
    func testExitAndWaitingTransitionsRecheckALateIndexOnceAfterAReaderFailure() async throws {
        let host = DaemonFeatures(version:nil,features:["history-session-summaries-v2","history-reply-excerpt-v1"],host:"studio")
        for (from,to) in [(TaskState.working,TaskState.exited),(.waiting,.idle),(.working,.idle)] {
            var clock = ContinuousClock.now
            var count = 0
            let cache = SessionSummaryCache(read: { request in
                count += 1
                if count == 2 { throw CocoaError(.fileReadUnknown) }
                return try self.data(request, replies: request.replyIDs)
            }, wait: { _ in }, now: { clock })
            let active = task("work", session:"pane", state:from)
            let done = task("work", session:"pane", state:to)
            cache.setVisible([active.id], in:UUID())
            for row in [active,done] {
                cache.update(local:true,features:host,tasks:[row])
                await cache.refresh?.value
            }
            XCTAssertNil(cache.summary(done))
            clock = clock.advanced(by:.seconds(2))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(count,3)
            XCTAssertEqual(cache.summary(done)?.replyExcerpt,"The package passed.")
            clock = clock.advanced(by:.seconds(2))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(count,3)
        }
    }

    func testCompletionCanFindALateReplyWithOneForegroundRecheck() async throws {
        let host = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let active = task("work", session: "pane")
        let idle = task("work", session: "pane", headline: "Ready", state: .idle)
        var clock = ContinuousClock.now
        var count = 0
        let cache = SessionSummaryCache(read: { request in
            count += 1
            if count < 3 { return Data(#"{"host_id":"studio","sessions":[]}"#.utf8) }
            return try self.data(request, replies: request.replyIDs)
        }, wait: { _ in }, now: { clock })
        cache.setVisible([active.id], in: UUID())
        for row in [active, idle] {
            cache.update(local: true, features: host, tasks: [row])
            await cache.refresh?.value
        }
        XCTAssertEqual(count, 2)
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { false }
        await cache.refresh?.value
        XCTAssertEqual(count, 2)
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(count, 3)
        XCTAssertEqual(cache.summary(idle)?.replyExcerpt, "The package passed.")
        clock = clock.advanced(by: .seconds(19))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(count, 3)
    }

    private var localReplies: DaemonFeatures {
        DaemonFeatures(version: "fixture", features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
    }

    // spec[verify session.grid.activity] spec[verify summary.final.fallback] spec[verify summary.reader.recovery]
    func testScrollingReadsNewRepliesWithoutDelayingTheFullCheck() async {
        var clock = ContinuousClock.now
        var reads: [[String]] = []
        var withdrawn = false
        let cache = SessionSummaryCache(read: { query in
            let ids = query.tasks.map(\.taskID)
            reads.append(ids)
            XCTAssertEqual(query.replyIDs, Set(ids))
            if withdrawn { return Data(#"{"host_id":"studio","sessions":[]}"#.utf8) }
            return try self.data(query, replies: query.replyIDs)
        }, wait: { _ in }, now: { clock })
        let grid = UUID()
        let rows = (0..<28).map { task("t\($0)", session: "pane\($0)", state: .idle) }
        for offset in 0...16 {
            let visible = rows[offset..<(offset + 12)]
            cache.setVisible(Set(visible.map(\.id)), in: grid)
            cache.update(local: true, features: localReplies, tasks: rows)
            if offset > 0 { XCTAssertNil(cache.summary(rows[offset - 1])) }
            await cache.refresh?.value
            XCTAssertEqual(visible.compactMap { cache.summary($0)?.replyExcerpt }.count, 12)
            clock = clock.advanced(by: .seconds(1))
        }
        XCTAssertEqual(reads.count, 17)
        XCTAssertEqual(reads.flatMap { $0 }, rows.map(\.id))
        withdrawn = true
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads.count, 17)
        clock = clock.advanced(by: .seconds(1))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads.count, 18)
        XCTAssertEqual(reads.last, rows.suffix(12).map(\.id))
        XCTAssertTrue(rows.compactMap(cache.summary).isEmpty)
    }

    // spec[verify summary.reader.recovery] spec[verify session.grid.activity]
    func testRapidScrollKeepsOnlyVerifiedNeighborsAcrossInterruptedReads() async {
        var clock = ContinuousClock.now
        var reads: [[String]] = []
        let cache = SessionSummaryCache(read: { request in
            reads.append(request.tasks.map(\.taskID))
            return try self.data(request, latest: reads.count + 1, replies: request.replyIDs)
        }, wait: { _ in }, now: { clock })
        let grid = UUID()
        var tasks = (0..<18).map { task("t\($0)", session: "s\($0)", state: .idle) }
        func move(_ offset: Int) {
            cache.setVisible(Set(tasks[offset..<(offset + 12)].map(\.id)), in: grid)
            cache.update(local: true, features: localReplies, tasks: tasks)
        }
        move(0)
        await cache.refresh?.value
        // The middle row changes before the debounce finishes. Its old
        // reply is only a placeholder until that revision has been read.
        tasks[8] = task("t8", session: "s8", updated: 21, state: .idle)
        for offset in 1...3 {
            clock = clock.advanced(by: .milliseconds(60))
            move(offset)
        }
        XCTAssertNil(cache.summary(tasks[2]))
        await cache.refresh?.value
        XCTAssertEqual(reads.map(\.count), [12, 4])
        XCTAssertEqual(reads.last, ["t8", "t12", "t13", "t14"])
        XCTAssertEqual(cache.summary(tasks[8])?.latest.turn, 3)
        XCTAssertEqual(cache.summary(tasks[9])?.latest.turn, 2)
        clock = clock.advanced(by: .milliseconds(19_820))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads.last, tasks[3..<15].map(\.id))
        XCTAssertEqual(reads.count, 3)
    }

    // spec[verify summary.reader.recovery] spec[verify session.grid.activity]
    func testOneIdleRowChecksItsReplyThenFocusRefreshesTheWholeList() async {
        var clock = ContinuousClock.now
        var reads: [[String]] = []
        let cache = SessionSummaryCache(read: { query in
            reads.append(query.tasks.map(\.taskID))
            return try self.data(query, replies: query.replyIDs)
        }, wait: { _ in }, now: { clock })
        var rows = [task("answer", session: "a"), task("other", session: "b", state: .idle)]
        cache.setVisible(["answer", "other"], in: UUID())
        cache.update(local: true, features: localReplies, tasks: rows)
        await cache.refresh?.value
        rows[0] = task("answer", session: "a", state: .idle)
        cache.update(local: true, features: localReplies, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(reads, [["answer", "other"], ["answer"]])
        // The host may have returned the last exchange before the new one arrived.
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads.count, 3)
        XCTAssertTrue(rows.allSatisfy { cache.summary($0)?.replyExcerpt != nil })
        cache.update(local: true, features: localReplies, tasks: rows, force: true)
        await cache.refresh?.value
        XCTAssertEqual(reads.last, ["answer", "other"])
    }

    // spec[verify summary.reader.recovery] spec[verify session.grid.private]
    func testFailedPartialReadClearsTheBatchAndDisconnectRejectsLateReplies() async {
        let rows = [task("kept", session: "a", state: .idle), task("entering", session: "b")]
        for disconnect in [false, true] {
            let grid = UUID()
            var reads: [[String]] = []
            var loseAccess: (() -> Void)?
            let cache = SessionSummaryCache(read: { query in
                reads.append(query.tasks.map(\.taskID))
                if reads.count == 2 {
                    if !disconnect { return Data(#"{"host_id":"other","sessions":[]}"#.utf8) }
                    loseAccess?()
                }
                return try self.data(query, replies: query.replyIDs)
            }, wait: { _ in })
            loseAccess = { [weak cache] in
                cache?.update(local: false, features: self.localReplies, tasks: rows)
            }
            cache.setVisible(["kept"], in: grid)
            cache.update(local: true, features: localReplies, tasks: rows)
            await cache.refresh?.value
            XCTAssertNotNil(cache.summary(rows[0]))
            cache.setVisible(["kept", "entering"], in: grid)
            cache.update(local: true, features: localReplies, tasks: rows)
            await cache.refresh?.value
            XCTAssertEqual(reads, [["kept"], ["entering"]])
            XCTAssertTrue(rows.compactMap(cache.summary).isEmpty)
            XCTAssertTrue(rows.compactMap(cache.chapterTitle).isEmpty)
        }
    }

    // spec[verify summary.reader.recovery] spec[verify summary.final.fallback]
    func testCompletionRetryRestoresIdleNeighborsClearedByAFailedPartialRead() async {
        for otherPreview in [false, true] {
            var clock = ContinuousClock.now
            var reads: [[String]] = []
            var finishing = false
            var failed = false
            let cache = SessionSummaryCache(read: { request in
                let ids = request.tasks.map(\.taskID)
                reads.append(ids)
                if finishing, ids.contains("work"), !failed {
                    failed = true
                    if otherPreview { throw CocoaError(.fileReadUnknown) }
                    return Data(#"{"host_id":"different","sessions":[]}"#.utf8)
                }
                if finishing, ids == ["preview"], reads.count == 4 {
                    return try self.data(request, pending: true, preview: true)
                }
                return try self.data(request, latest: finishing ? 4 : 3)
            }, wait: { delay in clock = clock.advanced(by: delay) }, now: { clock })
            let idle = (1..<(otherPreview ? 32 : 2)).map { task("idle\($0)", session: "s\($0)", state: .idle) }
            let preview = otherPreview ? [task("preview", session: "p")] : []
            let active = task("work", session: "w")
            let done = task("work", session: "w", state: .idle)
            let batch = ([active] + idle).map(\.id)
            cache.setVisible(Set(batch + preview.map(\.id)), in: UUID())
            cache.update(local: true, features: localReplies, tasks: [active] + idle + preview)
            await cache.refresh?.value
            XCTAssertEqual(cache.summary(idle[0])?.latest.turn, 3)
            finishing = true
            cache.update(local: true, features: localReplies, tasks: [done] + idle + preview)
            await cache.refresh?.value
            if !otherPreview {
                XCTAssertNil(cache.summary(idle[0]))
                XCTAssertNil(cache.chapterTitle(idle[0]))
                clock = clock.advanced(by: .seconds(2))
                cache.recheckIfDue { true }
                await cache.refresh?.value
            }
            let first = otherPreview ? [batch, ["preview"]] : [batch]
            let second = otherPreview ? [["work"], ["preview"]] : [["work"]]
            let expected = first + second + first
            XCTAssertEqual(reads, expected)
            XCTAssertEqual(cache.summary(done)?.latest.turn, 4)
            XCTAssertEqual(cache.summary(idle[idle.count - 1])?.latest.turn, 4)
            XCTAssertEqual(cache.chapterTitle(idle[0]), "Check build idle1")
            clock = clock.advanced(by: .seconds(2))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads, expected)
        }
    }

    // spec[verify session.grid.activity] spec[verify summary.reader.recovery]
    func testPendingAndReboundNeighborsStayInTheReadAcrossBatchBoundaries() async {
        var reads: [[String]] = []
        var clock = ContinuousClock.now
        let cache = SessionSummaryCache(read: { query in
            reads.append(query.tasks.map(\.taskID))
            return try self.data(query, pending: true, following: ["t0"])
        }, wait: { delay in clock = clock.advanced(by: delay) }, now: { clock })
        var rows = (0..<35).map { task("t\($0)", session: "s\($0)", state: .idle) }
        let grid = UUID()
        cache.setVisible(Set(rows.prefix(33).map(\.id)), in: grid)
        cache.update(local: true, features: localReplies, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(reads.map(\.count), [32, 1])
        let previous = rows[32]
        rows[32] = task("t32", session: "new", state: .idle)
        cache.setVisible(Set(rows.prefix(34).map(\.id)), in: grid)
        cache.update(local: true, features: localReplies, tasks: rows)
        XCTAssertNil(cache.summary(previous))
        await cache.refresh?.value
        XCTAssertEqual(Array(reads.suffix(2)), [["t0"], ["t32", "t33"]])
        // A full read came due during the wait before the next request.
        clock = clock.advanced(by: .milliseconds(19_800))
        cache.setVisible(Set(rows.map(\.id)), in: grid)
        cache.update(local: true, features: localReplies, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(reads.map(\.count), [32, 1, 1, 2, 32, 3])
        XCTAssertEqual(rows.compactMap(cache.summary).count, 35)
    }

    // spec[verify summary.final.fallback] spec[verify summary.turn.automatic]
    func testAReplyCanArriveBeforeItsFirstSummaryWithoutAnotherTaskEvent() async throws {
        for generated in [false, true] {
            var clock = ContinuousClock.now
            var reads: [[String]] = []
            let cache = SessionSummaryCache(read: { request in
                reads.append(request.tasks.map(\.taskID))
                if reads.count == 1 {
                    let quiet = try XCTUnwrap(SessionSummaryRequest(following: ["quiet"], in: request))
                    return try self.data(quiet)
                }
                let original = reads.count == 2 || !generated
                return try self.data(request, replies: original ? request.replyIDs : [])
            }, wait: { _ in }, now: { clock })
            let quiet = task("quiet", session: "q", state: .idle)
            let done = task("answer", session: "a", state: .idle)
            cache.setVisible(["answer", "quiet"], in: UUID())
            for row in [task("answer", session: "a"), done] {
                cache.update(local: true, features: localReplies, tasks: [row, quiet])
                await cache.refresh?.value
            }
            XCTAssertEqual(cache.summary(done)?.replyExcerpt, "The package passed.")
            clock = clock.advanced(by: .seconds(2))
            cache.recheckIfDue { false }
            XCTAssertEqual(reads.count, 2)
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(cache.summary(done)?.hasDigest, generated)
            XCTAssertEqual(cache.summary(done)?.replyExcerpt == nil, generated)
            clock = clock.advanced(by: .seconds(2))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads, [["answer", "quiet"], ["answer"], ["answer"]])
            XCTAssertNotNil(cache.summary(quiet))
        }
    }

    // spec[verify summary.final.fallback] spec[verify session.grid.activity]
    func testOnlyOnscreenSessionsCanRequestAndKeepLocalReplies() async throws {
        let host = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let grid = UUID(), menu = UUID()
        let active = task("work", session: "pane")
        let other = task("other", session: "other")
        var requests: [Set<String>] = []
        let cache = SessionSummaryCache(read: { request in
            requests.append(request.replyIDs)
            let replies = request.replyIDs
            return try self.data(request, replies: replies)
        }, wait: { _ in })
        let rows = [active, other]
        cache.setVisible([active.id], in: grid)
        cache.setVisible([active.id], in: menu)
        cache.update(local: true, features: host, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(requests, [[active.id]])
        let summary = try XCTUnwrap(cache.summary(active))
        XCTAssertEqual(summary.replyExcerpt, "The package passed.")
        XCTAssertNil(cache.summary(other))
        let changed = task("work", session: "pane", headline: "Running commands")
        cache.update(local: true, features: host, tasks: [changed, other])
        await cache.refresh?.value
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(SessionDisplay(changed, summary: cache.summary(changed)).progress, "Running commands")
        cache.update(local: true, features: features, tasks: [changed, other])
        XCTAssertNil(cache.summary(changed))
        await cache.refresh?.value
        XCTAssertEqual(requests.last, [])
        XCTAssertEqual(cache.summary(changed)?.latest.summary, "The packages passed.")
        cache.setVisible([], in: menu)
        cache.setVisible([other.id], in: grid, grid: .init(archived: false, filtering: true))
        cache.update(local: true, features: host, tasks: [changed, other])
        XCTAssertNil(cache.summary(changed))
        await cache.refresh?.value
        XCTAssertEqual(requests.last, [other.id])
        XCTAssertNil(cache.summary(changed))
        XCTAssertEqual(cache.summary(other)?.replyExcerpt, "The package passed.")
        cache.update(local: false, features: host, tasks: rows)
        XCTAssertNil(cache.summary(other))
    }

    #if DEBUG
    private struct RowSample: View {
        @Namespace private var space
        let store: PoolStore
        let model: MainWindowModel
        let overlay: VaporOverlayCoordinator
        var body: some View {
            let task = store.state.tasks[0]
            VStack(spacing: 12) {
                SessionCell(input: .init(task: task), identity: task.hostIdentity, store: store, model: model,
                            overlayCoordinator: overlay, section: .sessions, edges: nil, density: .standard,
                            cellSpace: space, accounts: [], leases: [], relay: false, hostName: nil, pooled: true,
                            isSelected: model.pane == .sessions && model.selection == task.hostIdentity)
                    .frame(height: 120)
                TaskRowView(task: task, store: store, showHostBadge: false, overlayCoordinator: overlay)
                SessionDetailView(task: task, store: store, model: model)
            }.padding(8)
        }
    }

    func testMenuStatusKeepsTheMacFirstAndShortensOnlyTheIdleHint() {
        let task = TaskRecord(id: "work", prompt: "Check the build", title: "Verify packages",
                              provider: .codex, cwd: "/work/demo", project: "Demo", rexSession: "panel",
                              state: .idle, headline: "Ready", createdAtSecs: 1, updatedAtSecs: 2)
        let parts = TaskPresentation.metaSegments(task: task, modelLabel: "Standard")
        XCTAssertEqual(parts.menuStatus(parts.status, hostName: nil), "Ready · Standard · Demo")
        XCTAssertEqual(parts.menuStatus("Tests passed", hostName: "Studio"), "Studio · Tests passed · Standard · Demo")
        XCTAssertEqual(parts.line, "Demo · Standard · Waiting for your next message")
    }

    // spec[verify session.menu-bar.last-turn]
    func testAShortStatusChangeReachesThePixelsOfANarrowMenuRow() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        func frame(_ headline: String, width: CGFloat) throws -> Data {
            let task = TaskRecord(id: "work", prompt: "Check the build", title: "Verify packages",
                                  provider: .codex, cwd: "/work/demo", project: "build-and-release-documentation",
                                  rexSession: "panel", state: .idle, headline: headline, createdAtSecs: 1, updatedAtSecs: 2)
            let store = SnapshotRenderer.makeStore(nowSecs: 60, tasks: [task])
            let row = TaskRowView(task: task, store: store, showHostBadge: false, overlayCoordinator: VaporOverlayCoordinator())
            let url = temporarySnapshotURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try SnapshotRenderer.renderPNG(view: row, to: url, size: CGSize(width: width, height: 68))
            return try Data(contentsOf: url)
        }
        for width: CGFloat in [300, 540] {
            let ready = try frame("Ready", width: width)
            XCTAssertEqual(ready, try frame("Ready", width: width))
            XCTAssertNotEqual(ready, try frame("Tests passed", width: width))
        }
    }

    // spec[verify session.grid.activity] spec[verify ui.grid.assistive]
    func testGridAndMenuAnnounceAStateOnceWhenTheHostHasNoAdditionalDetail() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        for (state, expected) in [(TaskState.launching, "Launching"), (.failed, "Failed"), (.exited, "Finished")] {
            let selected = TaskRecord(id: "work", prompt: "Check the build", title: "Verify packages",
                                      provider: .codex, cwd: "/work/demo", project: "demo", rexSession: "panel",
                                      state: state, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
            let store = SnapshotRenderer.makeStore(nowSecs: 60, tasks: [selected])
            let size = CGSize(width: 340, height: 630)
            let view = RowSample(store: store, model: MainWindowModel(defaults: nil),
                                 overlay: VaporOverlayCoordinator())
                .frame(width: size.width, height: size.height)
                .environment(\.accessibilityEnabled, true)
            try SnapshotRenderer.renderPNG(view: view, to: temporarySnapshotURL(), size: size) { host in
                for id in ["vapor.grid.cell.work", "vapor.task.work"] {
                    let label = try SnapshotRenderer.element(in: host, id: id).accessibilityLabel?() ?? ""
                    XCTAssertEqual(label.components(separatedBy: expected).count, 2, label)
                }
            }
        }
    }

    // spec[verify summary.final.fallback] spec[verify summary.reader.disclosure]
    func testUnsummarizedReplyOpensFromTheBoundChapterReader() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-turn-original-v1",
            "history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let selected = task("work", session: "pane", state: .idle)
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [selected], features: features, local: true))
        let summary = try XCTUnwrap(batch.read(data(batch, replies: batch.replyIDs)).first)
        XCTAssertFalse(summary.hasDigest)
        let request = try XCTUnwrap(SessionChapterRequest(task: selected, features: features, local: true))
        let view = SessionChapterPanel(request: request, updatedAt: 2, summary: summary, load: { _ in nil })
            .environment(\.accessibilityEnabled, true)
        for width: CGFloat in [284, 540] {
            try SnapshotRenderer.renderPNG(view: view, to: temporarySnapshotURL(), size: CGSize(width: width, height: 260)) { host in
                _ = try SnapshotRenderer.element(in: host, id: "vapor.session.original", enabled: true)
            }
        }
    }

    // spec[ref session.timeline.chapter-reader]
    func testKeepReadingTheSubmittedPromptWhenASummaryArrivesAndDisappears() async throws {
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen reader") }
        VaporFonts.register()
        let prompt = """
        Compare the package on the test phone with yesterday’s build. Start with the release notes.
        Start from the first launch and compare both screens after signing in. Check the text at two sizes.
        Open the links in the notes and check each destination. Then try the same links with the phone offline.
        Reconnect, open the last link again and confirm that the saved article is still available.
        Keep the screenshots of both runs and list any differences in the review.
        """
        let work = task("work", session: "pane", prompt: prompt)
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [work], features: features, local: true))
        let summaries = try request.read(data(request))
        let store = SnapshotRenderer.makeStore(nowSecs: 60, tasks: [work])
        let model = MainWindowModel(defaults: nil)
        model.select(work.hostIdentity)
        let overlay = VaporOverlayCoordinator()
        func reader(_ row: TaskRecord) -> some View {
            SessionDetailView(task: row, store: store, model: model)
                .environment(overlay)
                .background(VaporTheme.fieldBg)
                .preferredColorScheme(.dark)
        }
        let root = reader(work)
        let bounds = NSRect(x: 0, y: 0, width: 370, height: 190)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = bounds
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func settle() async throws {
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(6))
            }
            XCTAssertFalse(window.isVisible)
        }
        func snapshot(_ name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
            host.displayIfNeeded()
            let url = URL(fileURLWithPath: path).appendingPathComponent("reading-\(name).png")
            try SnapshotRenderer.writePNG(host, to: url, size: bounds.size)
        }
        func viewport(_ view: NSView) -> VaporOverlayScrollView? {
            if let scroll = view as? VaporOverlayScrollView { return scroll }
            for child in view.subviews {
                if let scroll = viewport(child) { return scroll }
            }
            return nil
        }
        try await settle()
        let scroll = try XCTUnwrap(viewport(host))
        let page = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        let height = page.frame.height
        let y = height - clip.bounds.height - 26
        XCTAssertGreaterThan(y, 0)
        clip.scroll(to: CGPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
        try await settle()
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
        try snapshot("prompt")
        store.summaries.installFixture(summaries, store: store)
        try await settle()
        let growth = page.frame.height - height
        XCTAssertGreaterThan(growth, 40)
        // A response grows below this request. No offset correction is needed.
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
        try snapshot("arrived")
        // A real question still takes priority above it. Exercise both
        // directions of the reading anchor while the answer remains visible.
        let waiting = task("work", session: "pane", state: .waiting, prompt: prompt,
                           attention: .init(kind: .question, message: "Which release should I check?", sinceSecs: 55))
        host.rootView = reader(waiting)
        try await settle()
        let adjustment = page.frame.height - height - growth
        XCTAssertGreaterThan(adjustment, 40)
        XCTAssertEqual(clip.bounds.minY, y + adjustment, accuracy: 0.5)
        try snapshot("question")
        host.rootView = reader(work)
        try await settle()
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
        store.summaries.installFixture([], store: store)
        try await settle()
        XCTAssertEqual(page.frame.height, height, accuracy: 0.5)
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
        try snapshot("removed")
        clip.scroll(to: .zero)
        scroll.reflectScrolledClipView(clip)
        store.summaries.installFixture(summaries, store: store)
        try await settle()
        XCTAssertEqual(clip.bounds.minY, 0)
        XCTAssertEqual(page.frame.height, height + growth, accuracy: 0.5)
        try snapshot("latest")
    }

    // spec[verify summary.final.fallback] spec[verify session.grid.activity]
    func testCurrentTurnAndActivityRemainVisibleAboveALandedPullRequest() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let features = DaemonFeatures(version: nil, features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        var selected = task("work", session: "pane")
        selected.facets[TaskLanding.facetKey] = .object(["pr": .int(23), "phase": .string("merged")])
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [selected], features: features, local: true))
        let plain = try request.read(data(request, replies: request.replyIDs))
        let generated = try request.read(data(request))
        for width in [CGFloat(284), 430] {
            let store = SnapshotRenderer.makeStore(nowSecs: 1262, tasks: [selected])
            store.summaries.installFixture(plain, store: store)
            let size = CGSize(width: width, height: 630)
            let view = RowSample(store: store, model: MainWindowModel(defaults: nil),
                                 overlay: VaporOverlayCoordinator())
                .frame(width: size.width, height: size.height)
                .background(VaporTheme.fieldBg).preferredColorScheme(.dark)
                .environment(\.accessibilityEnabled, true)
            let url = temporarySnapshotURL()
            try SnapshotRenderer.renderPNG(view: view, to: url, size: size) { host in
                let ids = ["vapor.grid.cell.work", "vapor.task.work"]
                for id in ids {
                    let label = try SnapshotRenderer.element(in: host, id: id).accessibilityLabel?() ?? ""
                    XCTAssertTrue(label.contains("Reading files"), label)
                    XCTAssertTrue(label.contains("Reply · The package passed."), label)
                    XCTAssertTrue(label.contains("Merged #23"), label)
                }
                _ = try SnapshotRenderer.element(in: host, text: "Latest reply")
                var changed = self.task("work", session: "pane", headline: "Running commands")
                changed.facets = selected.facets
                store.state.tasks[0] = changed
                store.summaries.installFixture(generated, store: store)
                _ = try SnapshotRenderer.element(in: host, text: "The packages passed.")
                for id in ids {
                    let label = try SnapshotRenderer.element(in: host, id: id).accessibilityLabel?() ?? ""
                    XCTAssertTrue(label.contains("Running commands"), label)
                    XCTAssertTrue(label.contains("The packages passed."), label)
                    XCTAssertFalse(label.contains("Reply ·"), label)
                }
            }
        }
    }
    #endif

    // spec[verify session.grid.activity]
    func testMixedRowsNeverDowngradeAConversationOrKeepAWrongReply() async throws {
        let modern = DaemonFeatures(version: nil, features: ["history-session-summaries-v1", "history-session-summaries-v2"], host: "studio")
        let legacy = DaemonFeatures(version: nil, features: ["history-session-summaries-v1"], host: "studio")
        let selected = task("book")
        var mission = task("pass", session: "mission-" + String(repeating: "b", count: 32))
        var missing = task("unbound")
        mission.facets.removeValue(forKey: "vapor.native_session")
        missing.facets.removeValue(forKey: "vapor.native_session")
        var reads: [[String]] = []
        var wrong = false
        var legacyCLI = false
        let cache = SessionSummaryCache(read: { query in
            reads.append(query.tasks.map(\.taskID))
            if legacyCLI, query.tasks.contains(where: { $0.trailID != nil }) {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try self.data(query, wrongTrail: wrong)
        }, wait: { _ in })
        let rows = [missing, selected, mission]
        cache.setVisible(Set(rows.map(\.hostIdentity)), in: UUID())
        cache.update(local: true, features: modern, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(reads, [["book", "pass"]])
        XCTAssertNil(cache.summary(missing))
        XCTAssertNotNil(cache.summary(selected))
        XCTAssertNotNil(cache.summary(mission))
        wrong = true
        cache.update(local: true, features: modern, tasks: rows, force: true)
        await cache.refresh?.value
        XCTAssertNil(cache.summary(selected))
        XCTAssertNil(cache.chapterTitle(selected))
        XCTAssertEqual(reads.count, 2, "A failed check cannot trigger a weaker retry")
        wrong = false
        cache.update(local: true, features: modern, tasks: rows, force: true)
        await cache.refresh?.value
        XCTAssertNotNil(cache.summary(selected))
        // A newer host can advertise support before the CLI is updated.
        legacyCLI = true
        cache.update(local: true, features: modern, tasks: rows, force: true)
        await cache.refresh?.value
        XCTAssertNil(cache.summary(selected))
        XCTAssertNil(cache.chapterTitle(selected))
        XCTAssertNil(cache.summary(mission))
        XCTAssertEqual(reads, Array(repeating: ["book", "pass"], count: 4))
        cache.update(local: true, features: legacy, tasks: rows)
        XCTAssertNil(cache.summary(selected))
        await cache.refresh?.value
        XCTAssertEqual(reads.last, ["pass"])
        XCTAssertNotNil(cache.summary(mission))
        cache.update(local: false, features: modern, tasks: rows)
        XCTAssertNil(cache.summary(mission))
        XCTAssertNil(cache.refresh)
    }

    // spec[verify session.grid.activity]
    func testCancelledBatchSkipsDecodingALateReply() async throws {
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task("old")], features: features, local: true))
        // The CLI can finish with a partial reply after its row has scrolled away.
        let batch = Task { try await SessionSummaryCache.decode(Data("{".utf8), for: request) }
        batch.cancel()
        do {
            _ = try await batch.value
            XCTFail("The cancelled batch returned rows")
        } catch is CancellationError {}
    }

    // spec[verify session.grid.activity] spec[verify session.summary.generated+2]
    func testWorkingRowsCanTradePlacesWithoutRestartingTheChapterRead() async throws {
        var reads = 0
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            return try self.data(request)
        }, wait: { _ in })
        var state = PoolState(tasks: [task("a"), task("b")])
        cache.setVisible(["a", "b"], in: UUID())
        cache.update(local: true, features: features, tasks: state.tasks)
        let initial = try XCTUnwrap(cache.refresh)

        // Each new headline moves a different session to the front of the menu.
        for tick in UInt64(3)...6 {
            let newest = task(tick.isMultiple(of: 2) ? "a" : "b", updated: tick)
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(newest), nowSecs: tick)
            XCTAssertEqual(state.tasks.first?.id, newest.id)
            cache.update(local: true, features: features, tasks: state.tasks)
            if tick == 3 { XCTAssertFalse(initial.isCancelled) }
            await cache.refresh?.value
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(state.tasks.compactMap(cache.summary).count, 2)

        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(task("b", updated: 20)), nowSecs: 20)
        cache.update(local: true, features: features, tasks: state.tasks)
        await cache.refresh?.value
        XCTAssertEqual(reads, 2)
    }

    // spec[verify session.grid.activity] spec[verify session.summary.one]
    func testUsageUpdatesReuseThePlanUntilTheViewportOrConversationChanges() async {
        let grid = UUID()
        var state = PoolState(tasks: [task("one"), task("two", session: "old")])
        var reads: [SessionSummaryRequest] = []
        let cache = SessionSummaryCache(read: { request in
            reads.append(request)
            return try self.data(request)
        }, wait: { _ in })
        cache.setVisible(["one"], in: grid)
        XCTAssertTrue(cache.update(local: true, features: features, state: state))
        await cache.refresh?.value
        for tick in 1...10 {
            state.metadata["meter"] = String(tick)
            XCTAssertFalse(cache.update(local: true, features: features, state: state))
        }
        XCTAssertNotNil(cache.summary(state.tasks[0]))
        cache.setVisible(["two"], in: grid)
        cache.update(local: true, features: features, state: state)
        XCTAssertNil(cache.summary(state.tasks[0]))
        await cache.refresh?.value
        let old = state.tasks[1]
        XCTAssertNotNil(cache.summary(old))
        state.tasks[1] = task("two", session: "new")
        cache.update(local: true, features: features, state: state)
        XCTAssertNil(cache.summary(old))
        await cache.refresh?.value
        XCTAssertNotNil(cache.summary(state.tasks[1]))
        cache.update(local: true, features: features, state: state, force: true)
        await cache.refresh?.value
        XCTAssertEqual(reads.flatMap { $0.tasks.map(\.taskID) }, ["one", "two", "two", "two"])
        XCTAssertEqual(reads.flatMap { $0.tasks.compactMap(\.sessionID) }, ["old", "new", "new"])
    }

    // spec[verify session.grid.private] spec[verify summary.final.fallback]
    func testAccessChangesWithdrawSummariesEvenWhenTheListHasNotChanged() async {
        var row = task("work", session: "pane")
        row.hostId = "studio"
        var state = PoolState(tasks: [row])
        let replies = DaemonFeatures(version: nil, features: features.features + ["history-reply-excerpt-v1"], host: "studio")
        let other = DaemonFeatures(version: nil, features: replies.features, host: "other")
        let cache = SessionSummaryCache(read: { request in
            try self.data(request, replies: request.replyIDs)
        }, wait: { _ in })
        cache.setVisible([row.hostIdentity], in: UUID())
        func restore() async {
            cache.update(local: true, features: replies, state: state)
            await cache.refresh?.value
            XCTAssertEqual(cache.summary(row)?.replyExcerpt, "The package passed.")
        }
        await restore()
        cache.update(local: true, features: features, state: state)
        XCTAssertNil(cache.summary(row)?.replyExcerpt)
        await cache.refresh?.value
        XCTAssertNotNil(cache.summary(row))
        await restore()
        state.selectedHostId = "other"
        cache.update(local: true, features: replies, state: state)
        XCTAssertNil(cache.summary(row))
        state.selectedHostId = nil
        await restore()
        cache.update(local: true, features: other, state: state)
        XCTAssertNil(cache.summary(row))
        await restore()
        cache.update(local: false, features: replies, state: state)
        XCTAssertNil(cache.summary(row))
        XCTAssertNil(cache.refresh)
        await restore()
    }

    // spec[verify session.grid.private] spec[verify session.summary.one]
    func testAHostQualifiedDuplicateBecomingEligibleWithdrawsTheWholeRead() async {
        let local = task("work", session: "pane")
        var named = local
        named.hostId = "studio"
        var incomplete = named
        incomplete.facets["vapor.native_session"] = nil
        var pool = PoolState(tasks: [local, incomplete])
        _ = PoolReducer.reduce(state: &pool, event: .taskUpdated(incomplete), nowSecs: 10)
        let feature = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature, SessionSummaryRequest.replyFeature], host: "studio")
        let cache = SessionSummaryCache(read: { request in
            try self.data(request, replies: ["work"])
        }, wait: { _ in })
        cache.setVisible([local.hostIdentity, named.hostIdentity], in: UUID())
        cache.update(local: true, features: feature, state: pool)
        await cache.refresh?.value
        XCTAssertNotNil(cache.summary(local)?.replyExcerpt)
        let previous = pool.sessionListRevision
        _ = PoolReducer.reduce(state: &pool, event: .taskUpdated(named), nowSecs: 11)
        XCTAssertEqual(pool.changedSession(since: previous)?.hostId, named.hostId)
        XCTAssertTrue(cache.update(local: true, features: feature, state: pool))
        XCTAssertNil(cache.refresh)
        XCTAssertNil(cache.summary(local))
        XCTAssertNil(cache.summary(named))
        cache.update(local: true, features: feature, state: pool, force: true)
        XCTAssertNil(cache.refresh)
        XCTAssertNil(cache.summary(local))
    }

    // spec[verify session.grid.activity] spec[verify session.summary.one]
    func testDuplicateAcrossBatchesWithdrawsTheWholeReadUntilResolved() async {
        let tasks = (0...SessionSummaryRequest.limit).map { task("row-\($0)") }
        var state = PoolState(tasks: tasks)
        var counts: [Int] = []
        let cache = SessionSummaryCache(read: { request in
            counts.append(request.tasks.count)
            return try self.data(request)
        }, wait: { _ in })
        cache.setVisible(Set(tasks.map(\.hostIdentity)), in: UUID())
        cache.update(local: true, features: features, state: state)
        await cache.refresh?.value
        XCTAssertEqual(counts, [32, 1])
        XCTAssertNotNil(cache.summary(tasks[0]))

        state.tasks.append(task(tasks[0].id, session: "other"))
        cache.update(local: true, features: features, state: state)
        XCTAssertNil(cache.refresh)
        XCTAssertNil(cache.summary(tasks[0]))
        XCTAssertNil(cache.summary(tasks[32]))

        state.tasks[state.tasks.count - 1].hostId = "away"
        cache.update(local: true, features: features, state: state)
        await cache.refresh?.value
        XCTAssertEqual(counts, [32, 1, 32, 1])
        XCTAssertNotNil(cache.summary(tasks[0]))
        XCTAssertNotNil(cache.summary(tasks[32]))
    }

    // spec[verify session.grid.activity] spec[verify session.summary.one]
    func testVisibleSurfacesShareBatchesWithoutPollingEachSession() async throws {
        var reads: [SessionSummaryRequest] = []
        let cache = SessionSummaryCache(read: { request in
            reads.append(request)
            return try self.data(request)
        }, wait: { _ in })
        let grid = UUID(), menu = UUID()
        let tasks = (0..<80).map { task("row-\($0)") }
        cache.setVisible(Set(tasks.prefix(33).map(\.id)), in: grid)
        cache.setVisible(Set(tasks[30...35].map(\.id)), in: menu)
        cache.update(local: true, features: features, tasks: tasks)
        await cache.refresh?.value
        XCTAssertEqual(reads.map(\.tasks.count), [32, 4])
        XCTAssertEqual(reads.flatMap { $0.tasks.map(\.taskID) }, tasks.prefix(36).map(\.id))
        XCTAssertNil(cache.summary(tasks[36]))
        XCTAssertEqual(SessionDisplay(tasks[0], summary: cache.summary(tasks[0])).title, "Check the build")
        XCTAssertEqual(cache.summary(tasks[0])?.chapter.title, "Check build row-0")
        cache.update(local: true, features: features, tasks: tasks)
        await cache.refresh?.value
        XCTAssertEqual(reads.count, 2)
        cache.setVisible([], in: grid)
        cache.update(local: true, features: features, tasks: tasks)
        XCTAssertNil(cache.summary(tasks[0]))
        await cache.refresh?.value
        XCTAssertEqual(reads.last?.tasks.count, 6)
        cache.setVisible([], in: menu)
        cache.update(local: true, features: features, tasks: tasks)
        XCTAssertNil(cache.summary(tasks[32]))
        XCTAssertNil(cache.refresh)
    }

    // spec[verify session.grid.activity] spec[verify session.grid.private]
    func testSearchBeforeTheFirstTitleArrivesOnlyRequestsTheRemainingMatch() async {
        let grid = UUID()
        let tasks = (0...SessionSummaryRequest.limit).map { task("row-\($0)") }
        let state = PoolState(tasks: tasks)
        var reads: [[String]] = []
        let cache = SessionSummaryCache(read: { request in
            reads.append(request.tasks.map(\.taskID))
            return try self.data(request)
        }, wait: { _ in })
        cache.setVisible(Set(tasks.dropFirst().map(\.hostIdentity)), in: grid, grid: .init(archived: false, filtering: false))
        cache.update(local: true, features: features, state: state)
        // The filter changes before the previous read can start.
        cache.setVisible([tasks[0].hostIdentity], in: grid, grid: .init(archived: false, filtering: true))
        cache.update(local: true, features: features, state: state)
        await cache.refresh?.value
        XCTAssertEqual(reads, [[tasks[0].id]])
        XCTAssertNotNil(cache.summary(tasks[0]))
        XCTAssertTrue(tasks.dropFirst().allSatisfy { cache.chapterTitle($0) == nil })
    }

    // spec[verify session.grid.activity]
    func testCorrectingATypoFindsOnlyTitlesAdmittedInThisGrid() async throws {
        let row = task("build", session: "native")
        let other = task("other")
        let state = PoolState(tasks: [row, other])
        let grid = UUID()
        let menu = UUID()
        var reads = 0
        var withdrawn = false
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            if withdrawn { return Data(#"{"host_id":"studio","sessions":[]}"#.utf8) }
            return try self.data(request)
        }, wait: { _ in })
        func show(_ visible: Set<String>, searching: Bool, archived: Bool = false) async {
            cache.setVisible(visible, in: grid, grid: .init(archived: archived, filtering: searching))
            cache.update(local: true, features: features, state: state)
            await cache.refresh?.value
        }
        cache.setVisible([other.id], in: menu)
        await show([row.id], searching: false)
        XCTAssertNotNil(cache.summary(row))
        cache.setVisible([], in: menu)
        await show([], searching: true)
        XCTAssertNil(cache.summary(row), "A filtered row does not need the turn or chapter body")
        XCTAssertNil(cache.chapterTitle(other))
        XCTAssertEqual(cache.chapterTitle(row), "Check build build")
        XCTAssertNil(cache.chapterTitle(task("build", session: "rebound")))
        await show([], searching: true)
        XCTAssertEqual(reads, 2, "Revalidate once on entering search, not on each keystroke")
        await show([row.id], searching: true)
        XCTAssertNotNil(cache.summary(row))
        withdrawn = true
        await show([], searching: true)
        XCTAssertNil(cache.chapterTitle(row))
        withdrawn = false
        await show([], searching: true)
        XCTAssertNil(cache.chapterTitle(row), "A withdrawn result must not return while hidden")
        await show([row.id], searching: false)
        await show([], searching: true, archived: true)
        XCTAssertNil(cache.chapterTitle(row))
    }

    func testTitleSearchIsBoundedAndEndsOnDetachDisconnectOrHostChange() async {
        let tasks = (0...SessionSummaryRequest.limit).map { task("row\($0)") }
        let grid = UUID()
        let other = DaemonFeatures(version: "fixture", features: ["history-session-summaries-v2"], host: "other")
        let cache = SessionSummaryCache(read: { try self.data($0) }, wait: { _ in })
        func update(_ visible: Set<String>, filtering: Bool) async {
            cache.setVisible(visible, in: grid, grid: .init(archived: false, filtering: filtering))
            cache.update(local: true, features: features, tasks: tasks)
            await cache.refresh?.value
        }
        for change in 0...3 {
            await update(Set(tasks.map(\.hostIdentity)), filtering: false)
            await update([], filtering: true)
            XCTAssertEqual(tasks.compactMap(cache.chapterTitle).count, SessionSummaryRequest.limit)
            XCTAssertTrue(tasks.compactMap(cache.summary).isEmpty)
            switch change {
            case 0:
                cache.setVisible([], in: grid)
                cache.update(local: true, features: features, tasks: tasks)
            case 1: cache.update(local: false, features: features, tasks: tasks)
            case 2: cache.update(local: true, features: other, tasks: tasks)
            default: await update([], filtering: false)
            }
            XCTAssertTrue(tasks.compactMap(cache.chapterTitle).isEmpty)
            cache.update(local: true, features: features, tasks: tasks)
            XCTAssertNil(cache.refresh)
        }
    }

    func testAnUnsupportedLegacyIdentifierOnlySkipsItsOwnRow() async {
        var requests: [SessionSummaryRequest] = []
        let cache = SessionSummaryCache(read: { request in
            requests.append(request)
            return try self.data(request)
        }, wait: { _ in })
        let rows = [task("build"), task("legacy", session: "unavailable/wrapper"), task("plans")]
        cache.setVisible(Set(rows.map(\.id)), in: UUID())
        cache.update(local: true, features: features, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(requests.map { $0.tasks.map(\.taskID) }, [["build", "plans"]])
        XCTAssertNil(cache.summary(rows[1]))
        XCTAssertNotNil(cache.summary(rows[2]))
    }

    func testRevalidatesOnFocusChangeOrCompletionAndClearsOnFailureOrDisconnect() async {
        var count = 0
        let cache = SessionSummaryCache(read: { request in
            count += 1
            if count == 2 { throw CocoaError(.fileReadCorruptFile) }
            return try self.data(request, pending: true)
        }, wait: { _ in })
        let row = task("build")
        cache.setVisible([row.id], in: UUID())
        cache.update(local: true, features: features, tasks: [row])
        await cache.refresh?.value
        XCTAssertEqual(count, 1, "A pending range alone must not poll")
        XCTAssertNotNil(cache.summary(row))
        cache.update(local: true, features: features, tasks: [row], force: true)
        await cache.refresh?.value
        XCTAssertEqual(count, 2)
        XCTAssertNil(cache.summary(row))
        cache.update(local: true, features: features, tasks: [task("build", updated: 3)])
        await cache.refresh?.value
        XCTAssertEqual(count, 2, "A working timestamp tick should not start the CLI")
        cache.update(local: true, features: features, tasks: [task("build", updated: 24)])
        await cache.refresh?.value
        XCTAssertEqual(count, 3)
        XCTAssertNotNil(cache.summary(row))
        cache.update(local: false, features: features, tasks: [row])
        XCTAssertNil(cache.summary(row))
        XCTAssertNil(cache.refresh)
        cache.update(local: true, features: nil, tasks: [row])
        XCTAssertNil(cache.refresh)
    }

    func testSameWrapperDropsOriginalAndLateRepliesAcrossNativeSwitchAndReturn() async throws {
        let original = task("build", session: "same-wrapper")
        var empty = original
        empty.facets.removeValue(forKey: "vapor.native_session")
        var other = original
        other.facets["vapor.native_session"] = .object([
            "provider": .string("codex"), "id": .string("22222222-2222-2222-2222-222222222222")
        ])
        for next in [empty, other] {
            var count = 0
            var switchSource: (() -> Void)?
            let cache = SessionSummaryCache(read: { request in
                count += 1
                if count == 2 { switchSource?() }
                return try self.data(request, pending: count < 3, preview: count < 3)
            }, wait: { _ in })
            cache.setVisible([original.id], in: UUID())
            switchSource = { [weak cache] in
                XCTAssertNotNil(cache?.summary(original)?.pendingTurn)
                XCTAssertNil(cache?.summary(next))
                cache?.update(local: true, features: self.features, tasks: [next])
                XCTAssertNil(cache?.summary(original))
                XCTAssertNil(cache?.summary(next))
                cache?.update(local: true, features: self.features, tasks: [original])
                XCTAssertNil(cache?.summary(original), "Returning to the first conversation requires a new read")
            }
            cache.update(local: true, features: features, tasks: [original])
            let first = cache.refresh
            await first?.value
            XCTAssertTrue(first?.isCancelled == true)
            await cache.refresh?.value
            XCTAssertEqual(count, 3)
            XCTAssertNotNil(cache.summary(original))
            XCTAssertNil(cache.summary(original)?.pendingTurn)
            XCTAssertNil(cache.summary(next))
        }
    }

    func testReboundWrapperAndLateReplyCannotRepopulateAnotherHost() async {
        let row = task("build")
        let other = task("build", session: "new")
        var switchDestination: ((SessionSummaryRequest) -> Void)?
        let cache = SessionSummaryCache(read: { request in
            let data = try self.data(request)
            switchDestination?(request)
            return data
        }, wait: { _ in })
        cache.setVisible([row.id], in: UUID())
        var lateReplies = 0
        switchDestination = { [weak cache] request in
            lateReplies += 1
            if request.tasks.first?.sessionID == nil {
                cache?.update(local: true, features: self.features, tasks: [other])
            } else {
                cache?.update(local: false, features: nil, tasks: [])
            }
        }
        cache.update(local: true, features: features, tasks: [row])
        await cache.refresh?.value
        await cache.refresh?.value
        XCTAssertEqual(lateReplies, 2)
        XCTAssertNil(cache.summary(row))
        XCTAssertNil(cache.summary(other))
    }

    // spec[verify summary.pending.original]
    // spec[verify summary.pending.original]
    func testAReplyAfterThePreviewDeadlineKeepsOnlyThePublishedPair() async {
        let row = task("build")
        var clock = ContinuousClock.now
        var reads = 0
        var inspect: (() -> Void)?
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            if reads == 1 { clock = clock.advanced(by: .seconds(4)) }
            else { inspect?() }
            return try self.data(request, pending: reads == 1, preview: reads == 1)
        }, wait: { _ in }, now: { clock })
        inspect = { [weak cache] in
            XCTAssertNil(cache?.summary(row)?.pendingTurn)
            XCTAssertEqual(cache?.summary(row)?.latest.turn, 3)
        }
        cache.setVisible([row.id], in: UUID())
        cache.update(local: true, features: features, tasks: [row])
        await cache.refresh?.value
        XCTAssertEqual(reads, 2)
        XCTAssertNil(cache.expiry)
        XCTAssertNil(cache.summary(row)?.pendingTurn)
        XCTAssertEqual(cache.summary(row)?.latest.turn, 3)
        XCTAssertEqual(cache.chapterTitle(row), "Check build build")
    }

    func testAStalledReadCannotKeepAnOriginalAliveOrRestoreIt() async {
        let row = task("build")
        var clock = ContinuousClock.now
        var reads = 0
        var inspect: (() async -> Void)?
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            if reads == 2 { await inspect?() }
            return try self.data(request, pending: reads < 3, preview: reads < 3)
        }, wait: { _ in }, now: { clock }, sleepUntil: { deadline in clock = deadline })
        inspect = { [weak cache] in
            await cache?.expiry?.value
            XCTAssertNil(cache?.summary(row)?.pendingTurn)
            XCTAssertEqual(cache?.summary(row)?.latest.turn, 3)
            clock = clock.advanced(by: .seconds(5))
        }
        cache.setVisible([row.id], in: UUID())
        cache.update(local: true, features: features, tasks: [row])
        await cache.refresh?.value
        XCTAssertEqual(reads, 3)
        XCTAssertNil(cache.expiry)
        XCTAssertNil(cache.summary(row)?.pendingTurn)
        XCTAssertEqual(cache.summary(row)?.latest.turn, 3)
    }

    func testExpiredOriginalIsHiddenEvenBeforeTheTimerCanRun() async {
        let row = task("build")
        var clock = ContinuousClock.now
        var inspect: (() -> Void)?
        var reads = 0
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            if reads == 2 { inspect?() }
            return try self.data(request, pending: reads == 1, preview: reads == 1)
        }, wait: { _ in }, now: { clock })
        inspect = { [weak cache] in
            XCTAssertNotNil(cache?.summary(row)?.pendingTurn)
            clock = clock.advanced(by: .seconds(4))
            XCTAssertNil(cache?.summary(row)?.pendingTurn)
            XCTAssertEqual(cache?.summary(row)?.latest.turn, 3)
        }
        cache.setVisible([row.id], in: UUID())
        cache.update(local: true, features: features, tasks: [row])
        await cache.refresh?.value
        XCTAssertEqual(reads, 2)
        XCTAssertNil(cache.expiry)
    }

    private func watch(_ rows: [TaskRecord], in cache: SessionSummaryCache) -> SessionSummaryCache.MapWatch {
        let host = "studio"
        let watch = SessionSummaryCache.MapWatch(host: Data(host.utf8),
            selections: Set(rows.compactMap { SessionSummaryRequest.Selection($0, host: host) }))
        cache.mapWatch = watch
        return watch
    }

    // spec[verify session.grid.fallback]
    func testFirstRevealAndReturnCompareWithTheActualMapReadEvenAfterEviction() async throws {
        for outcome in ["unchanged", "withdrawn", "replaced", "offline"] {
            let row = task("build")
            let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [row], features: features, local: true, visible: []))
            let original = try data(batch)
            let surface = UUID()
            var returned = false
            let cache = SessionSummaryCache(read: { request in
                guard returned else { return original }
                switch outcome {
                case "withdrawn": return Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
                case "replaced":
                    return Data(String(decoding: original, as: UTF8.self)
                        .replacingOccurrences(of: "Tested the packages.", with: "A corrected result.").utf8)
                case "offline": throw URLError(.notConnectedToInternet)
                default: return original
                }
            }, wait: { _ in })
            let observation = watch([row], in: cache)
            defer { withExtendedLifetime(observation) {} }
            cache.observeMapRead(batch, try batch.read(original))
            let initial = cache.digestRevision
            cache.setVisible([row.id], in: surface)
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertNotNil(cache.summary(row))
            cache.setVisible([], in: surface)
            cache.update(local: true, features: features, tasks: [row])
            XCTAssertNil(cache.summary(row))
            XCTAssertEqual(cache.digestRevision, initial)
            returned = true
            cache.setVisible([row.id], in: surface)
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertEqual(cache.digestRevision == initial, outcome == "unchanged", outcome)
            if outcome == "replaced" { XCTAssertEqual(cache.summary(row)?.chapter.summary, "A corrected result.") }
            if outcome == "withdrawn" || outcome == "offline" { XCTAssertNil(cache.summary(row)) }
        }
    }

    // spec[verify summary.reader.recovery] spec[verify summary.final.fallback]
    func testANewVisibleReplyMissingAtOpenGetsOneFocusedCheckBeforeTheOrdinaryRead() async throws {
        for available in [false, true] {
            var clock = ContinuousClock.now
            let rows = [task("build", session: "first"), task("docs", session: "second", state: .idle),
                        task("hidden", session: "third")]
            var calls: [[String]] = []
            let cache = SessionSummaryCache(read: { request in
                calls.append(request.tasks.map(\.taskID))
                return try self.data(request, replies: ["docs"], omitting: calls.count > 1 && available ? [] : ["docs"])
            }, wait: { _ in }, now: { clock })
            cache.setVisible(["build", "docs"], in: UUID())
            cache.update(local: true, features: localReplies, tasks: rows)
            await cache.refresh?.value
            XCTAssertNotNil(cache.summary(rows[0]))
            XCTAssertNil(cache.summary(rows[1]))
            clock = clock.advanced(by: .seconds(2))
            cache.recheckIfDue { false }
            await cache.refresh?.value
            XCTAssertEqual(calls.count, 1)
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(calls, [["build", "docs"], ["docs"]])
            XCTAssertEqual(cache.summary(rows[1])?.replyExcerpt, available ? "The package passed." : nil)
            XCTAssertNotNil(cache.summary(rows[0]))
            XCTAssertNil(cache.summary(rows[2]))
            clock = clock.advanced(by: .seconds(17))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(calls.count, 2)
            clock = clock.advanced(by: .seconds(1))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(calls, [["build", "docs"], ["docs"], ["build", "docs"]])
            clock = clock.advanced(by: .seconds(2))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(calls.count, 3)
        }
    }

    // spec[verify summary.reader.recovery]
    func testOpeningAnotherSurfaceBeforeTheFirstReadKeepsVisibleMissesEligible() async throws {
        var clock = ContinuousClock.now
        let rows = [task("build", session: "first"), task("docs", session: "second"),
                    task("hidden", session: "third")]
        var calls: [[String]] = []
        let cache = SessionSummaryCache(read: { request in
            calls.append(request.tasks.map(\.taskID))
            return try self.data(request, replies: ["build"], omitting: calls.count == 1 ? ["build"] : [])
        }, wait: { _ in }, now: { clock })
        let grid = UUID()
        cache.setVisible(["build", "hidden"], in: grid)
        cache.update(local: true, features: localReplies, tasks: rows)
        // Before the delayed read starts, the grid scrolls and a second
        // surface supplies another row. Only build stayed on screen.
        cache.setVisible(["build"], in: grid)
        cache.setVisible(["docs"], in: UUID())
        cache.update(local: true, features: localReplies, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(calls, [["build", "docs"]])
        XCTAssertNil(cache.summary(rows[0]))
        XCTAssertNotNil(cache.summary(rows[1]))
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(calls, [["build", "docs"], ["build"]])
        XCTAssertEqual(cache.summary(rows[0])?.replyExcerpt, "The package passed.")
        XCTAssertNotNil(cache.summary(rows[1]))
        XCTAssertNil(cache.summary(rows[2]))
    }

    func testAnInitialMissCannotFollowAHiddenOrReboundConversation() async {
        var clock = ContinuousClock.now
        var calls: [[String]] = []
        let cache = SessionSummaryCache(read: { request in
            calls.append(request.tasks.compactMap(\.sessionID))
            return Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
        }, wait: { _ in }, now: { clock })
        let viewport = UUID()
        cache.setVisible(["build"], in: viewport)
        cache.update(local: true, features: localReplies, tasks: [task("build", session: "first")])
        await cache.refresh?.value
        let next = task("build", session: "second")
        cache.update(local: true, features: localReplies, tasks: [next])
        await cache.refresh?.value
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(calls, [["first"], ["second"], ["second"]])
        cache.update(local: true, features: localReplies, tasks: [task("build", session: "third")])
        await cache.refresh?.value
        cache.setVisible([], in: viewport)
        cache.update(local: true, features: localReplies, tasks: [next])
        clock = clock.advanced(by: .seconds(3))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(calls.last, ["third"])
        XCTAssertEqual(calls.count, 4)
    }

    // spec[ref summary.reader.recovery]
    func testOnlySuccessfulReadsWithReplyAccessCanScheduleTheInitialCheck() async {
        let empty = Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
        let invalid = Data(#"{"host_id":"unexpected","sessions":[]}"#.utf8)
        for (features, data, force) in [(self.features, empty, false), (localReplies, invalid, false), (localReplies, empty, true)] {
            var clock = ContinuousClock.now
            var calls = 0
            let cache = SessionSummaryCache(read: { _ in
                calls += 1
                return data
            }, wait: { _ in }, now: { clock })
            let row = task("build", session: "pane")
            cache.setVisible(["build"], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            if force {
                cache.update(local: true, features: features, tasks: [row], force: true)
                await cache.refresh?.value
            }
            clock = clock.advanced(by: .seconds(2))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(calls, force ? 2 : 1)
            XCTAssertNil(cache.summary(row))
            clock = clock.advanced(by: .seconds(18))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(calls, force ? 3 : 2)
        }
    }

    // spec[ref summary.reader.recovery]
    func testMovingTheGridAsAMissingReplyComesDueKeepsTheFullDeadline() async {
        for startCheck in [false, true] {
            var clock = ContinuousClock.now
            let rows = ["steady", "late", "new"].map { task($0, session: $0, state: .idle) }
            var reads: [[String]] = []
            let cache = SessionSummaryCache(read: { request in
                reads.append(request.tasks.map(\.taskID))
                return try self.data(request, replies: request.replyIDs, omitting: reads.count == 1 ? ["late"] : [])
            }, wait: { _ in }, now: { clock })
            let grid = UUID()
            cache.setVisible(["steady", "late"], in: grid)
            cache.update(local: true, features: localReplies, tasks: rows)
            await cache.refresh?.value
            clock = clock.advanced(by: .seconds(2))
            // Change the viewport just before the clock fires or during
            // the delay between the clock tick and the actual request.
            if startCheck { cache.recheckIfDue { true } }
            cache.setVisible(Set(rows.map(\.id)), in: grid)
            cache.update(local: true, features: localReplies, tasks: rows)
            await cache.refresh?.value
            XCTAssertEqual(reads, [["steady", "late"], ["late", "new"]])
            XCTAssertEqual(rows.compactMap { cache.summary($0)?.replyExcerpt }.count, 3)
            clock = clock.advanced(by: .seconds(18))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads.count, 3)
            XCTAssertEqual(reads.last, ["steady", "late", "new"])
        }
    }

    func testFirstMissesAcrossBatchesLeaveTheOtherRepliesAlone() async {
        var clock = ContinuousClock.now
        var calls: [[String]] = []
        let rows = (0..<35).map { task("job\($0)", session: "pane\($0)", state: .idle) }
        let missing: Set<String> = ["job0", "job34"]
        let cache = SessionSummaryCache(read: { request in
            calls.append(request.tasks.map(\.taskID))
            return try self.data(request, replies: missing, omitting: calls.count <= 2 ? missing : [])
        }, wait: { _ in }, now: { clock })
        cache.setVisible(Set(rows.map(\.id)), in: UUID())
        cache.update(local: true, features: localReplies, tasks: rows)
        await cache.refresh?.value
        XCTAssertEqual(calls.map(\.count), [32, 3])
        XCTAssertEqual(rows.compactMap(cache.summary).count, 33)
        clock = clock.advanced(by: .seconds(2))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(calls.dropFirst(2).flatMap { $0 }, ["job0", "job34"])
        XCTAssertEqual(rows.compactMap(cache.summary).count, 35)
        for row in rows where missing.contains(row.id) {
            XCTAssertEqual(cache.summary(row)?.replyExcerpt, "The package passed.")
        }
    }

    // spec[verify session.grid.activity] spec[verify session.summary.generated+2]
    func testStationaryVisibleRowsFindPublicationAfterAnEmptyBatch() async {
        var clock = ContinuousClock.now
        var reads: [[String]] = []
        let rows = [task("build"), task("docs"), task("offscreen")]
        let cache = SessionSummaryCache(read: { request in
            reads.append(request.tasks.map(\.taskID))
            if reads.count == 1 { return Data(#"{"host_id":"studio","sessions":[]}"#.utf8) }
            return try self.data(request)
        }, wait: { _ in }, now: { clock })
        let observation = watch(rows, in: cache)
        defer { withExtendedLifetime(observation) {} }
        cache.setVisible(["build", "docs"], in: UUID())
        cache.setVisible(["docs"], in: UUID())
        cache.update(local: true, features: features, tasks: rows)
        await cache.refresh?.value
        XCTAssertNil(cache.summary(rows[0]))

        let beforePublication = cache.digestRevision
        clock = clock.advanced(by: .seconds(19))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads.count, 1)
        clock = clock.advanced(by: .seconds(1))
        cache.recheckIfDue { true }
        await cache.refresh?.value
        XCTAssertEqual(reads, [["build", "docs"], ["build", "docs"]])
        let display = SessionDisplay(rows[0], summary: cache.summary(rows[0]))
        XCTAssertEqual(display.title, "Check the build")
        XCTAssertEqual(cache.summary(rows[0])?.chapter.title, "Check build build")
        XCTAssertNotEqual(cache.digestRevision, beforePublication)
        XCTAssertEqual(display.latestTurn, "The packages passed.")
        XCTAssertNil(cache.summary(rows[2]))
    }

    // spec[verify session.summary.generated+2] spec[verify session.grid.activity]
    func testAVisibleChapterMissingFromOneSuccessfulReadGetsOneEarlyForegroundCheck() async {
        for published in [false, true] {
            var clock = ContinuousClock.now
            let row = task("build")
            var reads = 0
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                if reads == 1 { return try self.data(request) }
                if reads >= 3, published { return try self.data(request, latest: 4) }
                return Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
            }, wait: { _ in }, now: { clock })
            cache.setVisible([row.id], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertEqual(cache.summary(row)?.latest.turn, 3)

            clock = clock.advanced(by: .seconds(20))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertNil(cache.summary(row))
            XCTAssertNil(cache.chapterTitle(row))
            clock = clock.advanced(by: .seconds(1))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            clock = clock.advanced(by: .seconds(1))
            cache.recheckIfDue { false }
            await cache.refresh?.value
            XCTAssertEqual(reads, 2)
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads, 3)
            XCTAssertEqual(cache.summary(row)?.latest.turn, published ? 4 : nil)
            clock = clock.advanced(by: .seconds(19))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads, 3)
            clock = clock.advanced(by: .seconds(1))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads, 4)
        }
    }

    func testAnEarlyCheckCannotChainAcrossRowsOrRetryAnInvalidBatch() async {
        for invalid in [false, true] {
            var clock = ContinuousClock.now
            let rows = [task("build"), task("docs")]
            var reads = 0
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                let data = try self.data(request)
                if reads == 1 { return data }
                if invalid { return Data(#"{"host_id":"other","sessions":[]}"#.utf8) }
                var reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let sessions = try XCTUnwrap(reply["sessions"] as? [[String: Any]])
                let visible = reads.isMultiple(of: 2) ? "build" : "docs"
                reply["sessions"] = sessions.filter { $0["task_id"] as? String == visible }
                return try JSONSerialization.data(withJSONObject: reply)
            }, wait: { _ in }, now: { clock })
            cache.setVisible(["build", "docs"], in: UUID())
            cache.update(local: true, features: features, tasks: rows)
            await cache.refresh?.value
            for seconds in [20, 2, 2] {
                clock = clock.advanced(by: .seconds(seconds))
                cache.recheckIfDue { true }
                await cache.refresh?.value
            }
            XCTAssertEqual(reads, invalid ? 2 : 3)
            XCTAssertNil(cache.summary(rows[0]))
            XCTAssertEqual(cache.summary(rows[1])?.latest.turn, invalid ? nil : 3)
        }
    }

    // spec[verify summary.pending.original] spec[verify session.summary.one]
    func testStationaryChapterDisappearsWhenTheHostWithdrawsIt() async {
        for preview in [false, true] {
            var clock = ContinuousClock.now
            let row = task("build")
            var reads = 0
            var inspect: (() -> Void)?
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                if reads == 1 { return try self.data(request, pending: true) }
                if preview, reads == 2 { return try self.data(request, pending: true, preview: true) }
                inspect?()
                return Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
            }, wait: { _ in }, now: { clock })
            inspect = { [weak cache] in
                let display = SessionDisplay(row, summary: cache?.summary(row))
                XCTAssertEqual(display.showingPreview, preview)
                if preview { XCTAssertTrue(display.status?.contains("One package") == true) }
            }
            let observation = watch([row], in: cache)
            defer { withExtendedLifetime(observation) {} }
            cache.setVisible([row.id], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(cache.summary(row)?.chapter.summary, "Tested the packages.")
            let beforeWithdrawal = cache.digestRevision
            clock = clock.advanced(by: .seconds(20))
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(reads, preview ? 3 : 2)
            XCTAssertNotEqual(cache.digestRevision, beforeWithdrawal)
            XCTAssertNil(cache.summary(row))
            XCTAssertNil(cache.chapterTitle(row))
            XCTAssertNil(cache.expiry)
        }
    }

    func testInactiveHiddenAndRemoteRowsNeverStartAScheduledRead() async {
        for scope in ["inactive", "hidden", "search", "relay"] {
            var clock = ContinuousClock.now
            var reads = 0
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                return try self.data(request)
            }, wait: { _ in }, now: { clock })
            let rows = [task("build")]
            let grid = UUID()
            cache.setVisible(["build"], in: grid, grid: .init(archived: false, filtering: false))
            cache.update(local: true, features: features, tasks: rows)
            await cache.refresh?.value
            if scope == "hidden" || scope == "search" {
                cache.setVisible([], in: grid, grid: .init(archived: false, filtering: scope == "search"))
            }
            cache.update(local: scope != "relay", features: features, tasks: rows)
            await cache.refresh?.value
            let baseline = reads
            clock = clock.advanced(by: .seconds(30))
            cache.recheckIfDue { scope != "inactive" }
            await cache.refresh?.value
            XCTAssertEqual(reads, baseline, scope)
            if scope == "inactive" {
                cache.recheckIfDue { true }
                await cache.refresh?.value
                XCTAssertEqual(reads, baseline + 1)
            }
        }
    }

    func testScheduledReadCannotOverlapOrRestoreAnOriginalAfterReattachment() async {
        let row = task("build", session: "first")
        let replacement = task("build", session: "second")
        var reads = 0
        var clock = ContinuousClock.now
        var rebind: (() -> Void)?
        let cache = SessionSummaryCache(read: { request in
            reads += 1
            if reads == 2 {
                rebind?()
                return try self.data(request, pending: true, preview: true)
            }
            return try self.data(request)
        }, wait: { _ in }, now: { clock })
        rebind = { [weak cache] in
            clock = clock.advanced(by: .seconds(30))
            cache?.recheckIfDue { true }
            XCTAssertFalse(Task.isCancelled)
            cache?.update(local: true, features: self.features, tasks: [replacement])
            XCTAssertNil(cache?.summary(row))
            XCTAssertNil(cache?.summary(replacement))
        }
        cache.setVisible([row.id], in: UUID())
        cache.update(local: true, features: features, tasks: [row])
        await cache.refresh?.value
        clock = clock.advanced(by: .seconds(20))
        cache.recheckIfDue { true }
        let delayed = cache.refresh
        await delayed?.value
        await cache.refresh?.value
        XCTAssertTrue(delayed?.isCancelled == true)
        XCTAssertEqual(reads, 3)
        XCTAssertNil(cache.summary(row))
        XCTAssertNil(cache.summary(replacement)?.pendingTurn)
        XCTAssertEqual(cache.summary(replacement)?.latest.turn, 3)
    }

    func testScheduledReadStopsIfVaporLeavesTheForegroundDuringDebounceOrBetweenBatches() async {
        let rows = (1...33).map { task("row-\($0)") }
        for duringDebounce in [true, false] {
            var clock = ContinuousClock.now
            var active = true
            var scheduled = false
            var reads = 0
            let cache = SessionSummaryCache(read: { _ in
                reads += 1
                if scheduled { active = false }
                return Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
            }, wait: { _ in
                if scheduled && duringDebounce { active = false }
            }, now: { clock })
            cache.setVisible(Set(rows.map(\.id)), in: UUID())
            cache.update(local: true, features: features, tasks: rows)
            await cache.refresh?.value
            XCTAssertEqual(reads, 2)
            scheduled = true
            clock = clock.advanced(by: .seconds(20))
            cache.recheckIfDue { active }
            await cache.refresh?.value
            XCTAssertEqual(reads, duringDebounce ? 2 : 3)
        }
    }

    // spec[verify session.summary.generated+2] spec[verify summary.pending.original]
    func testPublicationAfterTheOriginalIsWithdrawnWithoutATaskChange() async {
        let row = task("build")
        for indexed in [false, true] {
            var reads = 0
            var inspect: (() -> Void)?
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                if reads == 3 {
                    inspect?()
                    return try self.data(request, latest: 4)
                }
                return try self.data(request, pending: true, preview: reads == 1, latest: indexed ? 4 : 3, indexed: indexed)
            }, wait: { _ in })
            inspect = { [weak cache] in
                XCTAssertNil(cache?.expiry)
                XCTAssertNil(cache?.summary(row)?.pendingTurn)
                XCTAssertEqual(cache?.summary(row)?.pendingFrom, 4)
            }
            cache.setVisible([row.id], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertEqual(reads, 3)
            XCTAssertEqual(cache.summary(row)?.latest.turn, 4)
            XCTAssertEqual(cache.summary(row)?.hasDigest, true)
            XCTAssertNil(cache.summary(row)?.pendingFrom)
            XCTAssertNil(cache.summary(row)?.pendingTurn)
        }
    }

    func testOnlyTheWitnessedPendingTurnAllowsOnePublicationReadWithinBudget() async {
        let row = task("build")
        for previewCount in [0, 1, 14, 15] {
            var reads = 0
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                // Even a repeated original from the final read cannot renew the preview.
                return try self.data(request, pending: true, preview: reads != previewCount + 1)
            }, wait: { _ in })
            cache.setVisible([row.id], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertEqual(reads, previewCount == 0 ? 1 : min(previewCount + 2, 16))
            XCTAssertNil(cache.expiry)
            XCTAssertNil(cache.summary(row)?.pendingTurn)
        }
    }

    // spec[verify summary.reader.recovery] spec[verify summary.final.fallback]
    func testFirstPreviewCanBecomeItsOwnReplyJustBeforePublication() async throws {
        let task = task("proof", session: "pane", state: .idle)
        for mode in ["published", "repeated", "changed", "unrelated", "missing", "invalid", "expired", "withheld"] {
            var now = ContinuousClock.now
            var calls = 0
            let cache = SessionSummaryCache(read: { request in
                calls += 1
                let item = try XCTUnwrap(request.tasks.first)
                XCTAssertEqual(request.replyIDs, [task.id])
                let preview = calls == 1 || (mode == "repeated" && calls == 3)
                let generated = calls == 3 && !preview
                let exchange = mode == "changed" && calls > 1 ? "new" : "first"
                let body = generated ? "Signed and ready." : "Turn 1 completed."
                var row: [String: Any] = [
                    "task_id": item.taskID, "session_id": try XCTUnwrap(item.sessionID),
                    "trail_session_id": try XCTUnwrap(item.trailID),
                    "source": generated ? "supplied_digests" : "indexed_activity",
                    "chapter": ["first_turn": 1, "last_turn": 1, "summary": body],
                    "latest_turn": ["turn": 1, "exchange_id": exchange, "summary": body]
                ]
                if preview {
                    row["pending_from"] = 1
                    row["pending_turn"] = ["turn": 1, "exchange_id": mode == "unrelated" ? "other" : exchange,
                                           "request": "Sign?", "response": "I signed."]
                } else if !generated && mode != "withheld" {
                    row["reply_excerpt"] = ["turn": 1, "exchange_id": exchange, "summary": "I signed."]
                }
                if mode == "expired" && calls == 1 { now += .seconds(5) }
                let host = mode == "invalid" && calls == 2 ? "different" : request.hostID
                let rows = mode == "missing" && calls == 2 ? [] : [row]
                return try JSONSerialization.data(withJSONObject: ["host_id": host, "sessions": rows])
            }, wait: { delta in now += delta }, now: { now })
            cache.setVisible([task.hostIdentity], in: UUID(), reading: true)
            cache.update(local: true, features: localReplies, tasks: [task])
            await cache.refresh?.value
            let follows = ["published", "repeated", "expired"].contains(mode)
            XCTAssertEqual(calls, follows ? 3 : 2, mode)
            XCTAssertEqual(cache.summary(task)?.hasDigest ?? false, follows && mode != "repeated", mode)
            XCTAssertNil(cache.summary(task)?.pendingTurn)
            XCTAssertNil(cache.expiry)
            let count = calls
            now += .seconds(2)
            cache.recheckIfDue { true }
            await cache.refresh?.value
            XCTAssertEqual(calls, count, mode)
        }
    }

    func testPublicationReadStopsAtWithdrawalFailureOrChangedReceipt() async {
        let row = task("build")
        for replacement in 0..<4 {
            var reads = 0
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                if reads == 1 { return try self.data(request, pending: true, preview: true) }
                switch replacement {
                case 0: throw CancellationError()
                case 1: return Data(#"{"host_id":"studio","sessions":[]}"#.utf8)
                case 2: return try self.data(request, pending: true, exchange: "other")
                default: return try self.data(request, pending: true, indexed: true)
                }
            }, wait: { _ in })
            cache.setVisible([row.id], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertEqual(reads, 2)
            XCTAssertNil(cache.summary(row)?.pendingTurn)
            if replacement < 2 { XCTAssertNil(cache.summary(row)) }
        }
    }

    func testLatePublicationCannotCrossAnAccessOrHostChange() async {
        let row = task("build")
        let other = DaemonFeatures(version: "fixture", features: ["history-session-summaries-v2"], host: "other")
        for disconnect in [true, false] {
            var move: (() -> Void)?
            var reads = 0
            let cache = SessionSummaryCache(read: { request in
                reads += 1
                if reads == 3 {
                    move?()
                    return try self.data(request, latest: 4)
                }
                return try self.data(request, pending: reads < 3, preview: reads == 1)
            }, wait: { _ in })
            move = { [weak cache] in
                cache?.update(local: !disconnect, features: other, tasks: [row])
                XCTAssertNil(cache?.summary(row))
            }
            cache.setVisible([row.id], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            let first = cache.refresh
            await first?.value
            await cache.refresh?.value
            XCTAssertTrue(first?.isCancelled == true)
            XCTAssertEqual(reads, disconnect ? 3 : 4)
            XCTAssertEqual(cache.summary(row)?.hostID, disconnect ? nil : "other")
            XCTAssertEqual(cache.summary(row)?.latest.turn, disconnect ? nil : 3)
        }
    }

    func testOnlyAnActiveOriginalRefreshesAndPreviewLifetimeIsBounded() async {
        let row = task("build")
        for completes in [true, false] {
            var count = 0
            let cache = SessionSummaryCache(read: { request in
                count += 1
                let preview = count == 1 || !completes
                return try self.data(request, pending: preview, preview: preview)
            }, wait: { _ in })
            cache.setVisible([row.id], in: UUID())
            cache.update(local: true, features: features, tasks: [row])
            await cache.refresh?.value
            XCTAssertEqual(count, completes ? 2 : 16)
            XCTAssertNil(cache.summary(row)?.pendingTurn)
            XCTAssertEqual(cache.summary(row)?.latest.turn, 3, "Expiring a preview must preserve the confirmed pair")
        }
    }
}
