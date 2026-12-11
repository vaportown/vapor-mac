// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ReviewedSessionsTests: XCTestCase {
    func testReaderLaunchAndRelaunchKeepTheWorkspaceUnmounted() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-vapor.sessions.reviewed-mode", "YES"]
        // The ordinary workspace initializer rejects this value. Surviving a cold launch
        // therefore also verifies the reader never constructs that store, even offscreen.
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "owner-store-must-stay-unmounted"
        for _ in 0..<2 {
            app.launch()
            XCTAssertTrue(app.staticTexts["Reviewed Sessions"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["Choose view file"].exists)
            XCTAssertFalse(app.buttons["vapor.forum.inlinePanel.source"].exists)
            XCTAssertFalse(app.staticTexts["Passed"].exists)
            app.terminate()
        }
    }
}
