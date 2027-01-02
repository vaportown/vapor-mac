// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
final class PromptDraftRecoveryTests: XCTestCase {
    // The first accessibility snapshot after launch can still show a moving
    // toolbar. Wait for the visible button to settle and send exactly one tap.
    @discardableResult
    private func openDraftAfterLaunch(in app: XCUIApplication) -> XCUIElement {
        let prompt = app.textViews["vapor.compose.prompt"]
        let button = app.buttons["New session"]
        guard waitForToolbarButton(button, in: app, timeout: 10) else {
            capture("ios-draft-missing-button", in: app)
            XCTFail("New session was not hittable after launch.")
            return prompt
        }
        tapSheetTarget(button, in: app, "New session")
        if !prompt.waitForExistence(timeout: 10) {
            capture("ios-draft-missing-prompt", in: app)
            XCTFail("The prompt did not appear after tapping New session.")
        }
        return prompt
    }

    private func newSession(automatic: Bool = false, malformedReply: Bool = false, meeting: Bool = false,
                            writing: String = "sample") -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        if meeting { app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "meeting-note" }
        if malformedReply { app.launchEnvironment["VAPOR_IOS_DRAFT_MALFORMED_REPLY"] = "1" }
        app.launch()
        let prompt = openDraftAfterLaunch(in: app)
        if automatic {
            let chooser = app.buttons["ios.target.mac"]
            if !chooser.isHittable { app.swipeUp() }
            XCTAssertTrue(chooser.wait(for: \.isHittable, toEqual: true, timeout: 5))
            chooser.tap()
            let automatic = app.buttons["ios.target.auto"]
            XCTAssertTrue(automatic.wait(for: \.isHittable, toEqual: true, timeout: 5))
            automatic.tap()
            XCTAssertTrue(automatic.waitForNonExistence(timeout: 5), "Mac picker did not close after choosing Auto.")
        }
        prompt.tap()
        // A newly created simulator can present the system keyboard's slide-to-type introduction.
        let keyboardIntroduction = app.otherElements["UIContinuousPathIntroductionView"]
        if keyboardIntroduction.waitForExistence(timeout: 2) {
            keyboardIntroduction.buttons["Continue"].tap()
        }
        if meeting {
            // A synthetic Shift-S can open the accent picker. Press each
            // visible key once, including the initial capital.
            let keyboard = app.keyboards.firstMatch
            let hide = app.buttons["Hide keyboard"]
            guard keyboard.waitForExistence(timeout: 5), waitForToolbarButton(hide, in: app, timeout: 5) else {
                capture("ios-meeting-keyboard", in: app)
                XCTFail("Expected the keyboard and Hide keyboard before entering the meeting draft.")
                return app
            }
            let complete = enterPromptKeys(writing, type: { tapLetter($0, on: keyboard) }) { prefix in
                guard waitForPromptValue(prefix, in: prompt), app.state == .runningForeground else { return false }
                return prefix == writing || (keyboard.exists && hide.exists && hide.isHittable)
            }
            guard complete else {
                capture("ios-meeting-key", in: app)
                XCTFail("The meeting prompt lost input or focus while entering the draft.")
                return app
            }
        } else {
            prompt.typeText(writing)
        }
        checkTyping(writing, in: prompt, app: app, name: "prompt")
        return app
    }

    // A keyboard can finish typing before accessibility reports the last edit.
    // Wait for the same field, without entering the text a second time.
    private func checkTyping(_ expected: String, in field: XCUIElement, app: XCUIApplication, name: String) {
        let first = field.value as? String
        if first != expected {
            capture("ios-\(name)-first-read", in: app)
            let complete = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: field)
            // Accessibility can finish the snapshot after the last predicate
            // poll. Check the actual final text even if the waiter timed out.
            _ = XCTWaiter.wait(for: [complete], timeout: 5)
            let last = field.value as? String
            guard last == expected else {
                capture("ios-\(name)-after-wait", in: app)
                return XCTFail("Expected \(expected). First read \(first ?? "<missing>"), last read \(last ?? "<missing>").")
            }
        }
        XCTAssertEqual(field.value as? String, expected)
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = name
        capture.lifetime = .keepAlways
        add(capture)
    }

    // Typing has already confirmed focus and the sample. The keyboard can close
    // before XCTest returns from waiting for the edit. Never refocus or retype.
    private func dismissDraftKeyboard(in app: XCUIApplication, retaining draft: String = "sample") {
        let hide = app.buttons["Hide keyboard"]
        let keyboard = app.keyboards.firstMatch
        let prompt = app.textViews["vapor.compose.prompt"]
        if hide.exists || keyboard.exists, waitForToolbarButton(hide, in: app, timeout: 5), hide.exists {
            // A quick tap left the accessory open after the last keystroke.
            // Confirm the draft at the settled button before one press.
            guard pressConfirmedButton(hide, in: app, "Hide keyboard", current: {
                prompt.exists && prompt.value as? String == draft
            }) else {
                capture("ios-draft-keyboard-target", in: app)
                return
            }
        }
        guard keyboard.waitForNonExistence(timeout: 8), hide.waitForNonExistence(timeout: 5),
              app.state == .runningForeground, prompt.exists, prompt.value as? String == draft,
              !keyboard.exists, !hide.exists else {
            capture("ios-draft-keyboard", in: app)
            return XCTFail("Expected the original sample draft with the keyboard and its toolbar dismissed.")
        }
    }

    // A dispatch warning can rebuild the header while the keyboard remains.
    // Aim at the new header's settled center. Never repeat a missing send.
    private func tapSend(in app: XCUIApplication) {
        let send = app.buttons["ios.prompt.send"]
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5), "Send did not become enabled after typing.")
        XCTAssertTrue(send.wait(for: \.isHittable, toEqual: true, timeout: 5), "The keyboard still covers Send.")
        tapSheetTarget(send, in: app, "Send prompt")
    }

    private func send(in app: XCUIApplication, expecting error: String,
                      retaining draft: String = "sample", capture name: String? = nil) -> XCUIElement {
        tapSend(in: app)
        let send = app.buttons["ios.prompt.send"]
        let failure = app.staticTexts[error]
        // A cold simulator showed the exact refusal in the failure
        // screenshot just after the 8-second wait. Wait for that label
        // on the original attempt, without repeating the action.
        guard failure.waitForExistence(timeout: 20) else {
            // Never repeat a send to diagnose a missing acknowledgement.
            capture("ios-send-missing", in: app)
            XCTFail("Missing send result: \(error)")
            return failure
        }
        if let name { capture(name, in: app) }
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Keyboard missing after the failed send.")
        XCTAssertFalse(failure.frame.isEmpty)
        XCTAssertGreaterThanOrEqual(failure.frame.minY, send.frame.maxY)
        let tabs = app.buttons["vapor.compact.tab.sessions"]
        let visibleBottom = min(tabs.frame.minY, keyboard.frame.minY)
        XCTAssertLessThanOrEqual(failure.frame.maxY, visibleBottom)
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Send stayed disabled after the failure.")
        XCTAssertEqual(app.textViews["vapor.compose.prompt"].value as? String, draft)

        let record = app.buttons["vapor.prompt.record"]
        let disclosure = app.staticTexts["Record keeps the mic on when you switch apps or lock the screen."]
        XCTAssertTrue(record.isHittable)
        assertTapTarget(record)
        XCTAssertTrue(disclosure.exists)
        XCTAssertFalse(disclosure.frame.isEmpty)
        XCTAssertGreaterThanOrEqual(disclosure.frame.minY, record.frame.maxY)
        XCTAssertLessThanOrEqual(disclosure.frame.maxY, visibleBottom,
                                 "Keep the full microphone disclosure above the tab bar and keyboard.")
        return failure
    }

    // The disposable simulator supplies recognized words and advances the
    // clock. It never opens the microphone or reaches the paired service.
    // spec[verify app.notes.transcribe] spec[verify app.notes.save] spec[verify app.notes.open]
    // spec[verify writing.meeting.recovery]
    func testInterruptedMeetingSaveOpensTheReviewedTranscriptAndPreservesPrompt() {
        addTeardownBlock { try QuestionFrame.endGroup(startingAt: "ios-notes-recovered") }
        let draft = "Sample"
        let app = newSession(meeting: true, writing: draft)
        // Hold the same screen through the host's capture on the owned simulator.
        // Other draft tests and failure diagnostics still use the app screenshot.
        func captureNote(_ name: String, onScreen: () -> Bool) {
            guard app.state == .runningForeground, onScreen() else {
                return XCTFail("Missing the expected screen before \(name).")
            }
            do {
                if let png = try QuestionFrame.request(name) {
                    let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                    attachment.name = name
                    attachment.lifetime = .keepAlways
                    add(attachment)
                } else {
                    capture(name, in: app)
                }
            } catch {
                return XCTFail("Could not capture \(name). \(error)")
            }
            XCTAssertEqual(app.state, .runningForeground, "Vapor left the foreground during \(name).")
            XCTAssertTrue(onScreen(), "Lost the expected screen during \(name).")
        }
        let first = "Pat opened the call. Ana reviewed the build."
        let full = first + " Jae closed the call."
        let prompt = app.textViews["vapor.compose.prompt"]
        dismissDraftKeyboard(in: app, retaining: draft)
        func tap(_ id: String) {
            let button = app.buttons[id]
            XCTAssertTrue(button.waitForExistence(timeout: 6), id)
            for _ in 0..<3 where !button.isHittable {
                if button.frame.midY < app.frame.midY { app.swipeDown() }
                else { app.swipeUp() }
            }
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 5), id)
            XCTAssertTrue(button.wait(for: \.isEnabled, toEqual: true, timeout: 5), id)
            assertTapTarget(button)
            button.tap()
        }
        tap("vapor.meeting.review")
        XCTAssertFalse(app.buttons["vapor.meeting.stop"].exists)
        tap("vapor.meeting.start")
        let status = app.staticTexts["vapor.meeting.status"]
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Meeting · microphone", timeout: 5))
        XCTAssertTrue(app.staticTexts["Pat opened the call."].waitForExistence(timeout: 5))
        tap("vapor.meeting.stop")
        XCTAssertTrue(app.buttons["vapor.meeting.resume"].waitForExistence(timeout: 6))
        let interrupted = app.staticTexts["vapor.meeting.interrupted"]
        XCTAssertFalse(interrupted.exists)
        tap("vapor.meeting.resume")
        tap("vapor.meeting.start")
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Meeting · microphone", timeout: 5))
        XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["vapor.meeting.stop"].isEnabled)
        app.terminate()
        app.launch()
        openDraftAfterLaunch(in: app)
        XCTAssertEqual(prompt.value as? String, draft)
        dismissDraftKeyboard(in: app, retaining: draft)
        XCTAssertFalse(status.exists)
        XCTAssertTrue(interrupted.waitForExistence(timeout: 6))
        XCTAssertEqual(interrupted.label, "Recording was interrupted. Review the transcript for gaps before saving.")
        tap("Review unsaved meeting")
        XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: 5))
        captureNote("ios-notes-recovered") { app.staticTexts[first].exists }
        tap("vapor.meeting.resume")
        XCTAssertFalse(status.exists)
        tap("vapor.meeting.start")
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Meeting · microphone", timeout: 5))
        XCTAssertTrue(app.staticTexts[full].waitForExistence(timeout: 5))
        tap("vapor.meeting.stop")
        XCTAssertTrue(interrupted.waitForExistence(timeout: 6))
        tap("vapor.meeting.save")
        func checkField(_ id: String, label: String) {
            let field = app.descendants(matching: .any).matching(identifier: id).firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5), id)
            XCTAssertTrue(field.elementType == .textField || field.elementType == .searchField, id)
            XCTAssertEqual(field.label, label)
            assertTapTarget(field)
        }
        checkField("vapor.notes.search", label: "Find a session or project")
        tap("vapor.notes.session.studio-build")
        checkField("vapor.notes.title", label: "Meeting title")
        tap("vapor.notes.save")
        let retry = app.buttons["vapor.notes.save"]
        XCTAssertTrue(retry.wait(for: \.label, toEqual: "Retry save and open", timeout: 6))
        XCTAssertEqual(prompt.value as? String, draft)
        captureNote("ios-notes-interrupted") { retry.label == "Retry save and open" }
        tap("vapor.notes.save")
        // The list of notes stays behind the opened note, disabled. Read the note itself.
        func shown(_ label: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label == %@ AND enabled == true", label)).element
        }
        let duration = shown("Duration")
        XCTAssertTrue(duration.waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "Duration")).count, 1,
                       "Rows behind an opened meeting stay out of accessibility.")
        XCTAssertEqual(duration.value as? String, "1:02:30")
        XCTAssertEqual(shown("Recorded in").value as? String, "iPhone")
        XCTAssertTrue(app.buttons["vapor.notes.back"].exists)
        XCTAssertTrue(app.staticTexts[full].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["A different meeting."].exists)
        captureNote("ios-notes-opened") { app.buttons["vapor.notes.back"].exists && app.staticTexts[full].exists }
        tap("vapor.notes.back")
        let notes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "vapor.notes.open.studio-build."))
        XCTAssertTrue(notes.element(boundBy: 1).waitForExistence(timeout: 6))
        XCTAssertEqual(notes.count, 2, "Retry must not create a third meeting.")
        tapSheetTarget(app.buttons["Back"], in: app, "Back to Sessions")
        let build = app.buttons["vapor.sessions.row.studio:studio-build"]
        XCTAssertTrue(build.wait(for: \.isHittable, toEqual: true, timeout: 8))
        tapSheetTarget(build, in: app, "Build iOS companion", titleBand: true)
        let panel = app.buttons["vapor.field.toggle"]
        let pinned = app.buttons["vapor.panel.tab.notes"]
        XCTAssertTrue(panel.wait(for: \.label, toEqual: "Expand Notes", timeout: 8))
        XCTAssertTrue(pinned.wait(for: \.isSelected, toEqual: true, timeout: 6))
        XCTAssertFalse(app.buttons["vapor.notes.refresh"].exists)
        XCTAssertFalse(app.staticTexts[full].exists)
        tapSheetTarget(pinned, in: app, "Reopen the Notes list")
        XCTAssertTrue(notes.element(boundBy: 1).waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["vapor.notes.back"].exists)
        XCTAssertEqual(notes.count, 2)
        // The interrupted handoff inserted Later meeting ahead of this one.
        let saved = notes.element(boundBy: 1).identifier
        XCTAssertNotEqual(saved, notes.element(boundBy: 0).identifier)
        captureNote("ios-notes-pinned") { notes.count == 2 && notes.element(boundBy: 1).identifier == saved }
        // The list is a separate search from the save destination. Submitting
        // its Return key keeps the query and never submits the covered prompt.
        checkField("vapor.notes.list.search", label: "Find a note by title")
        let findNote = app.descendants(matching: .any).matching(identifier: "vapor.notes.list.search").firstMatch
        XCTAssertTrue(findNote.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let keyboard = app.keyboards.firstMatch
        findNote.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6))
        findNote.typeText("later\n")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6))
        XCTAssertEqual(findNote.value as? String, "later")
        XCTAssertTrue(app.buttons[saved].waitForNonExistence(timeout: 5))
        XCTAssertEqual(notes.count, 1)
        XCTAssertFalse(app.buttons["vapor.notes.back"].exists)
        tap("vapor.notes.list.clear")
        XCTAssertTrue(app.buttons[saved].waitForExistence(timeout: 6))
        XCTAssertEqual(notes.count, 2)
        XCTAssertFalse(app.buttons["vapor.notes.list.clear"].exists)
        XCTAssertFalse(keyboard.exists)
        tapSheetTarget(app.buttons["Back"], in: app, "Leave Notes")
        let compose = app.buttons["New session"]
        XCTAssertTrue(compose.waitForExistence(timeout: 6))
        tapSheetTarget(compose, in: app, "New session")
        XCTAssertTrue(prompt.waitForExistence(timeout: 6))
        XCTAssertEqual(prompt.value as? String, draft)
        XCTAssertFalse(app.buttons["vapor.meeting.save"].exists)

        app.terminate()
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "meeting-removed"
        app.launch()
        XCTAssertTrue(app.buttons["vapor.sessions.row.studio:studio-review"].waitForExistence(timeout: 10))
        XCTAssertFalse(build.exists)
        openDraftAfterLaunch(in: app)
        dismissDraftKeyboard(in: app, retaining: draft)
        let library = app.buttons["vapor.notes.library"]
        let guidance = app.staticTexts["To read saved notes, choose an online device in the prompt’s Computer menu."]
        func recover() {
            XCTAssertTrue(library.waitForExistence(timeout: 6))
            XCTAssertFalse(guidance.exists)
            XCTAssertFalse(app.staticTexts[full].exists)
            tap("vapor.notes.library")
            XCTAssertTrue(notes.element(boundBy: 1).waitForExistence(timeout: 6))
            XCTAssertEqual(notes.count, 2)
            XCTAssertFalse(app.buttons["vapor.notes.back"].exists)
            checkField("vapor.notes.list.search", label: "Find a note by title")
            tapSheetTarget(app.buttons[saved], in: app, "Open the saved meeting from All notes")
            XCTAssertTrue(app.staticTexts[full].waitForExistence(timeout: 6))
            XCTAssertEqual(duration.value as? String, "1:02:30")
            XCTAssertEqual(shown("Recorded in").value as? String, "iPhone")
            XCTAssertFalse(app.staticTexts["A different meeting."].exists)
            XCTAssertEqual(prompt.value as? String, draft)
        }
        recover()
        captureNote("ios-notes-removed") { app.staticTexts[full].exists && !app.staticTexts["A different meeting."].exists }
        let picker = app.buttons["ios.target.mac"]
        func choose(_ id: String, _ name: String) {
            let page = app.scrollViews.containing(.button, identifier: "ios.target.mac").firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 5))
            // Drag in the document gutter, outside the nested transcript reader.
            for _ in 0..<3 where !picker.isHittable || !page.frame.intersection(app.frame).contains(picker.frame) {
                let below = picker.frame.midY > page.frame.midY
                let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: below ? 0.78 : 0.26))
                let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: below ? 0.26 : 0.78))
                start.press(forDuration: 0.1, thenDragTo: end)
            }
            XCTAssertTrue(page.frame.intersection(app.frame).contains(picker.frame))
            tapSheetTarget(picker, in: app, "Computer")
            let option = app.buttons[id]
            XCTAssertTrue(option.waitForExistence(timeout: 6))
            XCTAssertFalse(option.isSelected)
            tapSheetTarget(option, in: app, name)
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", name), object: picker)
            XCTAssertTrue(option.waitForNonExistence(timeout: 6))
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 6), .completed)
            XCTAssertTrue(app.buttons["vapor.notes.dismiss"].waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.staticTexts[full].exists)
            XCTAssertFalse(notes.firstMatch.exists)
            XCTAssertEqual(prompt.value as? String, draft)
        }
        choose("ios.target.auto", "Auto")
        XCTAssertFalse(library.exists)
        XCTAssertTrue(guidance.waitForExistence(timeout: 5))
        captureNote("ios-notes-auto") { guidance.exists && !library.exists }
        choose("ios.target.host.studio", "Mac Studio")
        recover()
        choose("ios.target.host.laptop", "MacBook")
        XCTAssertFalse(library.exists)
        XCTAssertTrue(guidance.waitForExistence(timeout: 5))
    }

    // spec[verify list.create-target] spec[verify compose.draft.recover]
    func testReviewPromptAsMissionAndReturnToNewSession() {
        let app = newSession(automatic: true)
        dismissDraftKeyboard(in: app)
        let review = app.buttons["vapor.session.draftBrief"]
        // Auto can route a session, but it cannot choose which Mac owns a Mission.
        XCTAssertFalse(review.exists)
        app.buttons["Cancel"].tap()
        app.buttons["MacBook"].tap()
        app.buttons["New session"].tap()
        let chooser = app.buttons["ios.target.mac"]
        if !chooser.isHittable { app.swipeUp() }
        chooser.tap()
        app.buttons["ios.target.host.laptop"].tap()
        XCTAssertFalse(review.exists)
        chooser.tap()
        app.buttons["ios.target.host.studio"].tap()
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        let tabs = app.buttons["vapor.compact.tab.sessions"]
        if !review.isHittable || review.frame.maxY > tabs.frame.minY { app.swipeUp() }
        XCTAssertTrue(review.isHittable)
        XCTAssertLessThanOrEqual(review.frame.maxY, tabs.frame.minY)
        assertTapTarget(review)
        capture("ios-mission-action", in: app)
        review.tap()
        XCTAssertTrue(app.staticTexts["New Mission"].waitForExistence(timeout: 8))
        let brief = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value == %@", "Brief", "sample")).firstMatch
        XCTAssertTrue(brief.waitForExistence(timeout: 5))
        let title = app.textFields["Title"]
        XCTAssertTrue(title.exists)
        XCTAssertEqual(title.value as? String ?? "", "")
        capture("ios-prompt-brief", in: app)
        title.tap()
        title.typeText("Review")
        checkTyping("Review", in: title, app: app, name: "title")
        app.buttons["Back"].tap()
        let alert = app.alerts.firstMatch
        let keep = alert.buttons["Keep editing"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        keep.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertEqual(title.value as? String, "Review")
        app.buttons["Back"].tap()
        let discard = alert.buttons["Discard edits"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        discard.tap()
        let prompt = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "sample")
        XCTAssertTrue(app.buttons["ios.prompt.send"].isEnabled)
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
        tapSend(in: app)
        XCTAssertTrue(failure.waitForExistence(timeout: 20))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        app.terminate()
        app.launch()
        openDraftAfterLaunch(in: app)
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
        let header = app.buttons["ios.prompt.send"]
        let keyboard = app.buttons["ios.prompt.keyboardAction"]
        XCTAssertTrue(header.wait(for: \.label, toEqual: "Review unconfirmed launch", timeout: 5))
        XCTAssertTrue(keyboard.wait(for: \.label, toEqual: "Review unconfirmed launch", timeout: 5))
        XCTAssertTrue(app.buttons["ios.prompt.checkSessions"].isHittable)
        assertTapTarget(keyboard)
        prompt.typeText("2")
        XCTAssertTrue(failure.waitForNonExistence(timeout: 5))
        XCTAssertTrue(header.wait(for: \.label, toEqual: "Send prompt", timeout: 5))
        XCTAssertTrue(keyboard.wait(for: \.label, toEqual: "Send prompt", timeout: 5))
        XCTAssertFalse(app.buttons["ios.prompt.checkSessions"].exists)
        XCTAssertEqual(prompt.value as? String, "sample2")
        tapSend(in: app)
        XCTAssertTrue(app.buttons["vapor.sessions.row.studio:confirmed-repeat"].waitForExistence(timeout: 8))
    }

    // spec[verify compose.send.observed-revision]
    // spec[verify library.capture.prompt-links+2]
    func testUnreadableResponseRequiresConfirmationOnlyAfterDispatch() {
        let link = "https://example.org/reading"
        let app = newSession(malformedReply: true, writing: link)
        let prompt = app.textViews["vapor.compose.prompt"]
        // Losing the capability GET does not start work. The next tap can make the first POST.
        let check = send(in: app, expecting: "Vapor couldn’t read the response from your computer. Tap Send to try again.",
                         retaining: link, capture: "ios-link-draft")
        let review = app.buttons["vapor.session.draftBrief"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        let warning = send(in: app, expecting: "Launch unconfirmed. Check Sessions before sending again.",
                           retaining: link)
        XCTAssertFalse(check.exists)
        XCTAssertTrue(review.waitForNonExistence(timeout: 5))
        tapSend(in: app)
        let cancel = app.alerts.firstMatch.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, link)
        XCTAssertFalse(app.buttons["vapor.sessions.row.studio:confirmed-repeat"].exists)
        // Only the second correctly attributed POST can produce the confirmed row.
        tapSend(in: app)
        let again = app.alerts.firstMatch.buttons["Send again"]
        XCTAssertTrue(again.waitForExistence(timeout: 5))
        again.tap()
        XCTAssertTrue(app.buttons["vapor.sessions.row.studio:confirmed-repeat"].waitForExistence(timeout: 8))
    }

    // spec[verify compose.send.observed-revision] spec[verify compose.draft.recover]
    func testOnlyAnExplicitChoiceRepeatsAnUnconfirmedLaunch() {
        let app = newSession(automatic: true)
        let warning = send(in: app, expecting: "Launch unconfirmed. Check Sessions before sending again.")
        let prompt = app.textViews["vapor.compose.prompt"]
        let alert = app.alerts.firstMatch
        let confirmed = app.buttons["vapor.sessions.row.studio:confirmed-repeat"]
        // Accessibility can expose the sheet before the warning text or actions.
        // Wait for each outcome once. Never repeat an action to recover a missing view.
        tapSend(in: app)
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Missing repeat warning on the first attempt.")
        let caution = alert.staticTexts["The original session may already be running. Sending again can start a second session."]
        XCTAssertTrue(caution.waitForExistence(timeout: 5), "The repeat warning omitted the duplicate launch risk.")
        capture("ios-send-repeat", in: app)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5), "Cancel did not dismiss the repeat warning.")
        XCTAssertTrue(warning.waitForExistence(timeout: 5), "Cancel lost the unconfirmed launch warning.")
        XCTAssertEqual(prompt.value as? String, "sample")
        app.terminate()
        app.launch()
        openDraftAfterLaunch(in: app)
        let open = app.buttons["New session"]
        XCTAssertTrue(warning.waitForExistence(timeout: 5), "Relaunch lost the unconfirmed launch warning.")
        XCTAssertEqual(prompt.value as? String, "sample")
        XCTAssertFalse(confirmed.exists)
        tapSend(in: app)
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Missing repeat warning after relaunch.")
        alert.buttons["Check Sessions"].tap()
        XCTAssertTrue(open.waitForExistence(timeout: 5), "Check Sessions did not return to Sessions.")
        // Auto could have chosen either Mac. The old Sessions filter selected only Mac Studio.
        let laptop = app.buttons["vapor.sessions.row.laptop:laptop-docs"]
        XCTAssertTrue(laptop.waitForExistence(timeout: 5), "Check Sessions did not show the other eligible Mac.")
        XCTAssertFalse(confirmed.exists)
        open.tap()
        XCTAssertTrue(warning.waitForExistence(timeout: 5), "Check Sessions lost the unconfirmed launch warning.")
        XCTAssertEqual(prompt.value as? String, "sample")
        let inspect = app.buttons["ios.prompt.checkSessions"]
        XCTAssertTrue(inspect.wait(for: \.isHittable, toEqual: true, timeout: 5))
        assertTapTarget(inspect)
        tapSheetTarget(inspect, in: app, "Check Sessions")
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(laptop.waitForExistence(timeout: 5))
        XCTAssertFalse(confirmed.exists)
        open.tap()
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String, "sample")
        tapSend(in: app)
        let repeatButton = alert.buttons["Send again"]
        XCTAssertTrue(repeatButton.waitForExistence(timeout: 5), "Missing explicit repeat action.")
        repeatButton.tap()
        // Only POST two can return this row. No other action should have repeated the launch.
        XCTAssertTrue(confirmed.waitForExistence(timeout: 8), "The explicit repeat did not return the new session.")
        open.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), "The prompt did not reopen after the confirmed launch.")
        // UIKit can omit the accessibility value of an empty text view.
        // Also check the send state and type into the field without clearing it.
        let value = prompt.value
        XCTAssertTrue(value == nil || value as? String == "", "The confirmed prompt was retained.")
        let send = app.buttons["ios.prompt.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled, "An empty prompt should not be sendable.")
        XCTAssertFalse(warning.exists)
        prompt.tap()
        prompt.typeText("fresh")
        checkTyping("fresh", in: prompt, app: app, name: "after-confirmation")
    }
}
