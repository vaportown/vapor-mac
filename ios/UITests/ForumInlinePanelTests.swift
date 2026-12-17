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

    // spec[verify ui.navigation.compact-detail] spec[verify field.forum.discussions]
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
        let first = app.buttons["vapor.forum.thread.t"]
        let later = app.buttons["vapor.forum.thread.beta-16"]
        XCTAssertTrue(first.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(later.exists && later.isHittable)
        capture("ios-forum-threads", in: app)

        let settings = app.buttons["vapor.compact.tab.settings"]
        for _ in 0..<5 {
            if later.exists && later.isHittable && later.frame.maxY <= settings.frame.minY { break }
            app.swipeUp()
        }
        XCTAssertTrue(later.wait(for: \.isHittable, toEqual: true, timeout: 5), "Scrolling did not reveal the release thread.")
        XCTAssertFalse(first.exists && first.isHittable)
        let position = later.frame.midY
        capture("ios-forum-later", in: app)
        later.tap()
        XCTAssertTrue(threads.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(later.waitForNonExistence(timeout: 3), "The list remained accessible below the thread.")
        XCTAssertTrue(app.staticTexts["Verify the release build"].waitForExistence(timeout: 4))
        threads.tap()
        XCTAssertTrue(later.wait(for: \.isHittable, toEqual: true, timeout: 5), "Threads did not restore the release thread.")
        XCTAssertEqual(later.frame.midY, position, accuracy: 2, "Returning to Forum moved the release thread.")
        XCTAssertFalse(first.exists && first.isHittable)
        capture("ios-forum-return", in: app)

        settings.tap()
        let apps = app.buttons["ios.settings.apps"]
        XCTAssertTrue(apps.waitForExistence(timeout: 4))
        assertTapTarget(apps)
        capture("ios-apps-settings", in: app)
        apps.tap()
        XCTAssertTrue(app.buttons["vapor.apps.new"].waitForExistence(timeout: 8))
        XCTAssertTrue(settings.isSelected)
        capture("ios-apps-library", in: app)

        // spec[verify app.native.local+3]
        let reading = app.buttons["vapor.apps.row"]
        let back = app.buttons["vapor.apps.back"]
        let book = app.buttons["vapor.apps.item.book-68"]
        let top = app.buttons["vapor.apps.item.book-1"]
        XCTAssertTrue(reading.wait(for: \.isHittable, toEqual: true, timeout: 5))
        reading.tap()
        XCTAssertTrue(top.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(book.exists && book.isHittable)
        for _ in 0..<18 {
            if book.exists && book.isHittable && book.frame.maxY <= settings.frame.minY { break }
            app.swipeUp()
        }
        XCTAssertTrue(book.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(top.exists && top.isHittable)
        let bookY = book.frame.midY
        capture("ios-apps-later", in: app)
        book.tap()
        let title = app.textFields["vapor.apps.item.title"]
        XCTAssertTrue(title.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(title.value as? String, "Inside a tide pool")
        XCTAssertTrue(book.waitForNonExistence(timeout: 3))
        capture("ios-apps-editor", in: app)
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.45)))
        XCTAssertTrue(book.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(book.frame.midY, bookY, accuracy: 2, "Swiping back moved the book.")
        XCTAssertFalse(top.exists && top.isHittable)
        capture("ios-apps-return", in: app)
        back.tap()
        XCTAssertTrue(reading.wait(for: \.isHittable, toEqual: true, timeout: 5))
        back.tap()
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
