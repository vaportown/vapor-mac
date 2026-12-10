// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ProjectChipTests: XCTestCase {
    func testFullProjectNameIsAccessibleInTheSessionListAndDetail() {
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        continueAfterFailure = false
        app.launch()
        let row = app.descendants(matching: .any).matching(identifier: "vapor.sessions.row.studio:studio-review").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertTrue(row.label.contains("Project vapor"), row.label)
        row.tap()
        let project = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Project vapor")).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 3))
    }
}
