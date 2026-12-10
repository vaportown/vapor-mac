// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class SessionRowActionTests: XCTestCase {
    func testLongPressAndSwipeOpenTheSameSessionActions() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()
        let row = app.descendants(matching: .any).matching(identifier: "vapor.sessions.row.studio:studio-review").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        back.tap()
        row.press(forDuration: 0.65)
        let open = app.buttons["Open session"]
        XCTAssertTrue(open.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Copy prompt"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.swipeLeft()
        XCTAssertTrue(open.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Copy prompt"].exists)
        open.tap()
        XCTAssertTrue(back.waitForExistence(timeout: 3))
    }
}
