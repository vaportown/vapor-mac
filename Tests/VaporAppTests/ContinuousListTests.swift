// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporUI
@testable import VaporApp
@testable import VaporMacCore

private actor HistoryPages {
    private(set) var requests: [String] = []
    private let cursor = SessionHistoryCursor(updatedAtSecs: "980", id: "row-20")

    func read(_ before: SessionHistoryCursor?) async throws -> SessionHistoryPage {
        requests.append(before?.id ?? "first")
        try await Task.sleep(for: .milliseconds(60))
        if before != nil, before != cursor { throw VaporClientError.invalidResponse }
        if requests.count == 2 { throw URLError(.networkConnectionLost) }
        let range = before == nil ? 1...20 : 21...40
        let rows = range.map { number in
            let subjects = ["Check the invoice preview", "Read the mobile sign-in flow", "Compare archived reports",
                            "Review the project settings", "Test the permission prompt"]
            return SessionHistoryRow(TaskRecord(id: "row-\(number)", prompt: "Verify this change on the test device.",
                                                title: "\(number). " + subjects[(number - 1) % subjects.count],
                                                provider: .codex, cwd: "/example", project: "Notebook", rexSession: "",
                                                state: .exited, headline: "Reviewed the sample project.",
                                                createdAtSecs: 1, updatedAtSecs: UInt64(1000 - number)))
        }
        return SessionHistoryPage(tasks: rows, nextCursor: before == nil ? cursor : nil)
    }
}

