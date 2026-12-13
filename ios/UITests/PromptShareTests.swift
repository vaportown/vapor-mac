// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PromptShareTests: XCTestCase {
    private func capture(_ name: String) {
        let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                  uniformTypeIdentifier: "public.png")
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func compose() -> (XCUIApplication, String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        let id = UUID().uuidString
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = id
        app.launchEnvironment["VAPOR_IOS_SAMPLE_SHARE"] = "1"
        app.launch()
        let compose = app.buttons["New session"]
        XCTAssertTrue(compose.waitForExistence(timeout: 12))
        compose.tap()
        return (app, id)
    }

    private func chooseVapor(in app: XCUIApplication) {
        let choices = app.collectionViews["activityCollectionView"]
        XCTAssertTrue(choices.waitForExistence(timeout: 20), app.debugDescription)
        let activity = app.cells.matching(NSPredicate(format: "label == %@", "Vapor")).firstMatch
        if !activity.waitForExistence(timeout: 6) || !activity.isHittable {
            let more = choices.cells.matching(NSPredicate(format: "label == %@", "More")).firstMatch
            XCTAssertTrue(more.waitForExistence(timeout: 10), app.debugDescription)
            more.tap()
        }
        XCTAssertTrue(activity.waitForExistence(timeout: 8), app.debugDescription)
        activity.tap()
        XCTAssertTrue(app.buttons["vapor.share.save"].waitForExistence(timeout: 10), app.debugDescription)
    }

    func testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce() {
        let (app, id) = compose()
        let compose = app.buttons["New session"]
        let prompt = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        prompt.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        prompt.typeText("original writing")
        app.buttons["Hide keyboard"].tap()
        let share = app.buttons["vapor.fixture.share-link"]
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        share.tap()
        chooseVapor(in: app)
        let save = app.buttons["vapor.share.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10), app.debugDescription)
        capture("ios-share-extension")
        XCTAssertGreaterThanOrEqual(save.frame.height, 44)
        XCTAssertGreaterThan(save.frame.midY, app.frame.midY, "Save \(save.frame), screen \(app.frame)")
        save.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertEqual(prompt.value as? String, "original writing")
        app.terminate()
        app.launch()
        compose.tap()
        let add = app.buttons["vapor.share.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), app.debugDescription)
        let disclosure = app.staticTexts["Record keeps the mic on when you switch apps or lock the screen."]
        XCTAssertTrue(disclosure.exists)
        let reviewHeight = disclosure.frame.height
        capture("ios-share-review")
        add.tap()
        let combined = "original writing\n\nhttps://example.test/" + id
        XCTAssertEqual(prompt.value as? String, combined)
        app.terminate()
        app.launch()
        compose.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertEqual(prompt.value as? String, combined)
        XCTAssertFalse(add.exists)
        XCTAssertTrue(disclosure.exists)
        XCTAssertEqual(reviewHeight, disclosure.frame.height, accuracy: 0.5,
                       "Reviewing a link must leave room for the full recording disclosure.")
        capture("ios-share-restored")
    }

    func testTextShareCanBeCancelledAndThenAddedUsingTheNormalSessionsEntry() {
        let (app, _) = compose()
        let share = app.buttons["vapor.fixture.share-text"]
        share.tap()
        chooseVapor(in: app)
        app.buttons["vapor.share.cancel"].tap()
        app.terminate()
        app.launch()
        XCTAssertFalse(app.buttons["Review shared item"].exists)
        app.buttons["New session"].tap()
        share.tap()
        chooseVapor(in: app)
        app.buttons["vapor.share.save"].tap()
        app.terminate()
        app.launch()
        let review = app.buttons["Review shared item"]
        XCTAssertTrue(review.waitForExistence(timeout: 8), app.debugDescription)
        review.tap()
        app.buttons["vapor.share.add"].tap()
        XCTAssertEqual(app.textViews["vapor.compose.prompt"].value as? String, "A note from the share sheet.")
    }
}
