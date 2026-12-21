// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PhonePanelTests: XCTestCase {
    // spec[verify field.panel.height] spec[verify field.panel.above-title]
    // spec[verify field.tab.several] spec[verify field.tab.forum-pinned+2]
    // spec[verify ui.navigation.field-shortcut+2]
    func testReopenPinsOnlyInTheirOwnConversation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "mixed-grid"
        app.launch()
        let build = app.buttons["vapor.sessions.row.studio:studio-build"]
        let mission = app.buttons["vapor.grid.mission.studio.notes"]
        let back = app.buttons["Back"]
        let toggle = app.buttons["vapor.field.toggle"]
        let handle = app.descendants(matching: .any)["vapor.panel.height"]
        func button(_ id: String) -> XCUIElement { app.buttons["vapor.panel." + id] }
        let music = button("tab.music")
        let forum = button("tab.forum")

        func tap(_ element: XCUIElement, _ name: String, title: Bool = false) {
            XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 10), name)
            tapSheetTarget(element, in: app, name, titleBand: title)
        }
        func expect(_ name: String) {
            XCTAssertTrue(toggle.wait(for: \.label, toEqual: name, timeout: 8), name)
        }
        func shortcut(from previous: String, to current: String) {
            expect(previous)
            assertSheetTarget(toggle, previous)
            XCTAssertFalse(app.keyboards.firstMatch.exists)
            app.typeKey("j", modifierFlags: .command)
            expect(current)
            if current.hasPrefix("Expand ") {
                XCTAssertTrue(handle.waitForNonExistence(timeout: 6))
            } else {
                assertSheetTarget(handle, "Panel height after Command-J")
            }
        }
        func capture(_ name: String) {
            XCTAssertEqual(app.state, .runningForeground)
            let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                      uniformTypeIdentifier: "public.png")
            XCTAssertEqual(app.state, .runningForeground)
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        func checkPins() throws {
            expect("Expand Scores")
            let first = try XCTUnwrap(assertSheetTarget(music, "Scores"))
            let second = try XCTUnwrap(assertSheetTarget(forum, "Forum"))
            XCTAssertEqual(music.label, "Scores")
            XCTAssertTrue(music.isSelected)
            XCTAssertLessThanOrEqual(first.maxX, second.minX)
            XCTAssertLessThanOrEqual(second.maxY, back.frame.minY + 1)
            XCTAssertFalse(handle.exists)
        }

        tap(build, "Build iOS companion", title: true)
        expect("Expand Forum")
        tap(toggle, "Expand Forum")
        expect("Collapse Forum")
        XCTAssertTrue(forum.wait(for: \.isSelected, toEqual: true, timeout: 6))
        let before = try XCTUnwrap(assertSheetTarget(handle, "Panel height"))
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.12, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 70)))
        let after = try XCTUnwrap(assertSheetTarget(handle, "Resized panel"))
        XCTAssertGreaterThan(after.minY, before.minY + 32)
        XCTAssertLessThanOrEqual(toggle.frame.maxY, back.frame.minY + 1)
        tap(toggle, "Collapse Forum")
        expect("Expand Forum")
        XCTAssertTrue(handle.waitForNonExistence(timeout: 5))
        tap(toggle, "Open Forum at the saved height")
        let restored = try XCTUnwrap(assertSheetTarget(handle, "Reopened panel"))
        XCTAssertEqual(restored.minY, after.minY, accuracy: 1)
        shortcut(from: "Collapse Forum", to: "Expand Forum")
        shortcut(from: "Expand Forum", to: "Collapse Forum")
        XCTAssertEqual(handle.frame.minY, after.minY, accuracy: 1)
        XCTAssertTrue(forum.isSelected)
        capture("ios-tabs-sized")

        tap(button("new"), "New tab")
        tap(button("app.music"), "Music")
        tap(button("edit"), "Edit Music")
        tap(button("clear"), "Clear tab name")
        let field = app.textFields["vapor.panel.name"]
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        XCTAssertFalse(button("save").isEnabled)
        // Save can enable after the first letter. Wait for the entire name from this one edit.
        let name = "Scores"
        field.typeText(name)
        let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", name), object: field)
        let result = XCTWaiter.wait(for: [typed], timeout: 6)
        guard result == .completed || result == .timedOut else {
            return XCTFail("Tab name read interrupted (\(result)).")
        }
        XCTAssertEqual(field.value as? String, name)
        XCTAssertTrue(button("save").wait(for: \.isEnabled, toEqual: true, timeout: 6))
        let hide = app.buttons["vapor.form.hide-keyboard"]
        XCTAssertTrue(hide.wait(for: \.isHittable, toEqual: true, timeout: 10))
        guard pressConfirmedButton(hide, in: app, "Hide keyboard", current: {
            keyboard.exists && field.exists && field.value as? String == name
        }) else { return }
        guard keyboard.waitForNonExistence(timeout: 8) else {
            capture("ios-panel-keyboard-open")
            return XCTFail("One press on Hide keyboard left the keyboard open.")
        }
        XCTAssertFalse(hide.exists)
        XCTAssertEqual(field.value as? String, name)
        tap(button("earlier"), "Move earlier")
        XCTAssertTrue(app.staticTexts["vapor.panel.position"].wait(for: \.label, toEqual: "Tab 1 of 2", timeout: 6))
        XCTAssertFalse(button("earlier").isEnabled)
        capture("ios-tabs-edit")
        tap(button("save"), "Save tab")
        expect("Collapse Scores")
        tap(toggle, "Collapse Scores")
        try checkPins()
        capture("ios-tabs-pins")

        tap(back, "Leave the session")
        tap(mission, "Review release notes")
        expect("Expand Forum")
        XCTAssertFalse(music.exists)
        tap(toggle, "Open the Mission panel")
        tap(button("close"), "Close Forum")
        expect("Collapse Apps")
        XCTAssertFalse(forum.exists)
        XCTAssertTrue(button("app.forum").waitForExistence(timeout: 6))
        tap(toggle, "Collapse Apps")
        expect("Expand Apps")
        tap(back, "Leave the Mission")

        tap(build, "Return to the session", title: true)
        try checkPins()
        tap(music, "Open Scores")
        expect("Collapse Scores")
        XCTAssertEqual(try XCTUnwrap(assertSheetTarget(handle, "Saved height")).minY, after.minY, accuracy: 1)
        tap(button("edit"), "Edit Scores")
        tap(button("pin"), "Unpin tab")
        XCTAssertTrue(button("pin").wait(for: \.label, toEqual: "Pin tab", timeout: 5))
        tap(button("save"), "Keep Scores open without a pin")
        XCTAssertTrue(music.wait(for: \.isSelected, toEqual: true, timeout: 8))
        tap(back, "Leave the unpinned tab")
        tap(mission, "Reopen the Mission")
        expect("Expand Apps")
        tap(toggle, "Open Apps")
        shortcut(from: "Collapse Apps", to: "Expand Apps")
        shortcut(from: "Expand Apps", to: "Collapse Apps")
        XCTAssertTrue(button("app.forum").wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(forum.exists)
        XCTAssertFalse(music.exists)
        capture("ios-tabs-empty")

        tap(toggle, "Collapse the empty panel")
        tap(button("new"), "New Mission tab")
        tap(button("app.music"), "Music in the Mission")
        expect("Collapse Music")
        XCTAssertEqual(music.label, "Music")
        XCTAssertFalse(forum.exists)
        capture("ios-tabs-refilled")
        tap(back, "Leave the Mission tab")
        tap(build, "Verify the session", title: true)
        expect("Expand Forum")
        tap(toggle, "Open the remaining pin")
        XCTAssertTrue(forum.wait(for: \.isSelected, toEqual: true, timeout: 8))
        XCTAssertFalse(music.exists)
        capture("ios-tabs-unpinned")
    }
}
