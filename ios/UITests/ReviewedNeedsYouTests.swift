// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ReviewedNeedsYouTests: XCTestCase {
    func testColdRequestAndRelaunchLeaveTheWorkspaceUnmounted() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-vapor.notification.reviewed-mode", "YES"]
        // The owner initializer rejects this value if the restricted launch accidentally reaches it.
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "owner-store-must-stay-unmounted"
        for _ in 0..<2 {
            app.launch()
            XCTAssertTrue(app.staticTexts["Reviewed Needs You request"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["Choose request file"].exists)
            XCTAssertTrue(app.buttons["Return to workspace"].exists)
            XCTAssertFalse(app.buttons["notification-form-confirm"].exists)
            XCTAssertFalse(app.buttons["Check current request"].exists)
            app.terminate()
        }
    }
}
