// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class HoverAnchorTests: XCTestCase {
    func testOnlyTheVisibleHoverCardTracksTheClip() throws {
        let menus = VaporOverlayCoordinator()
        let rows = 32
        let root = ZStack(alignment: .topLeading) {
            VaporSmoothScrollView {
                VStack(spacing: 0) {
                    ForEach(0..<rows, id: \.self) { row in
                        Text("Row " + String(row)).frame(width: 205, height: 32)
                            .vaporHoverCard(id: "row-" + String(row), coordinator: menus, isPresented: row == 4) {
                                Text("Example")
                            }
                    }
                }
            }
            VaporMenuOverlayHost(coordinator: menus)
        }
        .frame(width: 410, height: 340)
        .coordinateSpace(name: "vaporPanel")
        let view = NSHostingView(rootView: root)
        let rect = CGRect(x: 0, y: 0, width: 410, height: 340)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        view.sizingOptions = []
        view.frame = rect
        window.contentView = view
        defer { window.contentView = nil }
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = find(child) { return scroll }
            }
            return nil
        }
        func settle(_ ready: () -> Bool) {
            let deadline = ContinuousClock.now + .seconds(1)
            repeat {
                view.layoutSubtreeIfNeeded()
                if ready() { return }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            } while ContinuousClock.now < deadline
        }
        settle { menus.hoverCard?.id == "row-4" && (find(view)?.documentView?.bounds.height ?? 0) >= CGFloat(rows * 32) }
        let scroll = try XCTUnwrap(find(view))
        let document = try XCTUnwrap(scroll.documentView)
        // The other text rows need no native anchor views.
        XCTAssertLessThan(document.subviews.count, rows)
        let before = try XCTUnwrap(menus.hoverCard?.anchorRect.minY)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 12))
        scroll.reflectScrolledClipView(scroll.contentView)
        settle { menus.hoverCard?.anchorRect.minY != before }
        XCTAssertEqual(scroll.contentView.bounds.minY, 12, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(menus.hoverCard?.anchorRect.minY), before - 12, accuracy: 0.5)
        XCTAssertEqual(menus.hoverCard?.id, "row-4")
        XCTAssertFalse(window.isVisible)
    }
}
