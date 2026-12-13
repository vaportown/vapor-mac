// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class ComposerHistoryTests: XCTestCase {
    private func capture(_ name: String, in app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func reveal(_ control: XCUIElement, in app: XCUIApplication) {
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 5), control.identifier)
        for _ in 0..<5 where !control.isHittable {
            if control.frame.midY < scroll.frame.midY { scroll.swipeDown() }
            else { scroll.swipeUp() }
        }
        XCTAssertTrue(control.isHittable, control.identifier)
    }

    private func openHistory(in app: XCUIApplication) {
        let history = app.buttons["ios.prompt.history"]
        reveal(history, in: app)
        XCTAssertEqual(history.label, "Recent prompts")
        XCTAssertGreaterThanOrEqual(history.frame.height, 44)
        history.tap()
    }

    func testSearchingPastPromptsPreservesTheNewDraft() {
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        continueAfterFailure = false
        app.launch()
        let newSession = app.buttons["New session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 8))
        newSession.tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText("Unsent rehearsal note")
        let hideKeyboard = app.buttons["Hide keyboard"]
        XCTAssertTrue(hideKeyboard.waitForExistence(timeout: 4))
        hideKeyboard.tap()
        let search = app.textFields["vapor.composer.history.search"]
        XCTAssertFalse(search.exists)
        openHistory(in: app)
        reveal(search, in: app)
        search.tap()
        search.typeText("realy")
        let match = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Review relay changes")).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 6))
        XCTAssertEqual(editor.value as? String, "Unsent rehearsal note")
        capture("ios-recent-search", in: app)
    }

    // spec[verify compose.draft.recover]
    func testHistoryRecoversBothDraftsAcrossRelaunchWithoutSending() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        app.launch()
        let compose = app.buttons["New session"]
        XCTAssertTrue(compose.waitForExistence(timeout: 10))
        compose.tap()
        let editor = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        let original = "One"
        let later = "Two"
        editor.typeText(original)
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(later)
        XCTAssertEqual(editor.value as? String, later)
        app.buttons["Hide keyboard"].tap()
        app.buttons["Cancel"].tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(compose.waitForExistence(timeout: 10))
        compose.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, later)
        let use = app.buttons["vapor.composer.history.useDraft"]
        XCTAssertFalse(use.exists)
        XCTAssertFalse(app.buttons["Recover previous draft"].exists)
        let preview = app.buttons["vapor.composer.history.draft"]
        for expected in [original, later] {
            openHistory(in: app)
            reveal(preview, in: app)
            XCTAssertGreaterThanOrEqual(preview.frame.height, 44)
            XCTAssertFalse(use.exists)
            preview.tap()
            XCTAssertNotEqual(editor.value as? String, expected)
            reveal(use, in: app)
            XCTAssertGreaterThanOrEqual(use.frame.height, 44)
            if expected == original { capture("ios-recent-preview", in: app) }
            use.tap()
            let changed = expectation(for: NSPredicate(format: "value == %@", expected), evaluatedWith: editor)
            wait(for: [changed], timeout: 5)
            XCTAssertTrue(use.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.alerts.firstMatch.exists)
            XCTAssertTrue(app.buttons["ios.prompt.send"].isEnabled)
        }
    }

    // spec[verify ui.button.icon]
    // spec[verify files.definition.explicit-act]
    func testAttachmentHelpOpensNoPickerAndSwitchingMacDropsPhoneContext() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()
        let compose = app.buttons["New session"]
        XCTAssertTrue(compose.waitForExistence(timeout: 10))
        compose.tap()
        let editor = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        editor.typeText("Keep my draft")
        let keyboardTools = ["Hide keyboard", "Undo edit", "Redo edit", "Move up one line", "Move down one line"]
        for label in keyboardTools {
            let control = app.buttons[label]
            XCTAssertTrue(control.waitForExistence(timeout: 4))
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
        }
        app.buttons["Hide keyboard"].tap()
        let attach = app.buttons["ios.prompt.attach"]
        XCTAssertTrue(attach.waitForExistence(timeout: 8))
        XCTAssertEqual(attach.label, "Add attachment")
        for control in [attach, app.buttons["vapor.media.choose"], app.buttons["vapor.prompt.expand"]] {
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
        }
        let context = app.buttons["vapor.context.open"]
        XCTAssertFalse(context.exists)
        attach.press(forDuration: 0.65)
        let help = app.staticTexts["vapor.icon.tooltip"]
        XCTAssertTrue(help.waitForExistence(timeout: 2))
        XCTAssertEqual(help.label, attach.label)
        capture("ios-attach-hint", in: app)
        XCTAssertFalse(context.exists)
        attach.tap()
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        for name in ["Camera…", "Files…"] {
            let choice = app.buttons[name]
            XCTAssertTrue(choice.exists)
            XCTAssertGreaterThanOrEqual(choice.frame.height, 44)
            XCTAssertFalse(choice.isEnabled)
        }
        reveal(context, in: app)
        context.tap()
        let zone = app.buttons["Time zone"]
        reveal(zone, in: app)
        zone.tap()
        let add = app.buttons["vapor.context.add"]
        reveal(add, in: app)
        add.tap()
        let remove = app.buttons["Remove phone context"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Time zone UTC"].exists)
        XCTAssertEqual(editor.value as? String, "Keep my draft")
        app.buttons["ios.prompt.send"].tap()
        let confirm = app.alerts.firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(confirm.buttons["Share and send"].exists)
        confirm.buttons["Cancel"].tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertTrue(remove.exists)
        let mac = app.buttons["ios.target.mac"]
        for id in ["laptop", "studio"] {
            reveal(mac, in: app)
            mac.tap()
            let host = app.buttons["ios.target.host." + id]
            XCTAssertTrue(host.waitForExistence(timeout: 5))
            host.tap()
            XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.staticTexts["Time zone UTC"].exists)
            XCTAssertEqual(editor.value as? String, "Keep my draft")
        }
    }
}
