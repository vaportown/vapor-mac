// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

@MainActor
final class SessionSummaryCacheTests: XCTestCase {
    private let features = DaemonFeatures(version: "fixture", features: ["history-session-summaries-v1"], host: "studio")

    // spec[verify summary.pending.accessible]
    func testTheChapterReaderDrawsTextInStaticCaptures() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let example = SnapshotRenderer.chapterExample()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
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

    private func task(_ id: String, session: String? = nil, updated: UInt64 = 2) -> TaskRecord {
        TaskRecord(id: id, prompt: "Check the build", title: "", provider: .codex, cwd: "/example",
                   project: "demo", rexSession: "shell", sessionId: session, state: .working, headline: "Reading files",
                   createdAtSecs: 1, updatedAtSecs: updated)
    }

    private func data(_ request: SessionSummaryRequest, pending: Bool = false, preview: Bool = false) throws -> Data {
        let rows: [[String: Any]] = request.tasks.map { id in
            var row: [String: Any] = [
                "task_id": id.taskID, "source": "supplied_digests",
                "chapter": ["first_turn": 1, "last_turn": 3, "title": "Check build \(id.taskID)", "summary": "Tested the packages."],
                "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": "The packages passed."]
            ]
            row["session_id"] = id.sessionID
            if pending { row["pending_from"] = 4 }
            if preview { row["pending_turn"] = ["turn": 4, "exchange_id": "e4", "request": "Check signatures", "response": "One package"] }
            return row
        }
        return try JSONSerialization.data(withJSONObject: ["host_id": request.hostID, "sessions": rows])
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
        XCTAssertEqual(SessionDisplay(tasks[0], summary: cache.summary(tasks[0])).title, "Check build row-0")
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

    // spec[verify session.grid.activity]
    func testCorrectingATypoFindsOnlyTitlesAdmittedInThisGrid() async throws {
        let row = task("build", session: "native")
        let other = task("other")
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
            cache.update(local: true, features: features, tasks: [row, other])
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
        let other = DaemonFeatures(version: "fixture", features: ["history-session-summaries-v1"], host: "other")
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
        let empty = task("build", session: "same-wrapper")
        var original = empty
        original.facets["vapor.native_session"] = .object([
            "provider": .string("codex"), "id": .string("11111111-1111-1111-1111-111111111111")
        ])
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