@MainActor
final class ContinuousListTests: XCTestCase {
    private func wait(in host: NSView, for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private func viewport(in host: NSView) -> VaporOverlayScrollView? {
        if let view = host as? VaporOverlayScrollView { return view }
        for child in host.subviews {
            if let view = viewport(in: child) { return view }
        }
        return nil
    }

    private func snapshot(_ name: String, in host: NSView) throws {
        guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let url = URL(fileURLWithPath: folder).appendingPathComponent("history-\(name).png")
        try SnapshotRenderer.writePNG(host, to: url, size: host.bounds.size)
    }

    // spec[verify ui.surfaces.shared]
    func testPromptHistoryAppendsFromTheSameCursorAfterAnInterruption() async throws {
        @MainActor final class Prompts {
            var cursors: [String?] = []
            func read(_ filter: ComposerHistoryFilter, _ cursor: String?) async throws -> ComposerHistoryPage {
                cursors.append(cursor)
                if cursors.count == 2 { throw URLError(.timedOut) }
                let range = cursor == nil ? 1...25 : 25...49
                let items = range.map {
                    ComposerHistoryItem(id: "prompt-\($0)", kind: .prompt, sessionID: "s", project: nil,
                                        startedAtSecs: 10, excerpt: "Review document \($0)")
                }
                return ComposerHistoryPage(items: items, nextCursor: cursor == nil ? "more" : nil,
                                           projects: [], usedVectors: false)
            }
        }

        let prompts = Prompts()
        let menus = VaporOverlayCoordinator()
        let view = VaporSmoothScrollView {
            VaporComposerHistory(records: [], menus: menus, slot: { _ in nil }, load: prompts.read)
        }.environment(menus).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 440, height: 480)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil }
        try await wait(in: host) { (self.viewport(in: host)?.documentView?.bounds.height ?? 0) > 800 }
        let scroll = try XCTUnwrap(viewport(in: host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        let first = document.bounds.height
        func end() {
            clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
        }
        XCTAssertEqual(prompts.cursors, [nil])
        end()
        try await wait(in: host) { prompts.cursors.count == 2 && document.bounds.height > first }
        end()
        let retry = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        try await wait(in: host) { document.bounds.height > 1.7 * first }
        XCTAssertGreaterThan(clip.bounds.minY, first - clip.bounds.height - 1)
        end()
        XCTAssertEqual(prompts.cursors, [nil, "more", "more"])
        XCTAssertTrue(viewport(in: host) === scroll)
    }

    func testASparseScanRejectsCursorsThatRepeatReverseOrAreMalformed() async throws {
        let first = SessionHistoryCursor(updatedAtSecs: "25", id: "b")
        for invalid in [first, .init(updatedAtSecs: "25", id: "c"),
                        .init(updatedAtSecs: "26", id: "a"), .init(updatedAtSecs: "024", id: "a")] {
            var reads = 0
            do {
                _ = try await SessionHistoryPage.scan(before: nil, fromDevice: nil, skips: 4) { before in
                    reads += 1
                    return SessionHistoryPage(tasks: [], nextCursor: before == nil ? first : invalid)
                } shouldSkip: { _ in true }
                XCTFail("Sparse history followed an invalid cursor")
            } catch VaporClientError.invalidResponse {
                XCTAssertEqual(reads, 2)
            }
        }
    }

    // spec[verify session.archive.list] spec[verify ui.surfaces.shared]
    func testEmptyHistoryWindowsCannotCarryACursorAcrossSources() async throws {
        @MainActor final class Sparse {
            var cursors: [String] = []

            func read(_ before: SessionHistoryCursor?) -> SessionHistoryPage {
                cursors.append(before?.id ?? "start")
                switch cursors.count {
                case 1: return SessionHistoryPage(tasks: [], nextCursor: .init(updatedAtSecs: "30", id: "mac"))
                case 2: return SessionHistoryPage(tasks: [], nextCursor: .init(updatedAtSecs: "20", id: "phone")).markedDeviceCopy()
                default: return SessionHistoryPage(tasks: [])
                }
            }
        }
        let source = Sparse()
        let view = VaporSessionHistoryView(hosts: [], hostID: "desk", requiresHost: true,
                                           load: { _, _, before in await source.read(before) }, close: {})
            .environment(\.accessibilityEnabled, true)
        let size = NSRect(x: 0, y: 0, width: 360, height: 400)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = size
        defer { window.contentView = nil }
        try await wait(in: host) { source.cursors.count >= 2 }
        let retry = try SnapshotRenderer.element(in: host, text: "Retry", enabled: true)
        XCTAssertEqual(source.cursors, ["start", "mac"])
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        try await wait(in: host) { source.cursors.count >= 3 }
        XCTAssertEqual(source.cursors, ["start", "mac", "start"])
    }

    // spec[verify session.archive.list] spec[verify ui.surfaces.shared]
    func testScrollRetryAndReturnPreserveTheVisibleRowsAtBothWidths() async throws {
        VaporFonts.register()
        for width in [360, 760] {
            let source = HistoryPages()
            let view = VaporSessionHistoryView(hosts: [], hostID: "desk", requiresHost: true,
                                               load: { _, _, before in try await source.read(before) },
                                               close: { XCTFail("Unexpected dismissal") })
                .environment(\.accessibilityEnabled, true)
            let size = NSRect(x: 0, y: 0, width: width, height: 520)
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            let window = NSWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
            window.contentView = host
            host.frame = size
            defer { window.contentView = nil }
            XCTAssertFalse(window.isVisible)

            try await wait(in: host) { (self.viewport(in: host)?.documentView?.bounds.height ?? 0) > 800 }
            let scroll = try XCTUnwrap(viewport(in: host))
            let clip = scroll.contentView
            let document = try XCTUnwrap(scroll.documentView)
            let firstHeight = document.bounds.height
            func move(to y: CGFloat) {
                clip.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(clip)
                host.layoutSubtreeIfNeeded()
            }

            try await Task.sleep(for: .milliseconds(100))
            let initial = await source.requests
            XCTAssertEqual(initial, ["first"], "Mounting the whole document must not drain the host")
            _ = try SnapshotRenderer.element(in: host, text: "1. Check the invoice preview", inScroll: true)
            try snapshot("start-\(width)", in: host)

            let edge = firstHeight - clip.bounds.height - 45
            move(to: edge)
            try await wait(in: host) { document.bounds.height > firstHeight + 5 }
            XCTAssertEqual(clip.bounds.minY, edge, accuracy: 1)
            move(to: document.bounds.height - clip.bounds.height)
            let retry = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
            try await Task.sleep(for: .milliseconds(100))
            let failed = await source.requests
            XCTAssertEqual(failed, ["first", "row-20"], "Only the retry control should repeat the failed read")
            try snapshot("retry-\(width)", in: host)

            XCTAssertTrue(retry.accessibilityPerformPress?() == true)
            try await wait(in: host) { document.bounds.height > 1.5 * firstHeight }
            XCTAssertTrue(viewport(in: host) === scroll)
            XCTAssertGreaterThan(clip.bounds.minY, edge - 5)
            move(to: firstHeight - 100)
            let reading = clip.bounds.minY
            let row = try SnapshotRenderer.element(in: host, text: "21. Check the invoice preview", inScroll: true)
            try snapshot("continued-\(width)", in: host)
            XCTAssertTrue(row.accessibilityPerformPress?() == true)
            let back = try SnapshotRenderer.element(in: host, text: "Back to results", enabled: true)
            XCTAssertTrue(back.accessibilityPerformPress?() == true)
            _ = try SnapshotRenderer.element(in: host, text: "21. Check the invoice preview", inScroll: true)
            XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1)
            try snapshot("return-\(width)", in: host)

            move(to: document.bounds.height - clip.bounds.height)
            _ = try SnapshotRenderer.element(in: host, text: "40. Test the permission prompt", inScroll: true)
            move(to: 0)
            _ = try SnapshotRenderer.element(in: host, text: "1. Check the invoice preview", inScroll: true)
            let complete = await source.requests
            XCTAssertEqual(complete, ["first", "row-20", "row-20"])
        }
    }
}
