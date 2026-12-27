// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionHighlightTests: XCTestCase {
    @MainActor @Observable
    fileprivate final class Item {
        var key = UUID().uuidString
        var state = "Working"
        var label = "Build"
        var tint = Color.orange
        var foreground = true
        var current = true
    }

    private struct Row: View {
        let item: Item
        var body: some View {
            Text(verbatim: item.label)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .flashOnChange(of: item.state, key: item.key, current: item.current, tint: item.tint)
                .environment(\.controlActiveState, item.foreground ? .key : .inactive)
        }
    }

    private final class Fixture: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    // spec[verify ui.motion.reduced] spec[verify session.grid.activity]
    func testTheKeyMenuMayStayAboveAnotherApplication() {
        _ = NSApplication.shared
        final class Panel: NSPanel {
            var reportsKey = true
            var reportsVisible = true
            override var isKeyWindow: Bool { reportsKey }
            override var occlusionState: NSWindow.OcclusionState { reportsVisible ? [.visible] : [] }
        }
        let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        XCTAssertTrue(VaporMotion.acceptsActivity(in: panel, appActive: false))
        panel.reportsKey = false
        XCTAssertFalse(VaporMotion.acceptsActivity(in: panel, appActive: true))
        panel.reportsKey = true
        panel.reportsVisible = false
        XCTAssertFalse(VaporMotion.acceptsActivity(in: panel, appActive: false))
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        }
        CATransaction.flush()
    }

    private func highlights(_ layer: CALayer) -> [CALayer] {
        let active = layer.animation(forKey: "sessionChange") == nil ? [] : [layer]
        return active + (layer.sublayers ?? []).flatMap { highlights($0) }
    }

    // spec[verify ui.motion.reduced] spec[verify session.grid.activity]
    func testOnlyTheSessionThatChangedGetsACompositedHighlight() async throws {
        _ = NSApplication.shared
        let item = Item()
        let host = NSHostingView(rootView: Row(item: item))
        host.sizingOptions = []
        host.wantsLayer = true
        let rect = NSRect(x: 0, y: 0, width: 312, height: 52)
        let window = Fixture(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settle(host)
        let root = try XCTUnwrap(host.layer)
        XCTAssertTrue(highlights(root).isEmpty)
        item.label = "Build other files"
        await settle(host)
        XCTAssertTrue(highlights(root).isEmpty)
        item.state = "Waiting"
        await settle(host)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            XCTAssertTrue(highlights(root).isEmpty)
            return
        }
        let first = try XCTUnwrap(highlights(root).first)
        XCTAssertEqual(highlights(root).count, 1)
        let fade = try XCTUnwrap(first.animation(forKey: "sessionChange") as? CABasicAnimation)
        XCTAssertEqual(fade.keyPath, "opacity")
        XCTAssertEqual(fade.duration, SessionListMotion.flashDuration)
        XCTAssertEqual((fade.fromValue as? NSNumber)?.doubleValue, 0.16)
        XCTAssertEqual((fade.toValue as? NSNumber)?.doubleValue, 0)
        XCTAssertEqual(first.opacity, 0)
        XCTAssertEqual(first.cornerRadius, 6)
        XCTAssertEqual(first.bounds.size, rect.size)
        let view = try XCTUnwrap(first.superlayer?.delegate as? NSView)
        XCTAssertNil(view.hitTest(NSPoint(x: rect.midX, y: rect.midY)))
        XCTAssertFalse(view.isAccessibilityElement())
        let originalColor = try XCTUnwrap(first.backgroundColor)
        item.tint = .blue
        await settle(host)
        XCTAssertTrue(highlights(root).first === first)
        XCTAssertNotEqual(first.backgroundColor, originalColor)
        item.state = "Done"
        await settle(host)
        XCTAssertEqual(highlights(root).count, 1)
        // Reuse the same slot before the previous session's fade has ended.
        item.key = UUID().uuidString
        item.state = "Working"
        await settle(host)
        XCTAssertTrue(highlights(root).isEmpty)
        XCTAssertNil(first.animation(forKey: "sessionChange"))
        item.foreground = false
        item.state = "Waiting"
        await settle(host)
        XCTAssertTrue(highlights(root).isEmpty)
        item.foreground = true
        await settle(host)
        XCTAssertTrue(highlights(root).isEmpty)
        item.current = false
        item.state = "Done"
        await settle(host)
        item.current = true
        await settle(host)
        XCTAssertTrue(highlights(root).isEmpty)
        XCTAssertFalse(window.isVisible)
    }
}
