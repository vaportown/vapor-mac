// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class MissionScheduleTests: XCTestCase {
    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal] spec[verify mission.edit.metered+2]
    func testReviewOnePausedIntervalAndCheckALostReceiptWithoutSendingAgain() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "mission-schedule-review"
        app.launch()
        func capture(_ name: String) {
            XCTAssertEqual(app.state, .runningForeground)
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        func target(_ id: String, _ name: String) -> XCUIElement {
            let button = app.buttons[id]
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertTrue(button.isEnabled)
            assertSheetTarget(button, name)
            return button
        }
        let start = target("vapor.mission.schedule.edit", "Edit schedule")
        tapSheetTarget(start, in: app, "Edit schedule")
        let draft = app.descendants(matching: .any)["vapor.schedule.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 8))
        XCTAssertEqual(draft.value as? String, "Check every two hours.")
        let current = app.staticTexts["vapor.schedule.current"]
        XCTAssertEqual(current.label, "Current interval · 1 hour")
        XCTAssertTrue(app.staticTexts["This Mission will stay paused."].exists)
        XCTAssertTrue(app.staticTexts["Not enough fuel for the next run. Changing the interval won’t add fuel."].exists)
        XCTAssertTrue(app.staticTexts["Up to 3 fuel · 60 sec"].exists)
        let scan = app.buttons["vapor.schedule.scan"]
        let notice = app.staticTexts["vapor.schedule.result"]
        let match = app.staticTexts["vapor.schedule.match"]
        let request = app.buttons["vapor.schedule.confirm"]
        func preview(_ code: String) {
            tapSheetTarget(target("vapor.schedule.scan", "Scan Mac code"), in: app, "Scan Mac code")
            let simulated = target("vapor.schedule.fixture", "Use simulated Mac code")
            tapSheetTarget(simulated, in: app, "Use simulated Mac code")
            XCTAssertTrue(request.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(request.isEnabled)
            XCTAssertEqual(match.label, "Match " + code)
        }
        func closedPreview() {
            XCTAssertTrue(scan.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertEqual(current.label, "Current interval · 1 hour")
            XCTAssertEqual(draft.value as? String, "Check every two hours.")
            XCTAssertFalse(match.exists)
            XCTAssertFalse(request.exists)
            XCTAssertFalse(app.buttons["vapor.schedule.check"].exists)
            XCTAssertEqual(notice.label, "The preview closed. Your draft is still here. Helper used 0.375 fuel.")
        }
        XCTAssertTrue(scan.isHittable)
        capture("ios-interval-draft")
        preview("C64D210B")
        tapSheetTarget(target("vapor.schedule.close", "Close"), in: app, "Close")
        tapSheetTarget(target("vapor.mission.schedule.edit", "Edit schedule"), in: app, "Edit schedule")
        closedPreview()
        capture("ios-interval-return")

        preview("B65F3B18")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        closedPreview()
        capture("ios-interval-resume")

        preview("78DCA974")
        XCTAssertEqual(app.staticTexts["vapor.schedule.before"].label, "Before · 1 hour")
        XCTAssertEqual(app.staticTexts["vapor.schedule.after"].label, "After · 2 hours")
        XCTAssertEqual(app.staticTexts["vapor.schedule.wake"].label, "Stays paused. Scheduled time stays 2030-01-01 00:00:00 UTC.")
        XCTAssertEqual(app.staticTexts["vapor.schedule.usage"].label, "Helper used 0.375 fuel.")
        assertTapTarget(app.buttons["vapor.schedule.discard"])
        XCTAssertFalse(draft.exists)
        capture("ios-interval-review")
        tapSheetTarget(request, in: app, "Ask Mac to save")

        let check = target("vapor.schedule.check", "Check Mission")
        XCTAssertTrue(notice.label.hasPrefix("Couldn’t confirm the save."))
        XCTAssertTrue(notice.label.contains("0.375 fuel"))
        XCTAssertFalse(request.exists)
        XCTAssertFalse(scan.exists)
        capture("ios-interval-pending")
        tapSheetTarget(check, in: app, "Check Mission")
        XCTAssertTrue(current.waitForExistence(timeout: 8))
        XCTAssertEqual(current.label, "Current interval · 2 hours")
        XCTAssertTrue(notice.label.hasPrefix("The Mission changed."))
        XCTAssertTrue(notice.label.contains("0.375 fuel"))
        XCTAssertTrue(app.staticTexts["This Mission will stay paused."].exists)
        XCTAssertEqual(draft.value as? String, "Check every two hours.")
        XCTAssertFalse(check.exists)
        XCTAssertFalse(request.exists)
        capture("ios-interval-checked")
        tapSheetTarget(target("vapor.schedule.close", "Close"), in: app, "Close")
        XCTAssertTrue(start.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(check.exists)
    }
}
