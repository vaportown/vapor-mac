// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class SessionRowActionTests: XCTestCase {
    // spec[verify session.grid.activity] spec[verify approval-request.left-needs-you]
    func testOpenSessionTracksActivityAndRetiresOldRequests() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "1"
        app.launch()
        let row = app.descendants(matching: .any).matching(identifier: "vapor.sessions.row.studio:studio-build").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let heading = app.staticTexts["ios.activity.heading"]
        let message = app.staticTexts["ios.activity.message"]
        let help = app.staticTexts["ios.activity.guidance"]
        let updated = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Updated ")).firstMatch
        let rexInstructions = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "Rex", "Mac Studio"))
        func expect(_ title: String, _ text: String) {
            XCTAssertTrue(message.wait(for: \.label, toEqual: text, timeout: 8))
            XCTAssertTrue(message.isHittable)
            XCTAssertEqual(heading.label, title)
        }
        expect("Current turn", "Running commands")
        XCTAssertTrue(updated.exists)
        expect("Question", "Run the tests again?")
        XCTAssertTrue(help.label.contains("Rex"))
        XCTAssertEqual(rexInstructions.count, 1)
        XCTAssertTrue(app.buttons["Copy session info"].exists)
        expect("Permission", "Review the file change.")
        XCTAssertEqual(rexInstructions.count, 1)
        XCTAssertFalse(app.buttons["Allow once"].exists)
        expect("Updates paused", "Waiting for an update from Mac Studio.")
        XCTAssertFalse(updated.exists)
        XCTAssertFalse(app.staticTexts["Review the file change."].exists)
        if row.exists { XCTAssertFalse(row.label.contains("Review the file change.")) }
        XCTAssertFalse(help.exists)
        expect("Current turn", "Working")
        XCTAssertFalse(app.staticTexts["ios.session.state"].exists)
        XCTAssertFalse(help.exists)
        expect("Current turn", "Editing files")
        XCTAssertTrue(updated.exists)
        XCTAssertEqual(rexInstructions.count, 1)
    }

    func testHoldingAnIconShowsHelpAndASessionSupportsEdgeBack() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()

        let newSession = app.buttons["New session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 8))
        newSession.press(forDuration: 0.65)
        let tip = app.staticTexts["vapor.icon.tooltip"]
        XCTAssertTrue(tip.waitForExistence(timeout: 2))
        XCTAssertEqual(tip.label, "New session")
        XCTAssertFalse(app.buttons["Cancel"].exists)
        newSession.tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        cancel.tap()

        let row = app.descendants(matching: .any).matching(identifier: "vapor.sessions.row.studio:studio-review").firstMatch
        row.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        center.press(forDuration: 0.1, thenDragTo: right)
        XCTAssertTrue(back.exists)
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.45))
        edge.press(forDuration: 0.1, thenDragTo: center)
        XCTAssertTrue(row.waitForExistence(timeout: 3))
    }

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
