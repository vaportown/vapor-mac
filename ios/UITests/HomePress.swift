// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

enum BackgroundAction { case home, openSimulatorSettings }

@MainActor
func pressHomeToBackground(_ app: XCUIApplication, retry: BackgroundAction = .home) -> Bool {
    pressHomeToBackground(state: { app.state }, retry: retry) { action in
        #if targetEnvironment(simulator)
        switch action {
        case .home:
            XCUIDevice.shared.press(.home)
        case .openSimulatorSettings:
            // Use the owned simulator runner only. A simctl command
            // receipt does not establish that Vapor left the foreground.
            do {
                if try QuestionFrame.request("ios-interval-background") == nil {
                    XCUIDevice.shared.press(.home)
                }
            } catch {
                XCTFail("Could not switch away from the schedule preview. \(error)")
                return .unknown
            }
        }
        #else
        XCUIDevice.shared.press(.home)
        #endif
        if app.wait(for: .runningBackground, timeout: 6) { return .runningBackground }
        return app.state
    }
}

// Retry once only while Vapor is still in front. Notification checks need
// the Home screen, so they keep using Home for the second attempt too.
@MainActor
func pressHomeToBackground(state: () -> XCUIApplication.State,
                           retry: BackgroundAction = .home,
                           performAndWait: (BackgroundAction) -> XCUIApplication.State) -> Bool {
    guard state() == .runningForeground else { return false }
    var result = performAndWait(.home)
    if result == .runningForeground {
        // The first press may have taken effect just after the timeout.
        result = state()
        if result == .runningForeground { result = performAndWait(retry) }
    }
    return result == .runningBackground || result == .runningBackgroundSuspended
}
