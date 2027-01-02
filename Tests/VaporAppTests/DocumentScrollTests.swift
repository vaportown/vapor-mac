// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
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

    func testFiniteViewportDoesNotMeasureNativeSubviews() throws {
        try assertNoNativeFit(VaporSmoothScrollView { Color.clear.frame(height: 1_200) })
    }

    // spec[ref session.live.menu]
    func testMenuDoesNotMeasureRowsToDivideSpaceWithThePromptAndFooter() throws {
        _ = NSApplication.shared
        let menus = VaporOverlayCoordinator()
        let panel = PoolView(store: MenuScrollFixture.store(), keepAwake: KeepAwakeController(defaults: nil),
                             overlayCoordinator: menus)
            .environment(menus)
        try assertNoNativeFit(panel, start: MenuScrollFixture.rect.size)
    }

    private final class FittingProbe: NSView {
        var reads = 0
        override var intrinsicContentSize: NSSize {
            reads += 1
            return NSSize(width: 180, height: 120)
        }
    }

    private func assertNoNativeFit(_ page: some View, start: CGSize = .init(width: 320, height: 210),
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        _ = NSApplication.shared
        let host = NSHostingController(rootView: page)
        host.sizingOptions = []
        host.view.frame = NSRect(origin: .zero, size: start)
        host.view.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(viewport(host.view, scrollable: true))
        let child = FittingProbe()
        child.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(child)
        NSLayoutConstraint.activate([
            child.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            child.heightAnchor.constraint(equalTo: scroll.heightAnchor),
        ])

        // A default AppKit fit must reach the probe for this test to detect one.
        child.invalidateIntrinsicContentSize()
        child.reads = 0
        _ = scroll.fittingSize
        XCTAssertGreaterThan(child.reads, 0)
        child.invalidateIntrinsicContentSize()
        scroll.invalidateIntrinsicContentSize()
        child.reads = 0
        for step in stride(from: 0, through: 160, by: 20) {
            let offered = NSSize(width: start.width + CGFloat(step), height: start.height + CGFloat(step))
            XCTAssertEqual(host.sizeThatFits(in: offered), offered, file: file, line: line)
        }
        XCTAssertEqual(child.reads, 0, file: file, line: line)
    }

    func testViewportUsesTheSpaceLeftByChangingControls() async throws {
        _ = NSApplication.shared
        func page(header: CGFloat, height: CGFloat) -> some View {
            VStack(spacing: 0) {
                if header > 0 { Color.clear.frame(height: header) }
                VaporSmoothScrollView { Color.clear.frame(height: height) }
                Color.clear.frame(height: 36)
            }
        }
        let host = NSHostingView(rootView: page(header: 0, height: 800))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host

        let cases: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (390, 300, 0, 800), (320, 160, 52, 1_500), (280, 78, 36, 500), (520, 220, 0, 42),
        ]
        for (width, height, header, content) in cases {
            window.setContentSize(NSSize(width: width, height: height))
            host.rootView = page(header: header, height: content)
            await settle(host)
            let scroll = try XCTUnwrap(viewport(host))
            let frame = scroll.convert(scroll.bounds, to: host)
            XCTAssertEqual(frame.minY, header, accuracy: 0.5)
            XCTAssertEqual(frame.maxY, height - 36, accuracy: 0.5)
            XCTAssertEqual(frame.width, width, accuracy: 0.5)
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(document.frame.width, width, accuracy: 0.5)
            XCTAssertEqual(document.frame.height, content, accuracy: 0.5)
        }
    }

    func testDocumentStartsAtTheTopDuringGrowthAndCollapse() async throws {
        struct Landmark: NSViewRepresentable {
            let label: NSView
            func makeNSView(context: Context) -> NSView { label }
            func updateNSView(_ view: NSView, context: Context) {}
        }

        _ = NSApplication.shared
        let title = NSView()
        let controller = VaporScrollController()
        func page(_ height: CGFloat, revision: Int = 0) -> some View {
            VaporSmoothScrollView(scrollToTopTrigger: revision, controller: controller) {
                VStack(spacing: 0) {
                    Landmark(label: title).frame(height: 24)
                    Color.clear.frame(height: height)
                }
                .vaporPageMargin().padding(.vertical, 12)
            }
        }
        let bounds = NSRect(x: 0, y: 0, width: 320, height: 280)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: page(400))
        host.sizingOptions = []
        host.frame = bounds
        window.contentView = host
        await settle(host)
        let scroll = try XCTUnwrap(viewport(host))
        let document = try XCTUnwrap(scroll.documentView)

        // The title must stay in place before the height preference reaches AppKit.
        func assertOrigin(_ offset: CGFloat) {
            host.layoutSubtreeIfNeeded()
            document.layoutSubtreeIfNeeded()
            let frame = title.convert(title.bounds, to: document)
            XCTAssertEqual(frame.minX, 16, accuracy: 0.5)
            XCTAssertEqual(frame.minY, 12, accuracy: 0.5)
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 0.5)
        }
        assertOrigin(0)
        host.rootView = page(1_900)
        assertOrigin(0)
        await settle(host)
        XCTAssertEqual(document.frame.height, 1_948)
        controller.scrollTo(y: 128, animated: false)
        host.rootView = page(1_200)
        assertOrigin(128)
        await settle(host)
        assertOrigin(128)
        controller.reveal(top: 1_224, bottom: 1_248)
        XCTAssertEqual(scroll.contentView.bounds.maxY, 1_248, accuracy: 0.5)
        host.rootView = page(400, revision: 1)
        assertOrigin(0)
        await settle(host)
        assertOrigin(0)
        XCTAssertEqual(document.frame.height, 448)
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

    func testEveryPaintedColumnAtTheDocumentEdgeCanStartADrag() async throws {
        let (window, scroll) = makeScroll()
        defer { window.close() }
        for requested in [NSScroller.Style.overlay, .legacy] {
            scroll.scrollerStyle = requested
            await settle(scroll)
            let bar = try XCTUnwrap(scroll.verticalScroller as? VaporOverlayScroller)
            XCTAssertEqual(scroll.contentView.bounds.width, scroll.bounds.width, accuracy: 0.5)
            XCTAssertEqual(bar.convert(bar.bounds, to: scroll).maxX, scroll.bounds.maxX, accuracy: 0.5)
            let document = try XCTUnwrap(scroll.documentView)
            let end = document.frame.height - scroll.contentView.bounds.height
            XCTAssertGreaterThan(end, 0)
            for offset in [0, end, end / 2] {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
                scroll.reflectScrolledClipView(scroll.contentView)
                scroll.layoutSubtreeIfNeeded()
                let knob = bar.convert(bar.rect(for: .knob), to: scroll)
                XCTAssertEqual(knob.maxX, scroll.bounds.maxX, accuracy: 0.5)
                for column in 0..<4 {
                    let pixel = NSPoint(x: scroll.bounds.maxX - CGFloat(column) - 0.5, y: knob.midY)
                    XCTAssertEqual(bar.testPart(scroll.convert(pixel, to: nil)), .knob)
                }
            }
        }

        // A native scroller with no fade makes the composited pixels deterministic.
        let bar = try XCTUnwrap(scroll.verticalScroller)
        bar.scrollerStyle = .legacy
        bar.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
        bar.cacheDisplay(in: bar.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / bar.bounds.width
        for column in 1...Int(4 * scale) {
            let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide - column, y: bitmap.pixelsHigh / 2))
            XCTAssertGreaterThan(color.alphaComponent, 0.25)
        }
    }

    func testMissionScrollAreasReachThePaneEdge() async throws {
        _ = NSApplication.shared
        let client = VaporClient(mode: .local(try XCTUnwrap(DaemonEndpoint.parse("unix:///dev/null/mission-test"))))
        let offline = VaporMissionWorkspace(client: client, hosts: [], host: "studio", projects: [],
                                            online: false, seed: nil, close: {}, openSession: { _ in })
        func check(_ view: some View) async throws {
            let rect = NSRect(x: 0, y: 0, width: 320, height: 280)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            window.contentView = host
            for width: CGFloat in [320, 486] {
                window.setContentSize(NSSize(width: width, height: rect.height))
                await settle(host)
                let scroll = try XCTUnwrap(viewport(host))
                let frame = scroll.convert(scroll.bounds, to: host)
                XCTAssertEqual(frame.minX, 0, accuracy: 0.5)
                XCTAssertEqual(frame.maxX, width, accuracy: 0.5)
            }
        }
        try await check(offline)
        #if DEBUG
        try await check(MissionJourneyView(.longBrief))
        #endif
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

    // spec[verify session.grid.layout]
    func testReturningSelectionWaitsForAttachmentAndFitsTheLastRowWithoutExtraSpace() {
        var reveal = VaporRowReveal()
        let first = CGRect(x: 0, y: 0, width: 360, height: 220)
        let row = CGRect(x: 0, y: 1_200, width: 360, height: 44)
        reveal.frame = row
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_244, attached: false))
        XCTAssertEqual(reveal.frame, row)
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_243))
        XCTAssertEqual(reveal.take(in: first, documentHeight: 1_244), 1_024)
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_244))
        reveal.frame = row
        XCTAssertEqual(reveal.take(in: first, documentHeight: 1_246), 1_026)
        reveal.frame = row
        XCTAssertEqual(reveal.take(in: first, documentHeight: 1_300), 1_030)
    }

    // spec[verify session.grid.layout]
    func testReturningToTheEdgeRevealsOnlyTheClippedFractionOfTheRow() throws {
        let viewport = CGRect(x: 0, y: 500, width: 360, height: 220)
        // The captured phone shifted by 6 2/3 points on return.
        for pixels in [CGFloat(1) / 3, 0.5, CGFloat(2) / 3, 1] {
            for above in [false, true] {
                let y = above ? viewport.minY - pixels : viewport.maxY - 44 + pixels
                let row = CGRect(x: 0, y: y, width: 240, height: 44)
                var reveal = VaporRowReveal()
                reveal.measure(row, requested: true)
                let position = try XCTUnwrap(reveal.take(in: viewport, documentHeight: 1_200))
                XCTAssertEqual(position, viewport.minY + (above ? -pixels : pixels), accuracy: 0.001)
                XCTAssertNil(reveal.take(in: viewport, documentHeight: 1_200))
                reveal.measure(row, requested: true)
                let restored = CGRect(origin: CGPoint(x: 0, y: position), size: viewport.size)
                XCTAssertNil(reveal.take(in: restored, documentHeight: 1_200))
            }
        }
    }

    // spec[verify session.grid.layout]
    func testPartiallyCoveredSessionReturnsClearOfTheTabsAndThenStaysStill() throws {
        let viewport = CGRect(x: 0, y: 500, width: 360, height: 220)
        // The tap can land while the tabs cover the bottom 5 2/3 points.
        let overlap = CGFloat(17) / 3
        let row = CGRect(x: 0, y: viewport.maxY - 56 + overlap, width: 320, height: 56)
        var reveal = VaporRowReveal()
        reveal.measure(row, requested: true)
        let y = try XCTUnwrap(reveal.take(in: viewport, documentHeight: row.maxY + 8))
        XCTAssertEqual(y - viewport.minY, overlap + 6, accuracy: 0.001)
        let restored = viewport.offsetBy(dx: 0, dy: y - viewport.minY)
        XCTAssertTrue(restored.contains(row))
        reveal.measure(row, requested: true)
        XCTAssertNil(reveal.take(in: restored, documentHeight: row.maxY + 8))
    }

    // spec[verify session.grid.layout]
    func testPhoneRevealFollowsLayoutChangesOnlyWhileTheRequestIsPending() {
        var reveal = VaporRowReveal()
        let first = CGRect(x: 0, y: 0, width: 360, height: 220)
        let row = CGRect(x: 0, y: 1_200, width: 360, height: 44)
        reveal.measure(row.offsetBy(dx: 0, dy: 100), requested: true)
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_244))
        reveal.measure(row, requested: false)
        XCTAssertEqual(reveal.take(in: first, documentHeight: 1_244), 1_024)
        reveal.measure(row, requested: false)
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_244))
        reveal.measure(row, requested: true)
        reveal.frame = .zero
        reveal.measure(row, requested: false)
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_244))
    }

    // spec[verify session.grid.layout]
    func testPhoneRevealWaitsForTheSelectedPageAndPreservesAnAlreadyVisibleRow() {
        var reveal = VaporRowReveal()
        let row = CGRect(x: 0, y: 1_200, width: 360, height: 44)
        let first = CGRect(x: 0, y: 0, width: 360, height: 220)
        reveal.frame = row
        XCTAssertNil(reveal.take(in: .zero, documentHeight: 1_244))
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_000))
        XCTAssertEqual(reveal.take(in: first, documentHeight: 1_244), 1_024)
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_244))

        reveal.frame = row
        XCTAssertNil(reveal.take(in: first.offsetBy(dx: 0, dy: 1_100), documentHeight: 1_500))
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_500))
        reveal.frame = row
        reveal.frame = .zero
        XCTAssertNil(reveal.take(in: first, documentHeight: 1_500))
        reveal.frame = row
        reveal.frame = CGRect(x: 0, y: 48, width: 360, height: 44)
        XCTAssertEqual(reveal.take(in: first.offsetBy(dx: 0, dy: 300), documentHeight: 1_500), 42)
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

    private func viewport(_ node: NSView, scrollable: Bool = false) -> VaporOverlayScrollView? {
        if let view = node as? VaporOverlayScrollView,
           !scrollable || (view.documentView?.frame.height ?? 0) > view.bounds.height { return view }
        for child in node.subviews {
            if let view = viewport(child, scrollable: scrollable) { return view }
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
