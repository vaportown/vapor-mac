// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class ReadingAnchorTests: XCTestCase {
    private func settle(_ host: NSView) async {
        for _ in 0..<24 {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
    }

    // spec[ref session.timeline.chapter-reader]
    func testReadingAnExpandedTurnWhileTheSummaryGrowsAndDisappears() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        guard NSApp.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen reader") }
        let reading = VaporReadingPosition()
        let controller = reading.controller
        func page(summary: CGFloat, first: CGFloat, footer: CGFloat = 100) -> some View {
            VaporSmoothScrollView(controller: controller) {
                VStack(spacing: 0) {
                    if summary > 0 { Color.clear.frame(height: summary).vaporListRow("summary") }
                    VStack(spacing: 0) {
                        Color.clear.frame(height: first).vaporListRow("turn.1")
                        Color.clear.frame(height: 260).vaporListRow("turn.2")
                        Color.clear.frame(height: 140).vaporListRow("turn.3")
                    }
                    .vaporListRow("chapter")
                    Color.clear.frame(height: footer).vaporListRow("activity")
                }
                .vaporReadingDocument(reading, scope: "studio:reader")
            }
        }
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 220)
        let host = NSHostingView(rootView: page(summary: 140, first: 170))
        host.sizingOptions = []
        host.frame = bounds
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        await settle(host)
        let view = try XCTUnwrap(controller.scrollView)
        controller.scrollTo(y: 352, animated: false)
        let movement = controller.movement
        for (summary, first) in [(390.0, 230.0), (0.0, 180.0), (150.0, 30.0)] {
            host.rootView = page(summary: summary, first: first)
            await settle(host)
            XCTAssertEqual(view.contentView.bounds.minY, summary + first + 42, accuracy: 0.5)
            XCTAssertEqual(controller.movement, movement, "Layout is not another gesture")
        }
        // Equal total height, different turn position. No resize callback.
        host.rootView = page(summary: 50, first: 30, footer: 200)
        await settle(host)
        XCTAssertEqual(view.contentView.bounds.minY, 122, accuracy: 0.5)
        XCTAssertEqual(controller.movement, movement)
        controller.scrollToTop(animated: false)
        host.rootView = page(summary: 320, first: 20)
        await settle(host)
        XCTAssertEqual(view.contentView.bounds.minY, 0)
    }

    func testMovementSelectionAndNewSessionsTakePrecedenceOverAQueuedCorrection() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        guard NSApp.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen reader") }
        let reading = VaporReadingPosition()
        let controller = reading.controller
        let root = VaporSmoothScrollView(controller: controller) {
            Color.clear.frame(height: 1_400)
        }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 220)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        await settle(host)
        let view = try XCTUnwrap(controller.scrollView)
        func report(_ y: CGFloat, _ id: String = "mac:original") {
            reading.measure([Data("prompt".utf8): CGRect(x: 12, y: y, width: 280, height: 500)],
                            scope: Data(id.utf8))
        }
        controller.scrollTo(y: 180, animated: false)
        report(90)
        report(110)
        report(150)
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 240)
        report(180)
        view.contentView.scroll(to: NSPoint(x: 0, y: 280))
        view.reflectScrolledClipView(view.contentView)
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 280)
        report(240)
        controller.scrollTo(y: 410, animated: false)
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 410)
        report(280)
        controller.reveal(top: 460, bottom: 510)
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 410, "Even an already visible selection takes precedence")
        report(310)
        // The wheel goes down and back. The final bounds alone would
        // make the pending adjustment look safe.
        view.contentView.scroll(to: NSPoint(x: 0, y: 440))
        view.reflectScrolledClipView(view.contentView)
        view.contentView.scroll(to: NSPoint(x: 0, y: 410))
        view.reflectScrolledClipView(view.contentView)
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 410)
        report(315)
        reading.changeScope(Data("mac:replacement".utf8))
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 410)
        report(316)
        report(320)
        report(400, "mac:other")
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 410)
        report(460, "mac:other")
        reading.measure([Data("prompt".utf8): .zero], scope: Data("mac:other".utf8))
        await settle(view)
        XCTAssertEqual(view.contentView.bounds.minY, 410)
    }
}
