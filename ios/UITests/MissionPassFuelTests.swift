// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class MissionPassFuelTests: XCTestCase {
    func testTappingFuelOpensTheComparisonAndReturnsToHistory() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "mission-pass-fuel"
        app.launch()
        let high = app.buttons["vapor.mission.pass-fuel.fuel-5"]
        XCTAssertTrue(high.waitForExistence(timeout: 8))
        XCTAssertTrue(high.label.contains("Percentile 100 among 5"))
        XCTAssertGreaterThanOrEqual(high.frame.width, 44)
        XCTAssertGreaterThanOrEqual(high.frame.height, 44)
        high.tap()
        let detail = app.staticTexts["vapor.mission.fuel-comparison"]
        XCTAssertTrue(detail.waitForExistence(timeout: 4))
        XCTAssertTrue(detail.label.contains("price basis journey-v1"))
        app.buttons["Done"].tap()
        let legacy = app.buttons["vapor.mission.pass-fuel.fuel-6"]
        XCTAssertTrue(legacy.waitForExistence(timeout: 4))
        legacy.tap()
        XCTAssertTrue(detail.waitForExistence(timeout: 4))
        XCTAssertEqual(detail.label, "5 Fuel. Price basis unavailable for this pass.")
    }
}
