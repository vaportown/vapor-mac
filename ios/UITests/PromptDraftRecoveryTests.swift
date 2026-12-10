// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PromptDraftRecoveryTests: XCTestCase {
    func testEditingUndoRedoRefusedSendAndOrdinaryRelaunch() {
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
        // A newly created simulator can present the system keyboard's slide-to-type introduction.
        let keyboardIntroduction = app.otherElements["UIContinuousPathIntroductionView"]
        if keyboardIntroduction.waitForExistence(timeout: 2) {
            keyboardIntroduction.buttons["Continue"].tap()
        }
        prompt.typeText("sample")
        XCTAssertEqual(prompt.value as? String, "sample")
        app.buttons["Undo edit"].tap()
        XCTAssertNotEqual(prompt.value as? String, "sample")
        app.buttons["Redo edit"].tap()
        XCTAssertEqual(prompt.value as? String, "sample")
        // The preview transport refuses every request. The composer remains editable.
        let send = app.buttons["Dispatch session"]
        send.tap()
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        XCTAssertEqual(prompt.value as? String, "sample")
        app.terminate()
        app.launch()
        XCTAssertTrue(newSession.waitForExistence(timeout: 10))
        newSession.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        XCTAssertEqual(prompt.value as? String, "sample")
    }
}
