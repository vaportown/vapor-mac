// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
final class SmoothScrollLayoutTests: XCTestCase {
    func testWindowedPreviewsKeepOnlyTheViewportAndItsNeighbours() {
        func range(_ y: CGFloat, rows: Int = 2_000) -> Range<Int> {
            VaporRowWindow.rows(rows, height: 416, clip: CGRect(x: 0, y: y, width: 350, height: 832))
        }
        XCTAssertEqual(range(-900), 0..<1)
        XCTAssertEqual(range(-2_000), 0..<0)
        XCTAssertEqual(range(0), 0..<3)
        XCTAssertEqual(range(1), 0..<4)
        XCTAssertEqual(range(416 * 900), 899..<903)
        XCTAssertEqual(range(416 * 1_998), 1_997..<2_000)
        XCTAssertEqual(range(416 * 2_010), 2_000..<2_000)
        XCTAssertEqual(range(0, rows: 0), 0..<0)
        XCTAssertEqual(range(0, rows: 1), 0..<1)
        XCTAssertEqual(range(416 * 2, rows: 4), 1..<4)
        XCTAssertEqual(range(416 * 2, rows: 8), 1..<5)
    }

    func testHistoryRefreshesOnChangedSourceOrPrompts() {
        func request(host: String = "café", wrapper: String = "s", provider: ProviderKind = .codex,
                     account: String = "café", prompt: String = "Review café",
                     project: String = "app", created: UInt64 = 1,
                     query: String = "", limit: Int = 25) -> VaporComposerHistory.DeviceRequest {
            var filter = ComposerHistoryFilter()
            filter.query = query
            let task = TaskRecord(id: "same", prompt: prompt, title: "", provider: provider, cwd: "/work/app",
                                  project: project, rexSession: "app", accountId: account, sessionId: wrapper,
                                  state: .working, headline: "Reading files", createdAtSecs: created,
                                  updatedAtSecs: 9, hostId: host)
            return .init(filter: filter, records: [task], limit: limit)
        }
        let original = request()
        XCTAssertNotEqual(original, request(host: "cafe\u{301}"))
        XCTAssertNotEqual(original, request(wrapper: "next"))
        XCTAssertNotEqual(original, request(provider: .claude))
        XCTAssertNotEqual(original, request(account: "cafe\u{301}"))
        XCTAssertNotEqual(original, request(prompt: ""))
        XCTAssertNotEqual(original, request(prompt: "Review cafe\u{301}"))
        XCTAssertNotEqual(original, request(project: "next"))
        XCTAssertNotEqual(original, request(created: 2))
        XCTAssertNotEqual(original, request(query: "review"))
        XCTAssertNotEqual(original, request(limit: 50))
    }

    func testOpenHistoryReadsTheHostAgainAfterReconnect() async {
        @MainActor final class Connection: ObservableObject {
            @Published var connected = false
            var reads = 0

            func read(_ filter: ComposerHistoryFilter, cursor: String?) async throws -> ComposerHistoryPage {
                XCTAssertNil(cursor)
                reads += 1
                return filter.available(on: [], limit: 25)
            }
        }
        struct History: View {
            @ObservedObject var connection: Connection
            let menus = VaporOverlayCoordinator()
            var body: some View {
                VaporComposerHistory(records: [], menus: menus, slot: { _ in nil },
                                     load: connection.connected ? connection.read : nil)
            }
        }
        _ = NSApplication.shared
        let connection = Connection()
        let host = NSHostingView(rootView: History(connection: connection))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for (connected, expected) in [(false, 0), (true, 1), (false, 1), (true, 2)] {
            connection.connected = connected
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
            XCTAssertEqual(connection.reads, expected)
        }
    }

