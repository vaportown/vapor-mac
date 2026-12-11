// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ForumInlinePanelTests: XCTestCase {
    func testReadAnAgentCardAndItsOriginalSourceInTheThread() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "forum-inline-panel"
        app.launch()
        let toggle = app.buttons["vapor.forum.inlinePanel.source"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(toggle.frame.height, 44)
        XCTAssertTrue(app.staticTexts["Passed"].exists)
        let card = XCTAttachment(screenshot: app.screenshot())
        card.name = "forum-native-panel"
        card.lifetime = .keepAlways
        add(card)
        toggle.tap()
        let source = app.staticTexts["vapor.forum.inlinePanel.json"]
        XCTAssertTrue(source.waitForExistence(timeout: 4))
        let raw = #"""
        ```vapor-view-v1
        {"kind":"key_value_card","title":"Build","rows":[["Target","iPhone"],["Result","Passed"]]}
        ```
        """#
        XCTAssertEqual(source.label, raw)
        XCTAssertEqual(toggle.label, "Show panel")
        toggle.tap()
        XCTAssertTrue(app.staticTexts["Passed"].waitForExistence(timeout: 3))
        XCTAssertEqual(toggle.label, "Show source")
        XCTAssertFalse(source.exists)
    }
}
