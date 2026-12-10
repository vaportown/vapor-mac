// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class SessionArchiveTests: XCTestCase {
    // spec[verify session.archive.list] spec[verify session.archive.stop-before-close]
    func testStopRequiresExplicitActionAndConfirmedArchiveCanBeUndone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-archive"
        app.launch()
        func row(_ id: String) -> XCUIElement {
            app.buttons["vapor.sessions.row.studio:" + id]
        }
        let working = row("studio-build")
        XCTAssertTrue(working.waitForExistence(timeout: 8))
        working.press(forDuration: 0.65)
        app.buttons["Archive session"].tap()
        let stop = app.buttons["Stop session"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(app.staticTexts["Stop requested. Archive the session after it stops."].waitForExistence(timeout: 5))
        app.buttons["OK"].tap()
        app.buttons["Back"].tap()
        XCTAssertTrue(working.exists)
        let ready = row("studio-review")
        ready.swipeLeft()
        app.buttons["Archive session"].tap()
        let archived = app.buttons["Archived sessions"]
        XCTAssertTrue(archived.waitForExistence(timeout: 5))
        XCTAssertFalse(ready.exists)
        archived.tap()
        let archivedRow = app.buttons["vapor.sessions.archived.studio:studio-review"]
        XCTAssertTrue(archivedRow.waitForExistence(timeout: 5))
        archivedRow.press(forDuration: 0.65)
        app.buttons["Unarchive"].tap()
        XCTAssertTrue(app.staticTexts["No archived sessions."].waitForExistence(timeout: 5))
        app.buttons["Back"].tap()
        XCTAssertTrue(ready.waitForExistence(timeout: 5))
    }
}
