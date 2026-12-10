// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PromptDraftRecoveryTests: XCTestCase {
    func testEditingUndoRedoRefusedSendAndOrdinaryRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "composer-keyboard"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        app.launch()
        // A newly created simulator can present the system keyboard's slide-to-type introduction.
        let keyboardIntroduction = app.otherElements["UIContinuousPathIntroductionView"]
        if keyboardIntroduction.waitForExistence(timeout: 2) {
            keyboardIntroduction.buttons["Continue"].tap()
        }
        let prompt = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        prompt.tap()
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
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        XCTAssertEqual(prompt.value as? String, "sample")
    }
}
