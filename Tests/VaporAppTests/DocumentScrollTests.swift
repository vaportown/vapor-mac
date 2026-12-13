// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class DocumentScrollTests: XCTestCase {
    private struct Brief: View {
        var lines = 48

        var body: some View {
            Text(verbatim: String(repeating: "Review each change on a separate line. ", count: lines))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
    }

    // A scroll changes the visible rectangle, not the height of the text.
    func test120ScrollAndLayoutStepsReuseOneMeasuredDocument() async throws {
        let (window, view) = makeScroll()
        defer { window.close() }
        await settle(view)
        let document = try XCTUnwrap(view.documentView)
        let measured = view.documentMeasurements
        XCTAssertGreaterThan(measured, 0)
        let distance = document.frame.height - view.contentView.bounds.height
        XCTAssertGreaterThan(distance, 200)
        for index in 1...120 {
            view.contentView.scroll(to: NSPoint(x: 0, y: distance * CGFloat(index) / 120))
            view.reflectScrolledClipView(view.contentView)
            // A sibling or the overlay scrollbar can request layout.
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(view.contentView.bounds.minY, distance, accuracy: 1)
        XCTAssertEqual(view.documentMeasurements, measured)
    }

    func testOnlyChangedWidthAndContentReflowTheDocument() async throws {
        let (window, view) = makeScroll()
        defer { window.close() }
        await settle(view)
        let document = try XCTUnwrap(view.documentView)
        let first = document.frame.height
        let measured = view.documentMeasurements
        window.setContentSize(NSSize(width: 420, height: 380))
        await settle(view)
        XCTAssertEqual(view.documentMeasurements, measured)
        window.setContentSize(NSSize(width: 286, height: 380))
        await settle(view)
        XCTAssertEqual(document.frame.width, 286, accuracy: 1)
        XCTAssertGreaterThan(document.frame.height, first)
        XCTAssertEqual(view.documentMeasurements, measured + 1)
        view.contentView.scroll(to: NSPoint(x: 0, y: 120))
        view.update(rootView: Brief(lines: 56), scrollToTopTrigger: 0, environment: EnvironmentValues(), keepsTopVisible: false)
        XCTAssertEqual(view.documentMeasurements, measured + 1, "Do not measure from an outer SwiftUI update")
        await settle(view)
        XCTAssertEqual(view.documentMeasurements, measured + 2)
        XCTAssertEqual(view.contentView.bounds.minY, 120, accuracy: 1)
        view.update(rootView: Brief(lines: 2), scrollToTopTrigger: 1, environment: EnvironmentValues(), keepsTopVisible: false)
        await settle(view)
        XCTAssertLessThan(document.frame.height, 380)
        XCTAssertEqual(view.contentView.bounds.minY, 0, accuracy: 1)
    }

    func testLiveRowsRefreshAndKeepTheirPlaceWithoutMeasuringEveryHeadline() async throws {
        // A plain stack must also grow past the old document bounds.
        final class Rendered { var revision = 0 }
        struct LiveRows: View {
            var revision: Int
            var count: Int
            let rendered: Rendered

            var body: some View {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<count, id: \.self) { row in
                        Text("Row \(row) · \(revision)").lineLimit(1).frame(height: 24)
                    }
                }
                .onChange(of: revision) { _, value in rendered.revision = value }
            }
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let environment = EnvironmentValues()
        let rendered = Rendered()
        let view = VaporHostingScrollView(rootView: LiveRows(revision: 0, count: 40, rendered: rendered),
                                          environment: environment, keepsTopVisible: false)
        window.contentView = view
        await settle(view)
        let document = try XCTUnwrap(view.documentView)
        let initial = view.documentMeasurements
        for revision in 1...16 {
            view.contentView.scroll(to: NSPoint(x: 0, y: revision * 8))
            view.update(rootView: LiveRows(revision: revision, count: 40, rendered: rendered), scrollToTopTrigger: 0,
                        environment: environment, keepsTopVisible: false)
            await settle(view)
            XCTAssertEqual(rendered.revision, revision)
        }
        XCTAssertEqual(view.documentMeasurements, initial)
        XCTAssertEqual(view.contentView.bounds.minY, 128, accuracy: 1)
        view.update(rootView: LiveRows(revision: 17, count: 60, rendered: rendered), scrollToTopTrigger: 0,
                    environment: environment, keepsTopVisible: false)
        await settle(view)
        XCTAssertEqual(document.frame.height, 60 * 24, accuracy: 1)
        XCTAssertEqual(view.contentView.bounds.minY, 128, accuracy: 1)
        view.update(rootView: LiveRows(revision: 18, count: 2, rendered: rendered), scrollToTopTrigger: 1,
                    environment: environment, keepsTopVisible: false)
        await settle(view)
        XCTAssertEqual(document.frame.height, 48, accuracy: 1)
        XCTAssertEqual(view.contentView.bounds.minY, 0, accuracy: 1)
    }

    func testRailTouchesTrailingEdgeRegardlessOfSystemKnobWidth() throws {
        let bounds = CGRect(x: 0, y: 0, width: 15, height: 311)
        let knob = CGRect(x: 2, y: 20, width: 8, height: 51)
        let frame = try XCTUnwrap(VaporScrollThumb.frame(in: bounds, knob: knob))
        XCTAssertEqual(frame.maxX, bounds.maxX)
        XCTAssertEqual(frame.width, 4)
        XCTAssertTrue(bounds.contains(frame))
        XCTAssertNil(VaporScrollThumb.frame(in: bounds, knob: .zero))
    }

    func testDeferredRevealUsesTheViewportAfterAResize() async throws {
        _ = NSApplication.shared
        for height: CGFloat in [120, 320] {
            let controller = VaporScrollController()
            func rows(_ length: CGFloat) -> some View {
                VaporSmoothScrollView(controller: controller) { Color.clear.frame(height: length) }
            }
            let frame = NSRect(x: 0, y: 0, width: 360, height: 220)
            let host = NSHostingView(rootView: rows(124))
            host.sizingOptions = []
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            await settle(host)
            let view = try XCTUnwrap(viewport(host))
            XCTAssertEqual(view.contentView.bounds.height, 220, accuracy: 1)
            host.rootView = rows(1_800)
            controller.reveal(top: 1_200, bottom: 1_244)
            window.setContentSize(NSSize(width: 360, height: height))
            await settle(host)
            XCTAssertEqual(view.contentView.bounds.height, height, accuracy: 1)
            XCTAssertEqual(view.contentView.bounds.maxY, 1_244, accuracy: 1)
        }
    }

    func testKeyboardRevealCanReachAnAppendedRowInTheSameUpdate() async throws {
        _ = NSApplication.shared
        let controller = VaporScrollController()
        func rows(_ height: CGFloat) -> some View {
            VaporSmoothScrollView(controller: controller) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: height)
                    Color.blue.frame(height: 44)
                        .background {
                            GeometryReader { geometry in
                                Color.clear.preference(key: SelectedSessionFrameKey.self,
                                                       value: geometry.frame(in: .named("rows")))
                            }
                        }
                }
                .coordinateSpace(name: "rows")
                .onPreferenceChange(SelectedSessionFrameKey.self) { frame in
                    controller.reveal(top: frame.minY, bottom: frame.maxY)
                    if frame.minY > 2_000 { controller.reveal(top: 0, bottom: 44) }
                }
            }
        }
        let frame = NSRect(x: 0, y: 0, width: 360, height: 220)
        let host = NSHostingView(rootView: rows(80))
        host.sizingOptions = []
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        await settle(host)
        let view = try XCTUnwrap(viewport(host))
        host.rootView = rows(1_200)
        await settle(host)
        XCTAssertEqual(view.documentView?.frame.height, 1_244)
        XCTAssertEqual(view.contentView.bounds.maxY, 1_244, accuracy: 1)
        controller.scrollToTop(animated: false)
        host.rootView = rows(2_400)
        await settle(host)
        XCTAssertEqual(view.documentView?.frame.height, 2_444)
        XCTAssertEqual(view.contentView.bounds.minY, 0, accuracy: 1)
    }

    func testPhoneIndicatorStaysInsideTheViewportEvenDuringBounce() throws {
        for y in [-82.0, 0, 64, 2400, 2600] {
            let bounds = CGRect(x: 0, y: y, width: 320, height: 400)
            let frame = try XCTUnwrap(VaporScrollThumb.frame(in: bounds, document: 2800))
            XCTAssertEqual(frame.maxX, bounds.maxX)
            XCTAssertTrue(bounds.contains(frame))
            XCTAssertGreaterThanOrEqual(frame.height, 20)
            if y <= 0 { XCTAssertEqual(frame.minY, bounds.minY + 4, accuracy: 0.01) }
            if y >= 2400 { XCTAssertEqual(frame.maxY, bounds.maxY - 4, accuracy: 0.01) }
        }
        let tiny = CGRect(x: 0, y: 3, width: 240, height: 16)
        XCTAssertTrue(tiny.contains(try XCTUnwrap(VaporScrollThumb.frame(in: tiny, document: 4000))))
        XCTAssertNil(VaporScrollThumb.frame(in: tiny, document: 16))
        XCTAssertNil(VaporScrollThumb.frame(in: tiny, document: .infinity))
    }

    func testContinuousScrollKeepsOneFadeDeadline() {
        var fade = VaporScrollFade()
        XCTAssertTrue(fade.show(at: 100))
        for index in 1...240 {
            XCTAssertFalse(fade.show(at: 100 + Double(index) / 120))
        }
        XCTAssertEqual(fade.remaining(at: 102.25), 0.4, accuracy: 0.001)
        XCTAssertEqual(fade.remaining(at: 102.75), 0)
        XCTAssertTrue(fade.show(at: 103))
    }

    func testSelectableFieldTextRetainsItsRangeAndUsesTheFullViewport() async throws {
        _ = NSApplication.shared
        let text = String(repeating: "Review this passage. ", count: 240)
        let range = NSRange(location: 44, length: 12)
        let host = NSHostingView(rootView: VaporSelectablePassage(
            bodyText: text, label: "Passage", initialRange: range, margin: .compact, selected: .constant(range)
        ).frame(maxWidth: .infinity, maxHeight: .infinity))
        let bounds = NSRect(x: 0, y: 0, width: 324, height: 180)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        await settle(host)

        let scroll = try XCTUnwrap(viewport(host))
        let document = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertEqual(document.selectedRange(), range)
        XCTAssertTrue(scroll.verticalScroller is VaporOverlayScroller)
        scroll.scrollerStyle = .legacy
        await settle(host)
        XCTAssertEqual(scroll.scrollerStyle, .overlay)
        XCTAssertEqual(scroll.convert(scroll.bounds, to: host).maxX, host.bounds.maxX, accuracy: 0.5)
        XCTAssertEqual(scroll.contentView.bounds.width, host.bounds.width, accuracy: 0.5)
        XCTAssertEqual(document.textContainerInset.width, 12)
        XCTAssertGreaterThan(document.frame.height, bounds.height)
        XCTAssertTrue(document.isSelectable)
        XCTAssertFalse(document.isEditable)
    }

    private func viewport(_ node: NSView) -> VaporOverlayScrollView? {
        if let view = node as? VaporOverlayScrollView { return view }
        for child in node.subviews {
            if let view = viewport(child) { return view }
        }
        return nil
    }

    private func makeScroll() -> (NSWindow, VaporHostingScrollView<Brief>) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = VaporHostingScrollView(rootView: Brief(), environment: EnvironmentValues(), keepsTopVisible: false)
        window.contentView = view
        return (window, view)
    }

    private func settle(_ view: NSView) async {
        for _ in 0..<16 {
            view.layoutSubtreeIfNeeded()
            await Task.yield()
        }
    }
}
