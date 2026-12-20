// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class WorkspaceTransitionTests: XCTestCase {
    // spec[ref session.panel.open] spec[ref session.grid.layout]
    func testOpeningAndClosingAReaderChangesTheGridDocumentWidthOnce() async throws {
        let app = NSApplication.shared
        let prior = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(prior) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen workspace") }
        VaporFonts.register()
        let frame = NSRect(origin: .zero, size: ReaderDisplayPass.size)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let pass = try ReaderDisplayPass(window: window, cadence: XCTUnwrap(ScrollCadence(maximum: 120)))
        let host = pass.host
        let model = pass.model
        let scene = pass.fixture

        func panes(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView, let page = scroll.documentView,
               page.bounds.height > scroll.contentView.bounds.height + 360 { return [scroll] }
            return view.subviews.flatMap(panes)
        }
        scene.store.summaries.installFixture([scene.replies[0]], store: scene.store)
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(8))
        }
        let list = try XCTUnwrap(panes(in: host).first)
        let page = try XCTUnwrap(list.documentView)
        // Keep the first card fully visible. Changing the number of columns
        // intentionally reveals a clipped selection.
        list.contentView.scroll(to: NSPoint(x: 0, y: 36))
        list.reflectScrolledClipView(list.contentView)
        host.layoutSubtreeIfNeeded()
        let width = page.frame.width
        let initial = list.contentView.bounds.minY
        XCTAssertEqual(initial, 36, accuracy: 1)

        func widths(from start: CGFloat) async throws -> [CGFloat] {
            var seen = [start]
            var readerEdges: [CGFloat] = []
            let deadline = ContinuousClock.now + .milliseconds(650)
            repeat {
                host.layoutSubtreeIfNeeded()
                if seen.last != page.frame.width { seen.append(page.frame.width) }
                if model.panelSelection != nil,
                   let reader = panes(in: host).first(where: { $0 !== list }) {
                    readerEdges.append(reader.convert(reader.bounds, to: host).maxX)
                }
                try await Task.sleep(for: .milliseconds(8))
            } while ContinuousClock.now < deadline
            if model.panelSelection != nil {
                // The reader must be in reach as soon as its long reply mounts.
                let edge = try XCTUnwrap(readerEdges.last)
                XCTAssertEqual(edge, host.bounds.maxX, accuracy: 1)
                XCTAssertTrue(readerEdges.allSatisfy { abs($0 - edge) <= 1 }, "\(readerEdges)")
            }
            XCTAssertFalse(window.isVisible)
            XCTAssertTrue(list.isDescendant(of: host) && list.documentView === page)
            XCTAssertEqual(list.contentView.bounds.minY, initial, accuracy: 1)
            return seen
        }

        model.select(scene.tasks[0].hostIdentity, store: scene.store)
        model.openPanelNow()
        let opening = try await widths(from: width)
        let split = page.frame.width
        XCTAssertLessThan(split, width - 200)
        XCTAssertEqual(opening, [width, split])
        XCTAssertEqual(model.panelSelection, scene.tasks[0].hostIdentity)
        model.request(.list(clearSelection: true), store: scene.store)
        let closing = try await widths(from: split)
        XCTAssertEqual(page.frame.width, width, accuracy: 1)
        XCTAssertEqual(closing, [split, width])
        XCTAssertNil(model.panelSelection)
    }
}
