// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import WebKit
import XCTest
import VaporMacCore
@testable import VaporUI

@MainActor
final class PluginPanelPaletteTests: XCTestCase {
    func testEachPaletteProvidesNativeSurfacesAndReadableSecondaryInk() {
        for palette in VaporPalette.allCases {
            for dark in [false, true] {
                let colors = palette.spec(dark: dark)
                for contrast in [false, true] {
                    let css = VaporPluginPanelTheme(palette: palette, dark: dark, increasedContrast: contrast).stylesheet
                    for (role, value) in [("surface-panel", colors.black), ("surface-field", colors.dark),
                                          ("ink-secondary", contrast ? colors.ink : colors.inkMuted), ("accent", colors.accent)] {
                        XCTAssertTrue(css.contains("--vapor-" + role + ": " + String(format: "#%06x", value) + ";"),
                                      "\(palette) / dark=\(dark) / increased=\(contrast) / \(role)")
                    }
                }
            }
        }
    }

    func testChangingAppearancePreservesTheOpenGuestAndItsDraft() async throws {
        let html = #"<label>Caption <input id="caption"></label><strong style="color:rgb(1,2,3)">Chosen by the author</strong>"#
        @MainActor func panel(_ mode: ColorScheme, publisher: String = "example/café", source: String? = nil) -> some View {
            VaporSlotRenderer(node: .isolatedWebSurface(pluginId: publisher, title: "Captions", html: source ?? html, heightPt: 220)) {
                EmptyView()
            }.environment(\.colorScheme, mode)
        }
        let host = NSHostingView(rootView: panel(.light))
        let frame = NSRect(x: 0, y: 0, width: 340, height: 280)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        @MainActor func guest(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap { guest(in: $0) }.first
        }
        let web = try XCTUnwrap(guest(in: host))
        @MainActor func observe(_ expression: String, expected: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(8))
            var last: String?
            repeat {
                last = try? await web.evaluateJavaScript(expression) as? String
                if last == expected { return }
                try await Task.sleep(for: .milliseconds(25))
            } while clock.now < deadline
            XCTAssertEqual(last, expected)
        }
        try await observe("document.querySelector('#caption')?.tagName", expected: "INPUT")
        let viewport = try await web.evaluateJavaScript("document.head.querySelector('meta[name=viewport]')?.content ?? ''")
        XCTAssertEqual(viewport as? String, "width=device-width, initial-scale=1")
        let page = try XCTUnwrap(web.url)
        let palette = VaporAppearanceModel.shared.preference.palette
        let ink = "getComputedStyle(document.documentElement).getPropertyValue('--vapor-ink-primary').trim()"
        try await observe(ink, expected: String(format: "#%06x", palette.spec(dark: false).ink))
        _ = try await web.evaluateJavaScript("document.querySelector('#caption').value = 'My unsaved caption'")
        host.rootView = panel(.dark)
        host.layoutSubtreeIfNeeded()
        try await observe(ink, expected: String(format: "#%06x", palette.spec(dark: true).ink))
        try await observe("document.querySelector('#caption').value", expected: "My unsaved caption")
        try await observe("getComputedStyle(document.querySelector('strong')).color", expected: "rgb(1, 2, 3)")
        XCTAssertEqual(web.url, page)
        for mode: ColorScheme in [.light, .dark, .light] {
            host.rootView = panel(mode)
            host.layoutSubtreeIfNeeded()
        }
        try await observe(ink, expected: String(format: "#%06x", palette.spec(dark: false).ink))
        try await observe("document.querySelector('#caption').value", expected: "My unsaved caption")

        let secondPublisher = "example/cafe\u{301}"
        host.rootView = panel(.light, publisher: secondPublisher)
        host.layoutSubtreeIfNeeded()
        try await observe("document.querySelector('#caption')?.value", expected: "")
        let newOrigin = try XCTUnwrap(web.url)
        XCTAssertNotEqual(newOrigin.host, page.host)

        host.rootView = panel(.light, publisher: secondPublisher, source: html + "<p>Café</p>")
        host.layoutSubtreeIfNeeded()
        try await observe("document.querySelector('p')?.textContent.length.toString()", expected: "4")
        let originalPath = web.url?.path
        host.rootView = panel(.light, publisher: secondPublisher, source: html + "<p>Cafe\u{301}</p>")
        host.layoutSubtreeIfNeeded()
        try await observe("document.querySelector('p')?.textContent.length.toString()", expected: "5")
        XCTAssertNotEqual(web.url?.path, originalPath)
        XCTAssertEqual(web.url?.host, newOrigin.host)
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
    }
}
