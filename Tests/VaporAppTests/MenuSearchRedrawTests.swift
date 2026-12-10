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
    private func host(_ coordinator: VaporOverlayCoordinator) -> (NSWindow, NSView) {
        let frame = NSRect(origin: .zero, size: Self.size)
        let view = NSHostingView(
            rootView: VaporMenuOverlayHost(coordinator: coordinator)
                .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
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
        if let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")
            try rep.representation(using: .png, properties: [:])?.write(to: url)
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
