// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporUI
@testable import VaporApp

@MainActor
final class SessionLinkLayoutTests: XCTestCase {
    // spec[verify session.grid.layout] spec[ref markdown.link.target-shown]
    func testLinkedRecentCardsStayInsideTheirGridSlots() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        // Three 241 pt cards with the link in the middle of successive rows.
        try await check(count: 6, width: 763, density: .compact, columns: 3)
        try await check(count: 36, width: 763, density: .compact, columns: 3)
        try await check(count: 6, width: 390, density: .list, columns: 1)
    }

    private func check(count: Int, width: CGFloat, density: GridDensity, columns: Int) async throws {
        let now: UInt64 = 1_799_222_400
        let linked = [columns / 2, columns + columns / 2]
        func address(_ index: Int) -> String { "https://github.com/example/sample/pull/\(123 + index)" }
        let tasks = (0..<count).map { index in
            let line = linked.contains(index) ? "Please assess \(address(index)) and report back" : "Check the export \(index)"
            return TaskRecord(id: "review-\(index)", prompt: line, title: "", provider: .codex, cwd: "/demo",
                              project: "scratch", rexSession: "", state: .exited, headline: "Closed in Rex",
                              createdAtSecs: now - 600_000, updatedAtSecs: now - 536_400 - UInt64(index))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        model.density = density
        model.recentShown = count
        let grid = SessionGridView(store: store, model: model, overlayCoordinator: VaporOverlayCoordinator())
            .environment(\.accessibilityEnabled, true)
            .background(VaporTheme.panelBg)
            .preferredColorScheme(SnapshotRenderer.snapshotAppearance == .aqua ? .light : .dark)
        let host = NSHostingView(rootView: grid)
        host.sizingOptions = []
        let frame = CGRect(x: 0, y: 0, width: width, height: 440)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(store.allowConnections)
        XCTAssertEqual(model.gridColumns, columns)
        let sample = "linked-recent-\(density.rawValue)-\(count)"
        if let path = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] {
            let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(sample + ".png")
            try SnapshotRenderer.writePNG(host, to: url, size: frame.size)
        }
        func card(_ index: Int) throws -> CGRect {
            let id = "vapor.grid.cell." + tasks[index].hostIdentity
            let button = try SnapshotRenderer.element(in: host, id: id)
            return try XCTUnwrap(button.accessibilityFrame?())
        }
        let upper = try card(linked[0])
        let lower = try card(linked[1])
        XCTAssertEqual(upper.minY - lower.maxY, CGFloat(GridDensity.gap), accuracy: 1, sample)
        let views = paragraphs(in: host)
        for (index, rect) in [upper, lower].enumerated() {
            XCTAssertEqual(rect.height, CGFloat(density.cellHeight), accuracy: 1, sample)
            if columns > 1 {
                let plain = try card(index * columns)
                XCTAssertEqual(rect.maxY, plain.maxY, accuracy: 1, sample)
                XCTAssertEqual(rect.width, 241, accuracy: 1, sample)
            }
            // A clip on the outer frame must not hide the linked line or move its target.
            let view = try XCTUnwrap(views.first {
                let title = window.convertToScreen($0.convert($0.bounds, to: nil))
                return rect.contains(CGPoint(x: title.midX, y: title.midY))
            }, sample)
            let hit = try XCTUnwrap(view.rects(for: 0).first, sample)
            XCTAssertTrue(rect.contains(window.convertToScreen(view.convert(hit, to: nil))), sample)
            let target = try XCTUnwrap(view.hit(CGPoint(x: hit.midX, y: hit.midY)), sample)
            XCTAssertEqual(view.chips[target.index].link.url.absoluteString, address(linked[index]), sample)
        }
    }

    private func paragraphs(in view: NSView) -> [MarkdownLinkView] {
        if let paragraph = view as? MarkdownLinkView { return [paragraph] }
        return view.subviews.flatMap { paragraphs(in: $0) }
    }
}
#endif
