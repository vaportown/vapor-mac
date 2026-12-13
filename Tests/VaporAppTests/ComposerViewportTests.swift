// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
private final class SurroundingScroll: NSScrollView {
    var deliveries: [CGFloat] = []

    override func scrollWheel(with event: NSEvent) {
        deliveries.append(event.scrollingDeltaY)
    }
}

@MainActor
final class ComposerViewportTests: XCTestCase {
    private func editor(in node: NSView) -> VaporComposerScrollView? {
        if let scroll = node as? VaporComposerScrollView { return scroll }
        for child in node.subviews {
            if let scroll = editor(in: child) { return scroll }
        }
        return nil
    }

    func testPromptScrollsAtTheBoxEdgeAndWrapsAtTheControlInset() async throws {
        _ = NSApplication.shared
        let prompt = String(repeating: "Review the selected branch and list the changes.\n", count: 24)
        let margin = VaporTheme.horizontalMargin
        for style: DispatchBar.Style in [.flush, .field] {
            let store = SnapshotRenderer.makeStore(nowSecs: 1_000, page: .pool, tasks: [], dispatchPrompt: prompt)
            let view = DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator(), style: style)
            let host = NSHostingView(rootView: view)
            let frame = NSRect(x: 0, y: 0, width: 420, height: 350)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            let edge: CGFloat = style == .field ? margin : 0
            for width: CGFloat in [420, 320, 980, 420] {
                window.setContentSize(NSSize(width: width, height: frame.height))
                for _ in 0..<10 {
                    host.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
                let scroll = try XCTUnwrap(editor(in: host))
                let rail = try XCTUnwrap(scroll.verticalScroller)
                let document = scroll.composerTextView
                XCTAssertTrue(document.frame.height > scroll.contentView.bounds.height + 4)
                XCTAssertEqual(document.string, prompt)
                let text = document.convert(document.bounds, to: host)
                XCTAssertEqual(text.maxX, width - edge - margin, accuracy: 0.5)
                let container = try XCTUnwrap(document.textContainer)
                XCTAssertEqual(text.minX + container.lineFragmentPadding, edge + margin + DispatchBar.promptTextLeading, accuracy: 0.5)
                XCTAssertEqual(container.size.width, text.width, accuracy: 0.5)
                let right = rail.convert(rail.bounds, to: host).maxX
                XCTAssertEqual(right, width - edge, accuracy: 0.5, "Rail at \(style) width \(width)")
                XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 0.5)
                XCTAssertEqual(scroll.scrollerStyle, .overlay)
            }
        }
    }

    func testAContinuousScrollAndItsMomentumStayInTheSameView() {
        var gesture = ComposerWheelGesture()
        func sendsToPage(_ dy: CGFloat, _ phase: NSEvent.Phase, _ momentum: NSEvent.Phase = [],
                         at y: CGFloat, height: CGFloat = 160, nested: Bool = true) -> Bool {
            gesture.routeToPage(delta: dy, phase: phase, momentum: momentum, top: y,
                                maximum: height, nested: nested)
        }

        XCTAssertFalse(sendsToPage(0, .mayBegin, at: 0))
        XCTAssertFalse(sendsToPage(-4, .began, at: 0))
        XCTAssertFalse(sendsToPage(-12, .changed, at: 160))
        XCTAssertFalse(sendsToPage(0, .ended, at: 160))
        XCTAssertFalse(sendsToPage(-8, [], .began, at: 160))
        XCTAssertFalse(sendsToPage(-4, [], .changed, at: 160))
        XCTAssertFalse(sendsToPage(0, [], .ended, at: 160))
        XCTAssertTrue(sendsToPage(-4, .began, at: 160))
        XCTAssertTrue(sendsToPage(3, .changed, at: 160))
        XCTAssertTrue(sendsToPage(0, .ended, at: 160))
        XCTAssertTrue(sendsToPage(8, [], .began, at: 160))
        XCTAssertTrue(sendsToPage(1, [], .changed, at: 160))
        XCTAssertFalse(sendsToPage(4, .began, at: 160))
        XCTAssertFalse(sendsToPage(0, .cancelled, at: 160))
        XCTAssertFalse(sendsToPage(0, .began, at: 0))
        XCTAssertTrue(sendsToPage(2, .changed, at: 0))
        XCTAssertFalse(sendsToPage(1, [], at: 0, nested: false))
        XCTAssertTrue(sendsToPage(-1, [], at: 0, height: 0))
        XCTAssertFalse(sendsToPage(1, [], at: 42))
    }

    func testWheelAtTheBeginningOrEndContinuesThroughThePage() throws {
        _ = NSApplication.shared
        let page = SurroundingScroll(frame: NSRect(x: 0, y: 0, width: 390, height: 300))
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 900))
        page.documentView = wrapper
        let scroll = VaporComposerScrollView()
        wrapper.addSubview(scroll)
        scroll.frame = NSRect(x: 0, y: 300, width: 260, height: 80)
        scroll.composerTextView.string = String(repeating: "Check progress\n", count: 45)
        scroll.layoutSubtreeIfNeeded()
        scroll.composerTextView.sizeToFit()
        scroll.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let bottom = scroll.composerTextView.frame.height - clip.bounds.height
        XCTAssertGreaterThan(bottom, 100)
        func wheel(_ amount: Int32, at position: CGFloat) throws {
            clip.scroll(to: NSPoint(x: 0, y: position))
            scroll.reflectScrolledClipView(clip)
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                              wheelCount: 1, wheel1: amount, wheel2: 0, wheel3: 0))
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            XCTAssertEqual(event.phase, [])
            XCTAssertEqual(event.momentumPhase, [])
            scroll.scrollWheel(with: event)
        }
        try wheel(10, at: 0)
        XCTAssertEqual(page.deliveries.count, 1)
        try wheel(-10, at: 0)
        try wheel(10, at: bottom)
        try wheel(10, at: bottom / 2)
        XCTAssertEqual(page.deliveries.count, 1)
        try wheel(-10, at: bottom)
        XCTAssertEqual(page.deliveries.count, 2)
        XCTAssertGreaterThan(page.deliveries.first ?? 0, 0)
        XCTAssertLessThan(page.deliveries.last ?? 0, 0)
    }
}
