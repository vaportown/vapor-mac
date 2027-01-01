// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
final class ReviewedSessionsTests: XCTestCase {
    /// The companion script stages only synthetic files on a fresh signed-out simulator.
    private func choose(_ name: String, in app: XCUIApplication) {
        let browse = app.buttons["Browse"].firstMatch
        if browse.waitForExistence(timeout: 3) { browse.tap() }
        let location = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "On My iPhone")).firstMatch
        if location.waitForExistence(timeout: 2) { location.tap() }
        let row = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6), app.debugDescription)
        // Files can reflow the grid while loading thumbnails. Tap an actual
        // icon or filename, since the cell center can fall in the gap between them.
        XCTAssertTrue(row.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        let filename = row.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        if filename.exists, !filename.frame.isEmpty {
            filename.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            row.tap()
        }
        if !row.waitForNonExistence(timeout: 3) {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        }
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), app.debugDescription)
    }

    func testPreviewAudioInBackgroundWithoutChangingPrompt() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAPOR_REVIEWED_FILES"] == "1",
                          "Run scripts/test-ios-reviewed-files.py to stage the audio file.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        app.launch()
        let newSession = app.buttons["New session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 10))
        newSession.tap()
        let prompt = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        prompt.tap()
        let keyboardIntroduction = app.otherElements["UIContinuousPathIntroductionView"]
        if keyboardIntroduction.waitForExistence(timeout: 2) { keyboardIntroduction.buttons["Continue"].tap() }
        prompt.typeText("Keep this draft")
        let picker = app.buttons["vapor.media.choose"]
        XCTAssertTrue(picker.isEnabled)
        picker.tap()
        choose("Vapor-Audio-Preview", in: app)
        let preview = app.otherElements["vapor.media.preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 10), app.debugDescription)
        let play = preview.buttons["Play"].firstMatch
        let pause = preview.buttons["Pause"].firstMatch
        func reveal(_ control: XCUIElement) {
            // AVKit hides controls after a few seconds. Tap away from the button and scrubber.
            if control.waitForExistence(timeout: 2) { return }
            preview.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.25)).tap()
            XCTAssertTrue(control.waitForExistence(timeout: 4), app.debugDescription)
        }
        reveal(play)
        play.tap()
        reveal(pause)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        reveal(pause)
        let close = app.buttons["vapor.media.close"]
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "Keep this draft")
        XCTAssertFalse(preview.exists)
    }

    // spec[verify ui.layout.built-in]
    func testOwnedLocatorStaysRestrictedAfterReentry() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAPOR_REVIEWED_FILES"] == "1",
                          "Run scripts/test-ios-reviewed-files.py to stage the public locator.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-vapor.sessions.reviewed-mode", "YES"]
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "owner-store-must-stay-unmounted"
        app.launch()
        let chooseView = app.buttons["Choose view file"]
        XCTAssertTrue(chooseView.waitForExistence(timeout: 8))
        chooseView.tap()
        choose("Vapor-Sessions-Fixture", in: app)
        func checkReader() {
            let retry = app.buttons["scoped-sessions-retry"]
            XCTAssertTrue(retry.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertEqual(app.staticTexts["scoped-sessions-state"].label, "Sessions view unavailable")
            XCTAssertFalse(app.buttons["scoped-sessions-open-layout"].exists)
            XCTAssertFalse(app.buttons["scoped-sessions-restore-layout"].exists)
            XCTAssertFalse(app.buttons["scoped-sessions-fuel"].exists)
            XCTAssertFalse(app.buttons["New session"].exists)
        }
        checkReader()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        checkReader()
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
