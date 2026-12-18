// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
func pressHomeToBackground(_ app: XCUIApplication) -> Bool {
    pressHomeToBackground(state: { app.state }) {
        XCUIDevice.shared.press(.home)
        if app.wait(for: .runningBackground, timeout: 6) { return .runningBackground }
        return app.state
    }
}

// A busy simulator can ignore Home. Retry only that gesture, once, if
// Vapor is still in front after the wait. Never relaunch or replay a tap.
@MainActor
func pressHomeToBackground(state: () -> XCUIApplication.State,
                           pressHomeAndWait: () -> XCUIApplication.State) -> Bool {
    guard state() == .runningForeground else { return false }
    var result = pressHomeAndWait()
    if result == .runningForeground {
        // The first press may have taken effect just after the timeout.
        result = state()
        if result == .runningForeground { result = pressHomeAndWait() }
    }
    return result == .runningBackground || result == .runningBackgroundSuspended
}
