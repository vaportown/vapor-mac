// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ComposerHistoryTests: XCTestCase {
    func testSearchingPastPromptsPreservesTheNewDraft() {
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        continueAfterFailure = false
        app.launch()
        let newSession = app.buttons["New session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 8))
        newSession.tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText("Unsent rehearsal note")
        let search = app.textFields["vapor.composer.history.search"]
        for _ in 0..<4 where !search.isHittable { app.swipeUp() }
        XCTAssertTrue(search.exists)
        search.tap()
        search.typeText("realy")
        let match = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Review relay changes")).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 6))
        XCTAssertEqual(editor.value as? String, "Unsent rehearsal note")
    }
}
