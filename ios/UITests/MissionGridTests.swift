// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
final class MissionGridTests: XCTestCase {
    // spec[verify platform.launch.mvp]
    // spec[verify mission.reader.latest] spec[verify summary.mission.replies]
    // spec[verify mission.grid.section] spec[verify ui.navigation.compact-detail]
    // spec[verify list.one] spec[verify ui.stats.compact]
    func testChooseAPausedMissionThenOpenTheSessionOfAWithdrawnMission() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "mixed-grid"
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app.launch()
        let notes = app.buttons["vapor.grid.mission.studio.notes"]
        let publish = app.buttons["vapor.grid.mission.studio.publish"]
        let build = app.buttons["vapor.sessions.row.studio:studio-build"]
        let other = app.buttons["vapor.sessions.row.studio:studio-review"]
        let paused = app.staticTexts["vapor · Paused"]
        let back = app.buttons["Back"]
        func capture(_ name: String) {
            XCTAssertEqual(app.state, .runningForeground)
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        func rotate(wide: Bool) async throws {
            let settled = try await rotateWindow(app.windows.firstMatch, landscape: wide, seconds: 20) {
                wide ? (notes.exists && paused.exists && notes.frame.maxX < paused.frame.minX) : !notes.exists
            }
            guard settled else { return XCTFail("Mission detail did not settle in the expected layout.") }
            assertCompactTabs(in: app)
        }

        for row in [notes, publish, build, other] {
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 8))
            assertTapTarget(row)
        }
        // A compressed 44-point target can pass the ordering checks while
        // its title draws over the Mission. Both rows include activity cards.
        let nested = try XCTUnwrap(assertSheetTarget(build, "Build iOS companion"))
        let ordinary = try XCTUnwrap(assertSheetTarget(other, "Review relay changes"))
        XCTAssertGreaterThanOrEqual(nested.height, 78)
        XCTAssertGreaterThanOrEqual(ordinary.height, 78)
        XCTAssertLessThan(notes.frame.maxY, publish.frame.minY)
        XCTAssertLessThan(publish.frame.maxY, nested.minY)
        XCTAssertLessThan(nested.maxY, ordinary.minY)
        XCTAssertGreaterThan(nested.minX, ordinary.minX)
        XCTAssertEqual(app.buttons.matching(identifier: build.identifier).count, 1)
        // The standard row makes room for a folded result. A Mission
        // without a result stays compact and still shows both fuel figures.
        XCTAssertEqual(notes.frame.height, 120, accuracy: 1)
        XCTAssertEqual(publish.frame.height, 72, accuracy: 1)
        for row in [notes, publish] {
            let fuel = row.label + " " + (row.value as? String ?? "")
            XCTAssertTrue(fuel.contains("12 fuel available"), fuel)
            XCTAssertTrue(fuel.contains("Daily 20"), fuel)
        }
        capture("ios-mixed-sessions")

        tapSheetTarget(notes, in: app, "Review release notes", titleBand: true)
        XCTAssertTrue(paused.waitForExistence(timeout: 8))
        XCTAssertTrue(notes.waitForNonExistence(timeout: 5))
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(app.staticTexts["12 fuel available"].exists)
        XCTAssertTrue(app.staticTexts["Manual"].exists)
        let result = app.buttons["vapor.mission.result"]
        let last = app.staticTexts["Confirm the two screenshots before publishing."]
        let fold = app.buttons["Collapse result"]
        XCTAssertTrue(result.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(result.value as? String, "Collapsed")
        XCTAssertTrue(result.label.contains("Last result"))
        XCTAssertTrue(result.label.contains("Checked the release checklist."))
        XCTAssertFalse(result.label.contains("Untrusted relay summary"))
        XCTAssertFalse(last.exists)
        XCTAssertFalse(fold.exists)
        capture("ios-mixed-paused")
        tapSheetTarget(result, in: app, "Last result")
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(result.value as? String, "Expanded")
        XCTAssertTrue(fold.isHittable)
        XCTAssertFalse(app.staticTexts["Untrusted relay summary"].exists)
        capture("ios-mixed-original")
        tapSheetTarget(fold, in: app, "Collapse result")
        XCTAssertTrue(last.waitForNonExistence(timeout: 6))
        XCTAssertEqual(result.value as? String, "Collapsed")
        XCTAssertFalse(fold.exists)
        try await rotate(wide: true)
        XCTAssertTrue(notes.isHittable)
        XCTAssertTrue(paused.isHittable)
        capture("ios-mixed-wide")
        try await rotate(wide: false)
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.45))
        edge.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
        XCTAssertTrue(publish.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(paused.exists)

        tapSheetTarget(publish, in: app, "Ship the build")
        XCTAssertTrue(app.staticTexts["This Mission is unavailable on the selected host."].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Reload Mission"].waitForExistence(timeout: 5))
        XCTAssertFalse(build.exists)
        capture("ios-mixed-withdrawal")
        tapSheetTarget(back, in: app, "Back to Sessions")
        XCTAssertTrue(notes.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(publish.waitForNonExistence(timeout: 8))
        XCTAssertTrue(build.wait(for: \.isHittable, toEqual: true, timeout: 8))
        let restored = try XCTUnwrap(assertSheetTarget(build, "Build iOS companion after withdrawal"))
        XCTAssertEqual(restored.minX, other.frame.minX, accuracy: 1)
        XCTAssertEqual(restored.height, nested.height, accuracy: 1)
        capture("ios-mixed-recovered")
        tapSheetTarget(build, in: app, "Build iOS companion", titleBand: true)
        // spec[verify session.panel.open]
        let current = app.staticTexts["ios.activity.heading"]
        XCTAssertTrue(current.waitForExistence(timeout: 8))
        XCTAssertEqual(current.label, "Current turn")
        XCTAssertFalse(paused.exists)
        capture("ios-mixed-session-detail")
    }

    // spec[verify mission.grid.section] spec[verify ui.stats.compact]
    func testReadMissionFuelAtAccessibilitySizes() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "mixed-grid"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let notes = app.buttons["vapor.grid.mission.studio.notes"]
        XCTAssertTrue(notes.wait(for: \.isHittable, toEqual: true, timeout: 12))
        let spoken = notes.label + " " + (notes.value as? String ?? "")
        for phrase in ["Review release notes", "12 fuel available", "Daily 20"] {
            XCTAssertTrue(spoken.contains(phrase), spoken)
        }
        // At the largest size the result, status and fuel need more than a fixed grid cell.
        XCTAssertGreaterThan(notes.frame.height, 120)
        assertTapTarget(notes)
        assertCompactTabs(in: app)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "ios-mixed-reading"
        image.lifetime = .keepAlways
        add(image)
    }
}
