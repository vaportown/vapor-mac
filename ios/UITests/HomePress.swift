// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

enum BackgroundAction { case home, openSimulatorSettings }

// Only switch to Settings while it is still alive on the disposable
// simulator. If iOS reclaimed it, activate() would start a cold launch
// which can time out inside XCTest before Vapor's state is checked.
func scheduleRetry(settings state: XCUIApplication.State) -> BackgroundAction? {
    switch state {
    case .runningBackground, .runningBackgroundSuspended: .openSimulatorSettings
    case .runningForeground: nil
    default: .home
    }
}

@MainActor
func pressHomeToBackground(_ app: XCUIApplication, retry: BackgroundAction = .home) -> Bool {
    pressHomeToBackground(state: { app.state }, retry: retry) { action in
        #if targetEnvironment(simulator)
        switch action {
        case .home:
            XCUIDevice.shared.press(.home)
        case .openSimulatorSettings:
            let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
            let fallback = scheduleRetry(settings: settings.state)
            // The state lookup can outlast the original Home transition.
            let current = app.state
            guard current == .runningForeground else { return current }
            switch fallback {
            case .openSimulatorSettings: settings.activate()
            case .home: XCUIDevice.shared.press(.home)
            case nil: break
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
