// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PublicWorkflowTests: XCTestCase {
    func testOpenPinnedForumReferenceNavigateAndReturn() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "forum-workflow"
        app.launch()
        let open = app.buttons["workflow-open"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        XCTAssertTrue(open.label.contains("Summarize"))
        assertTapTarget(open)
        open.tap()
        let build = app.buttons["workflow-step-build"]
        XCTAssertTrue(build.waitForExistence(timeout: 6))
        build.tap()
        func reach(_ id: String) -> XCUIElement {
            let control = app.buttons[id]
            for _ in 0..<4 where !control.isHittable { app.swipeUp() }
            XCTAssertTrue(control.isHittable, id)
            return control
        }
        reach("workflow-back").tap()
        reach("workflow-example-test-fails").tap()
        let earlier = reach("workflow-earlier")
        XCTAssertFalse(earlier.isEnabled)
        reach("workflow-later").tap()
        XCTAssertTrue(earlier.isEnabled)
        reach("workflow-later").tap()
        let outcome = app.staticTexts["workflow-example-state"]
        XCTAssertEqual(outcome.label, "Summarize · skipped")
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "workflow-review-after-failed-test"
        image.lifetime = .keepAlways
        add(image)
        app.buttons["Done"].tap()
        XCTAssertTrue(open.waitForExistence(timeout: 3))
    }
}
