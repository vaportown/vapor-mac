// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ReviewedSessionsTests: XCTestCase {
    /// The companion script stages two files on a fresh signed-out simulator.
    func testOwnedFilesPickLayoutThenRestoreAfterReentry() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAPOR_REVIEWED_FILES"] == "1",
                          "Run scripts/test-ios-reviewed-files.py to stage the public locator and layout.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-vapor.sessions.reviewed-mode", "YES"]
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "owner-store-must-stay-unmounted"
        app.launch()
        func choose(_ name: String) {
            let browse = app.buttons["Browse"].firstMatch
            if browse.waitForExistence(timeout: 3) { browse.tap() }
            let location = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "On My iPhone")).firstMatch
            if location.waitForExistence(timeout: 2) { location.tap() }
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 6), app.debugDescription)
            row.tap()
        }
        let chooseView = app.buttons["Choose view file"]
        XCTAssertTrue(chooseView.waitForExistence(timeout: 8))
        chooseView.tap()
        choose("Vapor-Sessions-Fixture")
        let layout = app.buttons["scoped-sessions-open-layout"]
        XCTAssertTrue(layout.waitForExistence(timeout: 8), app.debugDescription)
        let restore = app.buttons["scoped-sessions-restore-layout"]
        XCTAssertFalse(restore.exists)
        layout.tap()
        choose("Vapor-Conversation-Layout")
        XCTAssertTrue(restore.waitForExistence(timeout: 10), app.debugDescription)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(restore.waitForExistence(timeout: 10), app.debugDescription)
        restore.tap()
        XCTAssertTrue(restore.waitForNonExistence(timeout: 6))
        XCTAssertTrue(layout.exists)
    }

    func testCancellingFilesReturnsToTheSameRestrictedSurface() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-vapor.sessions.reviewed-mode", "YES"]
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "owner-store-must-stay-unmounted"
        app.launch()
        let choose = app.buttons["Choose view file"]
        XCTAssertTrue(choose.waitForExistence(timeout: 10))
        for _ in 0..<2 {
            choose.tap()
            let cancel = app.buttons["Cancel"].firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 10))
            cancel.tap()
            XCTAssertTrue(choose.waitForExistence(timeout: 5))
            XCTAssertTrue(choose.isHittable)
        }
    }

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
