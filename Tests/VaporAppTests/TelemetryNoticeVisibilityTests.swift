// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
@testable import VaporApp

final class TelemetryNoticeVisibilityTests: XCTestCase {
    func testOnlyTheOpenKeyUnoccludedPanelCounts() {
        XCTAssertTrue(TelemetryNoticeVisibility.isOnScreen(popoverOpen: true, panelVisible: true, panelKey: true, panelUnoccluded: true))
        // Panel closed while the main window (or onboarding) is key: the panel is not key.
        XCTAssertFalse(TelemetryNoticeVisibility.isOnScreen(popoverOpen: false, panelVisible: false, panelKey: false, panelUnoccluded: false))
        XCTAssertFalse(TelemetryNoticeVisibility.isOnScreen(popoverOpen: true, panelVisible: true, panelKey: false, panelUnoccluded: true))
        XCTAssertFalse(TelemetryNoticeVisibility.isOnScreen(popoverOpen: true, panelVisible: true, panelKey: true, panelUnoccluded: false))
        XCTAssertFalse(TelemetryNoticeVisibility.isOnScreen(popoverOpen: false, panelVisible: true, panelKey: true, panelUnoccluded: true))
    }

    @MainActor
    func testClosedPanelNeverCountsWhileAnotherWindowIsKey() {
        // Never ordered in, like the panel after orderOut; nothing is put on screen.
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(TelemetryNoticeVisibility.isOnScreen(popoverOpen: false, panel: panel))
        XCTAssertFalse(TelemetryNoticeVisibility.isOnScreen(popoverOpen: true, panel: panel))
        XCTAssertFalse(TelemetryNoticeVisibility.isOnScreen(popoverOpen: true, panel: nil))
    }

    func testClosingThePanelRestartsTheCount() {
        var seen: Duration = .zero
        for _ in 0..<19 { seen = TelemetryNoticeVisibility.advance(seen, onScreen: true) }
        XCTAssertLessThan(seen, TelemetryNoticeVisibility.required)
        seen = TelemetryNoticeVisibility.advance(seen, onScreen: false)
        XCTAssertEqual(seen, .zero)
        for _ in 0..<20 { seen = TelemetryNoticeVisibility.advance(seen, onScreen: true) }
        XCTAssertEqual(seen, TelemetryNoticeVisibility.required)
    }
}
