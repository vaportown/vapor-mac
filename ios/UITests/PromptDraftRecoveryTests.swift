// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PromptDraftRecoveryTests: XCTestCase {
    private func newSession(automatic: Bool = false, malformedReply: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        if malformedReply { app.launchEnvironment["VAPOR_IOS_DRAFT_MALFORMED_REPLY"] = "1" }
        app.launch()
        let newSession = app.buttons["New session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 10))
        newSession.tap()
        let prompt = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        if automatic {
            let chooser = app.buttons["ios.target.mac"]
            if !chooser.isHittable { app.swipeUp() }
            chooser.tap()
            app.buttons["ios.target.auto"].tap()
        }
        prompt.tap()
        // A newly created simulator can present the system keyboard's slide-to-type introduction.
        let keyboardIntroduction = app.otherElements["UIContinuousPathIntroductionView"]
        if keyboardIntroduction.waitForExistence(timeout: 2) {
            keyboardIntroduction.buttons["Continue"].tap()
        }
        prompt.typeText("sample")
        XCTAssertEqual(prompt.value as? String, "sample")
        return app
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = name
        capture.lifetime = .keepAlways
        add(capture)
    }

    private func send(in app: XCUIApplication, expecting error: String, capture name: String? = nil) -> XCUIElement {
        let send = app.buttons["ios.prompt.send"]
        XCTAssertTrue(send.isEnabled)
        send.tap()
        let failure = app.staticTexts[error]
        XCTAssertTrue(failure.waitForExistence(timeout: 8))
        if let name { capture(name, in: app) }
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists)
        XCTAssertFalse(failure.frame.isEmpty)
        XCTAssertGreaterThanOrEqual(failure.frame.minY, send.frame.maxY)
        XCTAssertLessThanOrEqual(failure.frame.maxY, app.buttons["vapor.compact.tab.sessions"].frame.minY)
        XCTAssertLessThanOrEqual(failure.frame.maxY, keyboard.frame.minY)
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        XCTAssertEqual(app.textViews["vapor.compose.prompt"].value as? String, "sample")
        return failure
    }

    // spec[verify writing.send.draft-only] spec[verify compose.draft.recover]
    func testEditingUndoRedoRefusedSendAndOrdinaryRelaunch() {
        let app = newSession()
        let prompt = app.textViews["vapor.compose.prompt"]
        app.buttons["Undo edit"].tap()
        XCTAssertNotEqual(prompt.value as? String, "sample")
        app.buttons["Redo edit"].tap()
        XCTAssertEqual(prompt.value as? String, "sample")
        // A named Mac requires a capability read. The preview refuses it before any dispatch.
        let failure = send(in: app, expecting: "You’re offline. Reconnect to send your prompt.", capture: "ios-send-failure")
        app.buttons["Cancel"].tap()
        let open = app.buttons["New session"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "sample")
        XCTAssertFalse(failure.exists)
        // Preflight failed before any launch. Sending again needs no duplicate warning.
        app.buttons["ios.prompt.send"].tap()
        XCTAssertTrue(failure.waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        XCTAssertEqual(prompt.value as? String, "sample")
        XCTAssertFalse(failure.exists)
    }

    // spec[verify writing.send.draft-only]
    func testLostLaunchReplyKeepsThePromptEditable() {
        // Auto reaches the dispatch POST. The preview drops its reply.
        let app = newSession(automatic: true)
        let failure = send(in: app, expecting: "Launch unconfirmed. Check Sessions before sending again.",
                           capture: "ios-send-unconfirmed")
        let prompt = app.textViews["vapor.compose.prompt"]
        prompt.typeText("2")
        XCTAssertTrue(failure.waitForNonExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "sample2")
        app.buttons["ios.prompt.send"].tap()
        XCTAssertTrue(app.buttons["vapor.sessions.row.studio:confirmed-repeat"].waitForExistence(timeout: 8))
    }

    // spec[verify compose.send.observed-revision]
    func testUnreadableResponseRequiresConfirmationOnlyAfterDispatch() {
        let app = newSession(malformedReply: true)
        // Losing the capability GET does not start work. The next tap can make the first POST.
        _ = send(in: app, expecting: URLError(.cannotParseResponse).localizedDescription)
        _ = send(in: app, expecting: "Launch unconfirmed. Check Sessions before sending again.")
        app.buttons["ios.prompt.send"].tap()
        let again = app.alerts.firstMatch.buttons["Send again"]
        XCTAssertTrue(again.waitForExistence(timeout: 5))
        again.tap()
        XCTAssertTrue(app.buttons["vapor.sessions.row.studio:confirmed-repeat"].waitForExistence(timeout: 8))
    }

    // spec[verify compose.send.observed-revision]
    func testOnlyAnExplicitChoiceRepeatsAnUnconfirmedLaunch() {
        let app = newSession(automatic: true)
        let warning = send(in: app, expecting: "Launch unconfirmed. Check Sessions before sending again.")
        let send = app.buttons["ios.prompt.send"]
        let prompt = app.textViews["vapor.compose.prompt"]
        let alert = app.alerts.firstMatch
        let confirmed = app.buttons["vapor.sessions.row.studio:confirmed-repeat"]
        send.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["The original session may already be running. Sending again can start a second session."].exists)
        capture("ios-send-repeat", in: app)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(warning.exists)
        XCTAssertEqual(prompt.value as? String, "sample")
        send.tap()
        alert.buttons["Check Sessions"].tap()
        let open = app.buttons["New session"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        // Auto could have chosen either Mac. The old Sessions filter selected only Mac Studio.
        XCTAssertTrue(app.buttons["vapor.sessions.row.laptop:laptop-docs"].waitForExistence(timeout: 5))
        XCTAssertFalse(confirmed.exists)
        open.tap()
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "sample")
        send.tap()
        alert.buttons["Send again"].tap()
        // Only POST two can return this row. No other action should have repeated the launch.
        XCTAssertTrue(confirmed.waitForExistence(timeout: 8))
        open.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "")
        XCTAssertFalse(warning.exists)
    }
}
