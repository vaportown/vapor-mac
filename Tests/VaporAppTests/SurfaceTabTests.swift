// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI
import XCTest
@testable import VaporApp

final class SurfaceTabTests: XCTestCase {
    @MainActor
    func testDisabledActionsKeepTheirLabelVisible() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let file = temporarySnapshotURL()
        let size = CGSize(width: 108, height: 48)
        let send = VaporActionLabel(.send, disabledReason: "Write a prompt.")
        let view = send.button {}.buttonStyle(VaporActionButtonStyle(variant: send.variant(primary: .send)))
            .frame(width: size.width, height: size.height).background(VaporTheme.fieldBg)
        try SnapshotRenderer.renderPNG(view: view, to: file, size: size)
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
        // Check only the text, away from the button edges. Applying a second
        // opacity to an already muted color erased the letters in dark mode.
        var samples: [CGFloat] = []
        for y in (image.pixelsHigh / 2 - 8)...(image.pixelsHigh / 2 + 8) {
            for x in (image.pixelsWide / 2 - 24)...(image.pixelsWide / 2 + 24) {
                if let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                    samples.append(pixel.redComponent)
                }
            }
        }
        XCTAssertGreaterThan(try XCTUnwrap(samples.max()) - XCTUnwrap(samples.min()), 0.35)
    }

    @MainActor
    func testMacTabsKeepLoginsAndAppsInsideSettings() throws {
        let tabs = VaporSurfaceTabBar(selected: .sessions, sessions: 12, needsYou: 2, questions: 3) { _ in }
        let root = NSHostingView(rootView: tabs.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 360, height: 40)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = root
        root.frame = frame
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(VaporSurfaceTabBar.destinations, [.sessions, .forum, .settings])
        for tab in VaporSurfaceTabBar.destinations {
            let id = "vapor.compact.tab.\(tab.rawValue)"
            let element = try SnapshotRenderer.element(in: root, id: id)
            XCTAssertTrue(window.frame.contains(try XCTUnwrap(element.accessibilityFrame?())), id)
        }
    }

    func testCompactTabsExplainTheirCountEvenWhenTheBadgeIsCapped() {
        let sessions = VaporSurfaceTab.sessions
        let active = sessions.badge(sessions: 14, needsYou: 0)
        XCTAssertEqual(active.text, "9+")
        XCTAssertEqual(active.description, "14 active sessions")
        XCTAssertFalse(active.attention)
        let request = sessions.badge(sessions: 14, needsYou: 1)
        XCTAssertEqual(request.text, "1")
        XCTAssertEqual(request.description, "1 session needs you")
        XCTAssertTrue(request.attention)
        XCTAssertEqual(sessions.badge(sessions: 14, needsYou: 12).description, "12 sessions need you")
        XCTAssertEqual(sessions.badge(sessions: 1, needsYou: 0).description, "1 active session")
        XCTAssertNil(sessions.badge(sessions: 0, needsYou: 0).text)
        XCTAssertEqual(sessions.badge(sessions: 0, needsYou: 0).description, "0 active sessions")
    }

    func testOnlyForumShowsQuestions() {
        let forum = VaporSurfaceTab.forum.badge(sessions: 5, needsYou: 3, questions: 13)
        XCTAssertEqual(forum.text, "9+")
        XCTAssertTrue(forum.attention)
        XCTAssertEqual(forum.description, "13 unanswered questions")
        XCTAssertEqual(VaporSurfaceTab.forum.badge(questions: 1).description, "1 unanswered question")
        XCTAssertEqual(VaporSurfaceTab.pool.title, "Logins")
        XCTAssertEqual(VaporSurfaceTab.pool.rawValue, "pool")
        for tab in [VaporSurfaceTab.pool, .settings] {
            let empty = tab.badge(sessions: 5, needsYou: 3, questions: 7)
            XCTAssertNil(empty.text)
            XCTAssertEqual(empty.description, "")
            XCTAssertFalse(empty.attention)
        }
    }
}
