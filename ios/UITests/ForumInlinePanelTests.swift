// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ForumInlinePanelTests: XCTestCase {
    private func capture(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // spec[verify ui.navigation.compact-detail]
    func testSwipeFromThreadReturnsToForumThenOpenAppsFromSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "forum-inline-panel"
        app.launch()
        let threads = app.buttons["vapor.forum.back"]
        XCTAssertTrue(threads.waitForExistence(timeout: 10))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.45)))
        XCTAssertTrue(app.textFields["vapor.forum.search"].waitForExistence(timeout: 4))
        XCTAssertFalse(threads.exists)
        XCTAssertTrue(app.buttons["vapor.compact.tab.forum"].isSelected)
        XCTAssertFalse(app.buttons["vapor.compact.tab.apps"].exists)
        capture("ios-forum-threads", in: app)

        let settings = app.buttons["vapor.compact.tab.settings"]
        settings.tap()
        let apps = app.buttons["ios.settings.apps"]
        XCTAssertTrue(apps.waitForExistence(timeout: 4))
        assertTapTarget(apps)
        capture("ios-apps-settings", in: app)
        apps.tap()
        XCTAssertTrue(app.buttons["vapor.apps.new"].waitForExistence(timeout: 8))
        XCTAssertTrue(settings.isSelected)
        capture("ios-apps-library", in: app)
        app.buttons["vapor.apps.back"].tap()
        XCTAssertTrue(apps.waitForExistence(timeout: 4))
        app.buttons["vapor.compact.tab.sessions"].tap()
        XCTAssertTrue(app.buttons["vapor.compact.tab.sessions"].isSelected)
    }

    func testReadAnAgentCardAndItsOriginalSourceInTheThread() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "forum-inline-panel"
        app.launch()
        let toggle = app.buttons["vapor.forum.inlinePanel.source"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        assertTapTarget(toggle)
        XCTAssertTrue(app.staticTexts["Passed"].exists)
        capture("forum-native-panel", in: app)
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
