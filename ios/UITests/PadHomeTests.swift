// Copyright 2027 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
final class PadHomeTests: XCTestCase {
    // spec[verify ui.navigation.compact-detail] spec[verify session.panel.open]
    // spec[verify mission.grid.section] spec[verify ui.focus.touch]
    func testKeepTheSelectedReaderBesideTheListAcrossRotation() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "mixed-grid"
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app.launch()

        let window = app.windows.firstMatch
        let notes = app.buttons["vapor.grid.mission.studio.notes"]
        let session = app.buttons["vapor.sessions.row.studio:studio-build"]
        let paused = app.staticTexts["vapor · Paused"]
        let turn = app.staticTexts["ios.activity.heading"]

        func capture(_ name: String, list: XCUIElement, reader: XCUIElement) {
            let bounds = window.frame
            XCTAssertGreaterThanOrEqual(min(bounds.width, bounds.height), 750)
            XCTAssertTrue(list.isHittable)
            assertTapTarget(list)
            // Measure the list viewport. A row button excludes its trailing
            // actions and padding, so it can hide a divider too far right.
            let sidebar = app.scrollViews.containing(.button, identifier: list.identifier).firstMatch
            XCTAssertTrue(sidebar.exists)
            let viewport = sidebar.frame
            for title in ["Missions", "Working"] {
                let heading = sidebar.staticTexts[title].firstMatch
                XCTAssertTrue(heading.exists, "Missing sidebar heading \(title)")
                XCTAssertGreaterThanOrEqual(heading.frame.height, 11)
                XCTAssertGreaterThanOrEqual(heading.frame.minX, viewport.minX)
                XCTAssertLessThanOrEqual(heading.frame.maxX, viewport.maxX)
            }
            XCTAssertGreaterThanOrEqual(viewport.width, list.frame.width)
            XCTAssertLessThanOrEqual(viewport.maxX - bounds.minX, bounds.width * 0.46)
            XCTAssertLessThan(viewport.maxX, reader.frame.minX)
            XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(reader.frame))
            assertCompactTabs(in: app)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }

        XCTAssertTrue(notes.wait(for: \.isHittable, toEqual: true, timeout: 12))
        tapSheetTarget(notes, in: app, "Review release notes", titleBand: true)
        XCTAssertTrue(paused.waitForExistence(timeout: 8))
        XCTAssertGreaterThan(window.frame.height, window.frame.width)
        capture("ios-pad-portrait", list: notes, reader: paused)

        let wide = try await rotateWindow(window, landscape: true, seconds: 20) {
            notes.exists && paused.exists && notes.frame.maxX < paused.frame.minX
        }
        XCTAssertTrue(wide)
        capture("ios-pad-landscape", list: notes, reader: paused)
        tapSheetTarget(session, in: app, "Build iOS companion", titleBand: true)
        XCTAssertTrue(turn.waitForExistence(timeout: 8))
        XCTAssertEqual(turn.label, "Current turn")
        XCTAssertFalse(paused.exists)
        let portrait = try await rotateWindow(window, landscape: false, seconds: 20) {
            session.exists && turn.exists && session.frame.maxX < turn.frame.minX
        }
        XCTAssertTrue(portrait)
        XCTAssertFalse(paused.exists)
        capture("ios-pad-reader", list: session, reader: turn)
    }
}
