// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class MissionQuestionTests: XCTestCase {
    // spec[verify mission.reader.composer] spec[verify mission.reader.target]
    func testFindTheChatAfterLosingItsReceiptWithoutSendingAgain() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "mission-chat-unconfirmed"
        app.launch()
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        let check = app.buttons["vapor.mission.chat.check"]
        let send = app.buttons["vapor.mission.chat.send"]
        let previous = app.buttons["vapor.mission.chat.previous"]
        let prompt = app.descendants(matching: .any)["vapor.mission.chat"]
        XCTAssertTrue(check.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertEqual(prompt.value as? String, "Could the review run on Tuesday?")
        XCTAssertFalse(previous.exists)
        XCTAssertFalse(send.isEnabled)
        XCTAssertFalse(app.buttons["vapor.mission.chat.checked"].exists)
        assertTapTarget(check)
        capture("ios-mission-check")
        check.tap()
        XCTAssertTrue(previous.wait(for: \.isHittable, toEqual: true, timeout: 8))
        assertTapTarget(previous)
        XCTAssertTrue(app.staticTexts["Found your chat in Sessions."].exists)
        XCTAssertFalse(check.exists)
        XCTAssertFalse(app.buttons["vapor.mission.chat.checked"].exists)
        XCTAssertNotEqual(prompt.value as? String, "Could the review run on Tuesday?")
        XCTAssertFalse(send.isEnabled)
        XCTAssertEqual(send.label, "New chat")
        capture("ios-mission-found")

        // The read-only host rejects all writes. Explore the editor without
        // saving a change or starting another conversation.
        tapSheetTarget(app.buttons["Edit brief"], in: app, "Edit brief")
        checkFormFocus(app.textFields["Title"], text: "Keep onboarding clear", in: app)
        let work = app.buttons["vapor.mission.choice.Work class"]
        tapSheetTarget(work, in: app, "Work class")
        let choices = app.descendants(matching: .any).matching(identifier: "vapor.menu.mission-Work class").firstMatch
        XCTAssertTrue(choices.waitForExistence(timeout: 6))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertFalse(send.exists)
        capture("ios-mission-choices")
    }
}
