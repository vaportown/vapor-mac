// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporApp

@MainActor
final class SmoothScrollLayoutTests: XCTestCase {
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
