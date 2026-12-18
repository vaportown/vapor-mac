// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ForumInlinePanelTests: XCTestCase {
    private func capture(_ name: String, in app: XCUIApplication) {
        guard app.state == .runningForeground || app.wait(for: .runningForeground, timeout: 5) else {
            return XCTFail("Vapor left the foreground before \(name).")
        }
        let attachment = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                       uniformTypeIdentifier: "public.png")
        XCTAssertEqual(app.state, .runningForeground, "Vapor left the foreground during \(name).")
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
        assertTapTarget(top)
        tapSheetTarget(app.buttons["vapor.apps.edit"], in: app, "Edit app")
        let list = app.buttons["vapor.apps.layout.list"]
        let cards = app.buttons["vapor.apps.layout.cards"]
        XCTAssertTrue(list.wait(for: \.isSelected, toEqual: true, timeout: 6))
        assertTapTarget(list)
        tapSheetTarget(cards, in: app, "Cards")
        XCTAssertTrue(cards.wait(for: \.isSelected, toEqual: true, timeout: 6))
        XCTAssertFalse(list.isSelected)
        capture("ios-apps-layout", in: app)
        back.tap()
        XCTAssertTrue(top.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(book.exists && book.isHittable)
        for _ in 0..<18 {
            if book.exists && book.isHittable && book.frame.maxY <= settings.frame.minY { break }
            app.swipeUp()
        }
        XCTAssertTrue(book.wait(for: \.isHittable, toEqual: true, timeout: 5))
        assertTapTarget(book)
        XCTAssertFalse(top.exists && top.isHittable)
        let bookY = book.frame.midY
        capture("ios-apps-later", in: app)
        book.tap()
        let title = app.textFields["vapor.apps.item.title"]
        XCTAssertTrue(title.wait(for: \.isHittable, toEqual: true, timeout: 5))
        checkFormFocus(title, text: "Inside a tide pool", in: app)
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

    // spec[verify forum.page.search] spec[verify forum.page.diagrams] spec[verify ui.focus.touch]
    func testFindAnIllustratedReplyBeyondTheFirstPageAndReturnToSearch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "forum-inline-panel"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "forum-sketch"
        app.launch()
        let field = app.textFields["vapor.forum.search"]
        let first = app.buttons["vapor.forum.thread.t"]
        let result = app.buttons["vapor.forum.thread.beta-04"]
        let keyboard = app.keyboards.firstMatch
        let toggle = app.buttons["vapor.forum.toggleMatches"]
        let zoom = app.buttons["vapor.sketch.zoom"]
        let source = app.buttons["vapor.sketch.source"]
        let description = app.staticTexts["vapor.sketch.description"]
        let json = app.staticTexts["vapor.sketch.json"]
        func checkPreview() {
            let caption = "Delivery path · The relay forwards alerts to your iPhone."
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", caption), object: result)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 6), .completed, result.label)
            XCTAssertFalse(result.label.contains("ariaLabel"))
            XCTAssertFalse(result.label.contains("\"layout\""))
            XCTAssertFalse(json.exists)
        }
        XCTAssertTrue(first.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6))
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: 17)).tap()
        let introduction = app.otherElements["UIContinuousPathIntroductionView"]
        if introduction.waitForExistence(timeout: 2) { introduction.buttons["Continue"].tap() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        // The system keyboard can appear before Forum reports search focus.
        let hideKeyboard = app.buttons["vapor.form.hide-keyboard"]
        XCTAssertTrue(hideKeyboard.wait(for: \.isHittable, toEqual: true, timeout: 8),
                      "Forum search did not take keyboard focus.")
        XCTAssertTrue(field.isEnabled && field.isHittable)
        field.typeText("delivery")
        let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'delivery'"), object: field)
        let input = XCTWaiter.wait(for: [typed], timeout: 6)
        if input != .completed, app.state == .runningForeground, field.exists, field.isHittable {
            let failure = XCTAttachment(data: field.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
            failure.name = "ios-forum-input-mismatch"
            failure.lifetime = .keepAlways
            add(failure)
        }
        XCTAssertEqual(input, .completed,
                       "Expected delivery in Forum search, read \(field.exists ? String(reflecting: field.value) : "<missing>").")
        tapSheetTarget(hideKeyboard, in: app, "Hide keyboard")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 8))
        XCTAssertTrue(first.waitForNonExistence(timeout: 5))
        XCTAssertTrue(result.wait(for: \.isHittable, toEqual: true, timeout: 8))
        checkPreview()
        let position = result.frame.midY
        capture("ios-sketch-result", in: app)
        tapSheetTarget(result, in: app, "Check notifications")
        XCTAssertTrue(zoom.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertEqual(toggle.label, "All saved posts")
        XCTAssertEqual(description.label, "The relay forwards alerts to your iPhone.")
        XCTAssertEqual(zoom.label, "Enlarge")
        XCTAssertFalse(app.staticTexts["Notification check 1"].exists)
        XCTAssertFalse(json.exists)
        capture("ios-sketch-drawing", in: app)

        tapSheetTarget(zoom, in: app, "Enlarge")
        XCTAssertTrue(zoom.wait(for: \.label, toEqual: "Fit drawing", timeout: 5))
        capture("ios-sketch-enlarged", in: app)
        tapSheetTarget(source, in: app, "Source")
        XCTAssertTrue(json.waitForExistence(timeout: 5))
        let authored = """
        {"layout":"sketch","id":"alerts","width":580,"height":152,"ariaLabel":"The relay forwards alerts to your iPhone.",
        "items":[{"kind":"box","x":18,"y":32,"width":182,"height":88,"text":"Relay"},
        {"kind":"arrow","points":[[214,76],[340,76]]},
        {"kind":"pill","x":354,"y":32,"width":208,"height":88,"color":"purple","text":"iPhone"}]}
        """
        XCTAssertTrue(json.label.utf8.elementsEqual(authored.utf8))
        XCTAssertEqual(description.label, "The relay forwards alerts to your iPhone.")
        XCTAssertFalse(zoom.exists)
        XCTAssertEqual(source.label, "Drawing")
        capture("ios-sketch-source", in: app)
        tapSheetTarget(source, in: app, "Drawing")
        XCTAssertTrue(json.waitForNonExistence(timeout: 5))
        XCTAssertEqual(zoom.label, "Fit drawing")
        tapSheetTarget(zoom, in: app, "Fit drawing")
        XCTAssertTrue(zoom.wait(for: \.label, toEqual: "Enlarge", timeout: 5))
        tapSheetTarget(toggle, in: app, "All saved posts")
        let firstPost = app.staticTexts["Notification check 1"]
        XCTAssertTrue(firstPost.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(app.frame.contains(firstPost.frame))
        XCTAssertEqual(toggle.label, "Show matches")
        // The page footer can preload reply 13 into the accessibility
        // tree. The drawing must be out of view when the thread opens.
        if zoom.exists {
            XCTAssertFalse(zoom.isHittable)
            XCTAssertFalse(app.frame.intersects(zoom.frame))
        }
        capture("ios-sketch-thread", in: app)
        tapSheetTarget(toggle, in: app, "Show matches")
        XCTAssertTrue(zoom.wait(for: \.isHittable, toEqual: true, timeout: 8))
        tapSheetTarget(app.buttons["vapor.forum.back"], in: app, "Threads")
        XCTAssertTrue(result.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(field.value as? String, "delivery")
        checkPreview()
        XCTAssertEqual(result.frame.midY, position, accuracy: 2)
        XCTAssertFalse(first.exists)
        XCTAssertFalse(keyboard.exists)
        capture("ios-sketch-return", in: app)
        tapSheetTarget(app.buttons["vapor.forum.clear"], in: app, "Clear Forum search")
        XCTAssertTrue(first.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertFalse(app.buttons["vapor.forum.clear"].exists)
    }

    // spec[verify forum.view.documents]
    func testReadAnAgentCardAndItsOriginalSourceInTheThread() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "forum-documents"
        app.launch()
        let toggle = app.buttons["vapor.forum.inlinePanel.source"]
        let source = app.staticTexts["vapor.forum.inlinePanel.json"]
        let unavailable = app.staticTexts["vapor.forum.inlinePanel.unavailable"]
        let result = app.staticTexts["Passed"]
        let back = app.buttons["vapor.forum.back"]
        func press(_ button: XCUIElement, _ label: String) {
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8), label)
            tapSheetTarget(button, in: app, label)
        }
        func checkCard() {
            XCTAssertTrue(result.waitForExistence(timeout: 10))
            XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Show source", timeout: 5))
            assertTapTarget(toggle)
            XCTAssertTrue(app.staticTexts["iPhone"].exists)
            XCTAssertFalse(source.exists)
            XCTAssertFalse(unavailable.exists)
        }
        checkCard()
        capture("ios-forum-card", in: app)
        press(toggle, "Show source")
        XCTAssertTrue(source.waitForExistence(timeout: 4))
        let raw = #"""
        ```vapor-view-v1
        {"kind":"key_value_card","title":"Build","rows":[["Target","iPhone"],["Result","Passed"]]}
        ```
        """#
        XCTAssertEqual(source.label, raw)
        XCTAssertEqual(toggle.label, "Show panel")
        XCTAssertFalse(result.exists)
        capture("ios-forum-code", in: app)
        press(toggle, "Show panel")
        checkCard()

        press(back, "Threads")
        let other = app.buttons["vapor.forum.thread.unsupported"]
        XCTAssertTrue(other.waitForExistence(timeout: 6))
        XCTAssertFalse(other.label.contains("vapor-view-v1"))
        XCTAssertFalse(toggle.exists)
        press(other, "Other report")
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertEqual(unavailable.label, "Vapor can’t display this panel. Here’s the original post.")
        let fallback = #"""
        ```vapor-view-v1
        {"kind":"unsupported","title":"Other report"}
        ```
        """#
        XCTAssertTrue(source.wait(for: \.label, toEqual: fallback, timeout: 5))
        XCTAssertFalse(toggle.exists)
        XCTAssertFalse(result.exists)
        capture("ios-forum-fallback", in: app)

        press(back, "Return to Threads")
        press(app.buttons["vapor.forum.thread.t"], "Build report")
        checkCard()
        capture("ios-forum-reopened", in: app)
    }
}
