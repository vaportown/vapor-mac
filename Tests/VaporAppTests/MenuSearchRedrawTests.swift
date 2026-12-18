// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporUI
@testable import VaporApp

/// A searchable menu draws every row again after its search field is cleared.
@MainActor
final class MenuSearchRedrawTests: XCTestCase {
    private static let size = CGSize(width: 396, height: 516)
    /// Enough rows that the list scrolls, and enough with an "a" that it still scrolls
    /// while filtered: the scrolling document is then the same view before and after.
    private static let names = [
        "vapor", "vapor-mac", "track", "rex", "app-foundation", "trail", "forum", "browser",
        "notes", "site", "tools", "infra", "docs", "games", "album", "atlas", "beacon", "canvas",
        "delta", "echo", "harbor", "lantern", "meadow", "orbit", "quartz", "signal", "tundra",
        "umbra", "vessel", "willow",
    ]

    private func items(matching query: String) -> [VaporMenuItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces).lowercased()
        var rows: [VaporMenuItem] = []
        if trimmed.isEmpty {
            rows.append(VaporMenuItem(id: "auto", title: "Auto", detail: "from the prompt", glyph: .search, action: {}))
        }
        for name in Self.names where trimmed.isEmpty || name.contains(trimmed) {
            rows.append(VaporMenuItem(id: "project.\(name)", title: name, detail: "~/src/\(name)", glyph: .folder, action: {}))
        }
        return rows
    }

    private func open(_ coordinator: VaporOverlayCoordinator) {
        coordinator.open(
            id: "projects",
            anchorRect: CGRect(x: 12, y: 48, width: 64, height: 22),
            minWidth: 340,
            maxWidth: 372,
            alignment: .leading,
            items: items(matching: ""),
            search: VaporMenuSearch(
                placeholder: "Search projects",
                emptyText: "No project matches",
                items: { [unowned self] in self.items(matching: $0) }
            )
        )
    }

    /// A menu host in a window that is never put on screen, and a way to draw it.
    private func host(_ coordinator: VaporOverlayCoordinator, height: CGFloat? = nil) -> (NSWindow, NSView) {
        let frame = NSRect(x: 0, y: 0, width: Self.size.width, height: height ?? Self.size.height)
        let view = NSHostingView(
            rootView: VaporMenuOverlayHost(coordinator: coordinator)
                .frame(width: frame.width, height: frame.height, alignment: .topLeading)
                .coordinateSpace(name: "vaporPanel")
                .preferredColorScheme(.dark)
        )
        view.frame = frame
        // Theme colors resolve against the AppKit appearance, as in the app's windows.
        view.appearance = NSAppearance(named: .darkAqua)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        return (window, view)
    }

    private func settle(_ view: NSView, seconds: TimeInterval = 0.25) {
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        view.layoutSubtreeIfNeeded()
    }

    // Keep the removal animation active without ordering a window on screen.
    private final class MenuWindow: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    private struct MenuTarget: NSViewRepresentable {
        let target: NSView
        func makeNSView(context: Context) -> NSView { target }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    func testDismissingAMenuReturnsTheNextClickDuringTheFade() throws {
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        XCTAssertEqual(app.activationPolicy(), .prohibited)
        let menus = VaporOverlayCoordinator()
        let target = NSView()
        let frame = CGRect(origin: .zero, size: Self.size)
        let host = NSHostingView(rootView: ZStack {
            MenuTarget(target: target)
            VaporMenuOverlayHost(coordinator: menus)
        }.background(VaporTheme.panelBg).coordinateSpace(name: "vaporPanel"))
        host.sizingOptions = []
        host.frame = frame
        let window = MenuWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        settle(host)
        let parent = try XCTUnwrap(host.superview)
        let point = parent.convert(CGPoint(x: 350, y: 440), from: host)
        XCTAssertTrue(host.hitTest(point) === target)

        let anchor = CGRect(x: 12, y: 48, width: 64, height: 22)
        for title in ["Projects", "Sessions"] {
            menus.open(id: title, anchorRect: anchor, items: [VaporMenuItem(id: title, title: title, action: {})])
            settle(host)
            _ = try draw(host, saveAs: "menu-open-" + title.lowercased())
            XCTAssertTrue(host.hitTest(point) === host)

            XCTAssertTrue(menus.handleHardwareKey(.escape))
            // Hit-test in the same turn. Waiting for the fade would hide a lost click.
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.hitTest(point) === target)
        }

        menus.showHoverCard(id: "details", anchorRect: anchor, prefersAbove: false,
                            interactive: true, content: AnyView(Text("Details").padding()))
        settle(host)
        XCTAssertTrue(host.hitTest(point) === host)
    }

    /// What the window server would show: each layer's stored contents, composited. Unlike
    /// `cacheDisplay`, this does not ask any view to draw again, so a layer that was never
    /// told to redraw shows up empty here as it does on screen.
    private func draw(_ view: NSView, saveAs name: String) throws -> NSBitmapImageRep {
        view.displayIfNeeded()
        let scale: CGFloat = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(Self.size.width * scale), pixelsHigh: Int(Self.size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
        context.scaleBy(x: scale, y: scale)
        if view.isFlipped || view.layer?.isGeometryFlipped == true {
            context.translateBy(x: 0, y: Self.size.height)
            context.scaleBy(x: 1, y: -1)
        }
        try XCTUnwrap(view.layer).render(in: context)
        let environment = ProcessInfo.processInfo.environment
        if let folder = environment["VLINT_WALK_DIR"] ?? environment["VAPOR_TEST_IMAGES"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        }
        return rep
    }

    /// The count of 28-point row bands, below the search field, that have text drawn in them.
    private func rowsDrawn(_ rep: NSBitmapImageRep) -> Int {
        let scale = CGFloat(rep.pixelsHigh) / Self.size.height
        var drawn = 0
        var band = 0
        while true {
            let top = Int((74 + 33 + 4 + CGFloat(band) * 28 + 8) * scale)
            let bottom = top + Int(12 * scale)
            guard bottom < rep.pixelsHigh else { break }
            var bright = 0
            for y in stride(from: top, to: bottom, by: 2) {
                for x in stride(from: Int(40 * scale), to: Int(200 * scale), by: 2) {
                    guard let colour = rep.colorAt(x: x, y: y) else { continue }
                    if colour.alphaComponent > 0.5,
                       colour.redComponent + colour.greenComponent + colour.blueComponent > 1.5 {
                        bright += 1
                    }
                }
            }
            if bright > 4 { drawn += 1 }
            band += 1
            if band > 20 { break }
        }
        return drawn
    }

    private func list(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.hasVerticalScroller { return scroll }
        for child in view.subviews {
            if let scroll = list(in: child) { return scroll }
        }
        return nil
    }

    @discardableResult
    private func checkList(_ view: NSView, atEnd: Bool = false) throws -> NSScrollView {
        let deadline = ContinuousClock.now + .seconds(1)
        repeat {
            view.layoutSubtreeIfNeeded()
            if let scroll = list(in: view), let document = scroll.documentView {
                let visible = scroll.contentView.bounds
                let distance = atEnd ? document.bounds.height - visible.maxY : visible.minY
                if visible.height > 0, document.bounds.height > visible.height, abs(distance) <= 1 { break }
            }
            settle(view, seconds: 0.005)
        } while ContinuousClock.now < deadline
        let scroll = try XCTUnwrap(list(in: view))
        let document = try XCTUnwrap(scroll.documentView)
        let visible = scroll.contentView.bounds
        XCTAssertGreaterThan(visible.height, 0)
        XCTAssertGreaterThan(document.bounds.height, visible.height)
        XCTAssertEqual(atEnd ? visible.maxY : visible.minY, atEnd ? document.bounds.height : 0, accuracy: 1)
        return scroll
    }

    func testSelectedOptionStartsInViewAndFollowsKeyboardWrap() throws {
        let coordinator = VaporOverlayCoordinator()
        var committed: [Int] = []
        let rows = (0..<20).map { index in
            VaporMenuItem(id: String(index), title: "Mac \(index)", isSelected: index == 19,
                          isDividerBefore: index.isMultiple(of: 3)) { committed.append(index) }
        }
        coordinator.open(id: "macs", anchorRect: .zero, items: rows)
        let (window, view) = host(coordinator)
        defer { window.contentView = nil }
        try checkList(view, atEnd: true)
        XCTAssertTrue(coordinator.handleHardwareKey(.downArrow))
        try checkList(view)
        XCTAssertTrue(coordinator.handleHardwareKey(.upArrow))
        try checkList(view, atEnd: true)
        XCTAssertTrue(coordinator.handleHardwareKey(.return))
        XCTAssertEqual(committed, [19])
        XCTAssertFalse(window.isVisible)
    }

    func testSearchRevealsItsNewFirstResultAfterScrolling() throws {
        let coordinator = VaporOverlayCoordinator()
        open(coordinator)
        let (window, view) = host(coordinator)
        defer { window.contentView = nil }
        var scroll = try checkList(view)
        for search in ["a", ""] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 96))
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
            coordinator.query = search
            scroll = try checkList(view)
            XCTAssertEqual(coordinator.highlightedIndex, 0)
        }
        XCTAssertFalse(window.isVisible)
    }

    func testSearchMenuFitsAShortViewport() throws {
        let coordinator = VaporOverlayCoordinator()
        open(coordinator)
        let (window, view) = host(coordinator, height: 200)
        defer { window.contentView = nil }
        let scroll = try checkList(view)
        let bounds = view.convert(scroll.bounds, from: scroll)
        XCTAssertTrue(bounds.minY >= 0 && bounds.maxY <= view.bounds.height)
        XCTAssertGreaterThan(bounds.height, 28)
        XCTAssertTrue(coordinator.handleHardwareKey(.upArrow))
        try checkList(view, atEnd: true)
        XCTAssertFalse(window.isVisible)
    }

    func testRowsAreDrawnAgainAfterTheSearchIsCleared() throws {
        let coordinator = VaporOverlayCoordinator()
        open(coordinator)
        let (window, view) = host(coordinator)
        defer { window.contentView = nil }
        settle(view)
        let fresh = rowsDrawn(try draw(view, saveAs: "menu-1-open"))
        XCTAssertGreaterThanOrEqual(fresh, 9, "the open menu fills its height with rows")

        coordinator.query = "a"
        settle(view)
        let filtered = rowsDrawn(try draw(view, saveAs: "menu-2-filtered"))
        XCTAssertEqual(filtered, fresh, "the filtered list still fills the menu")

        coordinator.query = ""
        settle(view)
        let cleared = rowsDrawn(try draw(view, saveAs: "menu-3-cleared"))
        XCTAssertEqual(cleared, fresh, "every row is back after the search is cleared")
    }
}