    func testNewSessionKeepsTheEditorAboveLongHistory() async throws {
        _ = NSApplication.shared
        let records = (1...18).map { row in
            TaskRecord(id: "session-\(row)", prompt: "Check the transcript \(row)", title: "Recording \(row)",
                       provider: .codex, cwd: "/work/app", project: "app", rexSession: "app", state: .working,
                       headline: "", createdAtSecs: 1, updatedAtSecs: UInt64(row))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: 1_000, tasks: [], dispatchPrompt: "My draft")
        let view = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
            model.pane = .newSession
            model.promptLayout = .reading(returnToExpanded: false)
        }
        let frame = NSRect(origin: .zero, size: MainWindowMetrics.defaultSize)
        let host = NSHostingView(rootView: view)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func findEditor(in view: NSView) -> VaporComposerScrollView? {
            if let editor = view as? VaporComposerScrollView { return editor }
            for child in view.subviews {
                if let editor = findEditor(in: child) { return editor }
            }
            return nil
        }
        func history(in view: NSView) -> NSScrollView? {
            if let scroll = view as? VaporOverlayScrollView, !(scroll is VaporComposerScrollView) { return scroll }
            for child in view.subviews {
                if let scroll = history(in: child) { return scroll }
            }
            return nil
        }
        func layout() async throws -> (VaporComposerScrollView, NSScrollView) {
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
            let editor = try XCTUnwrap(findEditor(in: host))
            let list = try XCTUnwrap(history(in: host))
            let input = editor.convert(editor.bounds, to: host)
            let reading = list.convert(list.bounds, to: host)
            XCTAssertFalse(editor.isDescendant(of: list))
            XCTAssertFalse(input.intersects(reading))
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(input))
            XCTAssertGreaterThan(input.height, 64)
            XCTAssertEqual(reading.maxX, host.bounds.maxX, accuracy: 0.5)
            return (editor, list)
        }

        let (editor, outer) = try await layout()
        let document = try XCTUnwrap(outer.documentView)
        let clip = outer.contentView
        let start = editor.convert(editor.bounds, to: host)
        let initialHeight = document.frame.height
        store.state.tasks = records
        for _ in 0..<50 where document.frame.height < clip.bounds.height + 201 {
            _ = try await layout()
        }
        XCTAssertGreaterThan(document.frame.height, clip.bounds.height + 200)
        XCTAssertGreaterThan(document.frame.height, initialHeight)
        XCTAssertEqual(editor.composerTextView.string, "My draft")
        XCTAssertEqual(editor.convert(editor.bounds, to: host), start)

        // Changes to the editor should respect a deliberate scroll into history.
        clip.scroll(to: NSPoint(x: 0, y: 200))
        store.dispatchPrompt = "Keep my place"
        _ = try await layout()
        XCTAssertEqual(clip.bounds.minY, 200, accuracy: 1)

        // Status updates do not change which prompts the person is reading.
        let previousHeight = document.frame.height
        let live = TaskRecord(id: "session-1", prompt: "Check the transcript 1", title: "Recording 1",
                              provider: .codex, cwd: "/work/app", project: "app", rexSession: "app",
                              state: .working, headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 24)
        store.state.tasks = Array(records.dropFirst()) + [live]
        _ = try await layout()
        XCTAssertEqual(document.frame.height, previousHeight, accuracy: 1)
        XCTAssertEqual(clip.bounds.minY, 200, accuracy: 1)

        let (current, list) = try await layout()
        XCTAssertTrue(current === editor)
        XCTAssertTrue(list === outer)
        XCTAssertEqual(editor.convert(editor.bounds, to: host), start)
        XCTAssertEqual(editor.composerTextView.string, "Keep my place")
    }

    func testWrappedContentUsesConstrainedWidthHeightWithoutTopClipping() throws {
        _ = NSApplication.shared
        let rootView = VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("4 blocked · 4 working")
                    .font(.system(size: 12, weight: .semibold))
                ForEach(0..<10, id: \.self) { index in
                    Text("Row \(index): long multiline task description that wraps significantly narrower inside a 320pt menu viewport than at unconstrained width so height-for-width must exceed fittingSize.height")
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }

        let frame = NSRect(x: 0, y: 0, width: 320, height: 360)
        let host = NSHostingView(rootView: rootView)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        host.layoutSubtreeIfNeeded()

        func findScrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let found = findScrollView(child) { return found }
            }
            return nil
        }

        let scroll = try XCTUnwrap(findScrollView(host))
        let doc = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(scroll.contentView.isFlipped)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 0.5)
        XCTAssertEqual(doc.frame.origin.y, 0, accuracy: 0.5)
        XCTAssertEqual(doc.frame.width, 320, accuracy: 0.5)
        XCTAssertGreaterThan(
            doc.frame.height,
            doc.fittingSize.height + 80,
            "Document height must use width-constrained SwiftUI layout so wrapped content is never vertically centered and clipped at the top"
        )

        // Macs without a trackpad prefer legacy scrollers; the matte scroller must
        // still overlay the content instead of reserving a gutter.
        scroll.scrollerStyle = .legacy
        NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        scroll.needsLayout = true
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.scrollerStyle, .overlay)
        XCTAssertEqual(doc.frame.width, 320, accuracy: 0.5)
    }
}
