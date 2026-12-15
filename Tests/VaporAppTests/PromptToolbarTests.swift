// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class PromptToolbarTests: XCTestCase {
    func testShortcutUsesTheWorkingBindingAndHidesUnavailableKeys() {
        let custom = ShortcutBinding(keyCode: 40, modifiers: [.command, .option], key: "K")
        var state = PanelShortcutState(setting: .binding(custom))
        XCTAssertEqual(DispatchBar.panelShortcut(state), custom.chord)
        state.apply(.binding(custom), replace: { _ in .inUse }, clear: {})
        XCTAssertNil(DispatchBar.panelShortcut(state))
        state.apply(.binding(custom), replace: { _ in nil }, clear: {})
        state.apply(.default, replace: { _ in .inUse }, clear: {})
        XCTAssertEqual(DispatchBar.panelShortcut(state), custom.chord)
        state.apply(.off, replace: { _ in nil }, clear: {})
        XCTAssertNil(DispatchBar.panelShortcut(state))
    }

    // spec[verify ui.button.icon] spec[verify ui.action.primary]
    func testPromptToolsStayAlignedAndKeepTheirTargets() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, page: .pool, tasks: [])
        XCTAssertFalse(store.allowConnections)
        store.modelPreference = .init(choice: .astra)
        let layouts: [(DispatchBar.Style, CGFloat)] = [(.flush, 396), (.field, 360), (.field, 620), (.flush, 300)]
        for (style, width) in layouts {
            var emptyHeight: CGFloat?
            for text in ["", "Review the last change"] {
                store.dispatchPrompt = text
                let bar = DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator(), style: style)
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.accessibilityEnabled, true)
                    .background(VaporTheme.panelBg)
                    .preferredColorScheme(.dark)
                let host = NSHostingView(rootView: bar)
                let size = NSSize(width: width, height: ceil(host.fittingSize.height))
                if let emptyHeight { XCTAssertEqual(size.height, emptyHeight, accuracy: 1) }
                else { emptyHeight = size.height }
                let frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                host.frame = frame
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                XCTAssertFalse(window.isVisible)
                let ids = ["vapor.dispatch.model", "vapor.prompt.expand", "vapor.prompt.history",
                           "vapor.dispatch.attach", "vapor.dispatch.dictate", "vapor.dispatch.send"]
                let frames = try ids.map { id in
                    let item = try SnapshotRenderer.element(in: host, id: id)
                    return try XCTUnwrap(item.accessibilityFrame?(), id)
                }
                if PanelShortcutController.shared.shownBinding == .default {
                    let shortcut = hint(in: host)
                    XCTAssertEqual(shortcut != nil, style == .flush && width == 396 && text.isEmpty)
                }
                if let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
                    let name = "prompt-\(Int(width))-\(text.isEmpty ? "empty" : "ready").png"
                    try SnapshotRenderer.writePNG(host, to: URL(fileURLWithPath: folder).appendingPathComponent(name), size: size)
                }
                for frame in frames.dropFirst().dropLast() {
                    XCTAssertEqual(frame.width, 28, accuracy: 0.5)
                    XCTAssertEqual(frame.height, 28, accuracy: 0.5)
                }
                for (prior, next) in zip(frames, frames.dropFirst()) {
                    XCTAssertGreaterThanOrEqual(next.minX, prior.maxX)
                    XCTAssertEqual(next.midY, prior.midY, accuracy: 1)
                }
                XCTAssertLessThanOrEqual(frames[5].minX - frames[4].maxX, 10)
            }
        }
    }

    private func hint(in item: NSObject, depth: Int = 0) -> NSObject? {
        if (item as AnyObject).accessibilityIdentifier?() == "vapor.dispatch.shortcut" { return item }
        guard depth < 30, let children = (item as AnyObject).accessibilityChildren?() as? [NSObject] else { return nil }
        for child in children {
            if let hint = hint(in: child, depth: depth + 1) { return hint }
        }
        return nil
    }
}
