// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class TranscriptDocumentTests: XCTestCase {
    // spec[verify compose.editor.round-trip]
    func testRestoreOnlyTheSelectedRecordingInAnEditedDocument() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "transcript-document"
        app.launch()
        defer { app.terminate() }

        let prompt = app.textViews["vapor.compose.prompt"]
        let expand = app.buttons["vapor.prompt.expand"]
        let previous = app.buttons["Previous recording"]
        let next = app.buttons["Next recording"]
        let restore = app.buttons["Restore original"]
        let first = "We tested the reconnect flow on the train. The prompt stayed in the editor through both tunnels."
        let second = "Move the recording controls above the keyboard so the stop button stays in reach."
        let summary = "Keep Stop above the keyboard."
        func document(_ take: String) -> String {
            ["Write the release notes from these recordings.", first, "Include the fix from design review.",
             take, "Use two bullet points."].joined(separator: "\n\n")
        }

        XCTAssertTrue(prompt.waitForExistence(timeout: 15))
        XCTAssertTrue(restore.waitForExistence(timeout: 10))
        XCTAssertEqual(prompt.value as? String, document(summary))
        XCTAssertTrue(app.staticTexts["Recording 2 of 2"].exists)
        XCTAssertTrue(app.staticTexts["Summary"].exists)
        XCTAssertFalse(next.isEnabled)
        XCTAssertFalse(app.buttons["vapor.prompt.stop"].exists)

        previous.tap()
        XCTAssertTrue(app.staticTexts["Recording 1 of 2"].waitForExistence(timeout: 5))
        XCTAssertFalse(previous.isEnabled)
        XCTAssertTrue(app.staticTexts["Transcript"].exists)
        XCTAssertFalse(restore.exists)
        XCTAssertEqual(prompt.value as? String, document(summary))
        next.tap()
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Recording 2 of 2"].exists)

        let expandedHeight = prompt.frame.height
        expand.tap()
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Expand prompt", timeout: 5))
        XCTAssertLessThan(prompt.frame.height, expandedHeight)
        XCTAssertEqual(prompt.value as? String, document(summary))
        expand.tap()
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Collapse prompt", timeout: 5))
        XCTAssertEqual(prompt.frame.height, expandedHeight, accuracy: 1)

        // Edit through UITextView while the second recording has a summary.
        prompt.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        let undo = app.buttons["Undo edit"]
        let redo = app.buttons["Redo edit"]
        prompt.typeKey(.downArrow, modifierFlags: .command)
        prompt.typeKey(.leftArrow, modifierFlags: .command)
        for _ in 0..<2 { prompt.typeKey(.leftArrow, modifierFlags: .option) }
        prompt.typeText("xyz")
        let edited = try XCTUnwrap(prompt.value as? String)
        XCTAssertTrue(edited.contains("xyz"))
        XCTAssertEqual(edited.replacingOccurrences(of: "xyz", with: ""), document(summary))
        XCTAssertFalse(restore.exists)
        undo.tap()
        XCTAssertEqual(prompt.value as? String, document(summary))
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Summary"].exists)
        // A hardware keyboard uses the same history as the software keyboard.
        prompt.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(prompt.value as? String, edited)
        XCTAssertFalse(restore.exists)
        prompt.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(prompt.value as? String, document(summary))
        XCTAssertTrue(restore.waitForExistence(timeout: 5))

        prompt.typeKey(.downArrow, modifierFlags: .command)
        let addition = " Include the date."
        prompt.typeText(addition)
        XCTAssertEqual(prompt.value as? String, document(summary) + addition)
        app.buttons["Hide keyboard"].tap()

        restore.tap()
        XCTAssertTrue(app.buttons["Summarize"].waitForExistence(timeout: 5))
        XCTAssertFalse(restore.exists)
        XCTAssertTrue(app.staticTexts["Recording 2 of 2"].exists)
        XCTAssertEqual(prompt.value as? String, document(second) + addition)

        // The editor's native undo stack must bring back the summary and its Restore action.
        prompt.tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Summary"].exists)
        XCTAssertTrue(app.staticTexts["Recording 2 of 2"].exists)
        XCTAssertEqual(prompt.value as? String, document(summary) + addition)

        // The programmatic replacement must leave native typing on the stack.
        // Keyboards may group a word or the entire addition into one operation.
        undo.tap()
        let beforeTyping = try XCTUnwrap(prompt.value as? String)
        XCTAssertTrue(beforeTyping.hasPrefix(document(summary)))
        XCTAssertTrue((document(summary) + addition).hasPrefix(beforeTyping))
        XCTAssertNotEqual(beforeTyping, document(summary) + addition)
        XCTAssertTrue(restore.exists)
        redo.tap()
        XCTAssertEqual(prompt.value as? String, document(summary) + addition)
        XCTAssertTrue(restore.exists)

        redo.tap()
        XCTAssertTrue(app.buttons["Summarize"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Transcript"].exists)
        XCTAssertFalse(restore.exists)
        XCTAssertEqual(prompt.value as? String, document(second) + addition)

        undo.tap()
        app.buttons["Hide keyboard"].tap()
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        restore.tap()
        XCTAssertEqual(prompt.value as? String, document(second) + addition)
        XCTAssertFalse(app.buttons["vapor.prompt.stop"].exists)
    }
}
