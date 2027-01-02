// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
final class ComposerHistoryTests: XCTestCase {
    private func capture(_ name: String, in app: XCUIApplication) {
        guard app.state == .runningForeground || app.wait(for: .runningForeground, timeout: 5) else {
            return XCTFail("Vapor left the foreground before \(name).")
        }
        let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        XCTAssertEqual(app.state, .runningForeground, "Vapor left the foreground during \(name).")
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    // XCTest can find the toolbar before it has settled after launch or dismissal.
    // A window coordinate can be stale by the time XCTest delivers it.
    // Tap the settled toolbar item once and require each caller's editor.
    private func tapNewSession(in app: XCUIApplication, timeout: TimeInterval = 10,
                               file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons["New session"]
        guard waitForToolbarButton(button, in: app, timeout: timeout) else {
            capture("failed-new-session", in: app)
            return XCTFail("New session was unavailable on the Sessions screen.", file: file, line: line)
        }
        let window = app.windows.firstMatch
        let bounds = window.frame
        guard let frame = assertSheetTarget(button, "New session", file: file, line: line),
              app.state == .runningForeground, window.frame == bounds, bounds.contains(frame),
              button.isEnabled, button.isHittable, button.frame == frame else {
            capture("failed-new-session-target", in: app)
            return XCTFail("New session moved or became unavailable before the tap.", file: file, line: line)
        }
        button.tap()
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

    // Hittable alone permits a sliver of the button above the tabs.
    // Do not swipe or hide the keyboard to make the result pass.
    private func assertVisible(_ control: XCUIElement, in app: XCUIApplication, typing: Bool = false) {
        let scroll = app.scrollViews.containing(.button, identifier: "ios.prompt.history").firstMatch
        let keyboard = app.keyboards.firstMatch
        if typing { XCTAssertTrue(keyboard.waitForExistence(timeout: 5)) }
        XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let frame = control.frame
        let viewport = scroll.frame.intersection(app.frame)
        XCTAssertFalse(frame.isEmpty)
        XCTAssertTrue(viewport.contains(frame), "\(frame) outside \(viewport)")
        let tabs = app.buttons["vapor.compact.tab.sessions"]
        XCTAssertLessThanOrEqual(frame.maxY, tabs.frame.minY)
        if typing { XCTAssertLessThanOrEqual(frame.maxY, keyboard.frame.minY) }
    }

    private func openHistory(in app: XCUIApplication) {
        let history = app.buttons["ios.prompt.history"]
        reveal(history, in: app)
        XCTAssertEqual(history.label, "Recent prompts")
        assertTapTarget(history)
        history.tap()
    }

    // spec[verify ui.focus.touch] spec[verify ui.focus.navigation]
    func testLargerTextKeepsTabsNamedAndReachable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let sessions = app.buttons["vapor.compact.tab.sessions"]
        XCTAssertTrue(sessions.wait(for: \.isSelected, toEqual: true, timeout: 10))
        assertCompactTabs(in: app)
        let settings = app.buttons["vapor.compact.tab.settings"]
        settings.tap()
        XCTAssertTrue(settings.wait(for: \.isSelected, toEqual: true, timeout: 5))
        sessions.tap()
        XCTAssertTrue(sessions.wait(for: \.isSelected, toEqual: true, timeout: 5))
    }

    // spec[verify ui.focus.navigation] spec[verify ui.focus.touch] spec[verify session.grid.layout]
    func testFilteringTheListKeepsTheSearchAndReturnsToItsResults() {
        continueAfterFailure = false
        let app = XCUIApplication()
        // Give this interactive preview one actionable request.
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "session-filter"
        app.launch()
        let filter = app.buttons["ios.sessions.filter"]
        let clear = app.buttons["ios.sessions.filter.clear"]
        let waiting = app.buttons["vapor.sessions.row.studio:studio-review"]
        let working = app.buttons["vapor.sessions.row.studio:studio-build"]
        XCTAssertTrue(working.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(waiting.isHittable)
        assertTapTarget(filter)
        filter.tap()
        let needsYou = app.buttons["ios.sessions.filter.needsYou"]
        let all = app.buttons["ios.sessions.filter.all"]
        XCTAssertNotNil(assertSheetTarget(all, "All sessions"))
        XCTAssertTrue(all.isSelected)
        XCTAssertFalse(working.exists)
        XCTAssertNotNil(assertSheetTarget(app.buttons["ios.sessions.filter.working"], "Working"))
        XCTAssertNotNil(assertSheetTarget(needsYou, "Needs you"))
        XCTAssertEqual(needsYou.value as? String, "1 session")
        capture("ios-session-filter", in: app)
        tapSheetTarget(needsYou, in: app, "Needs you")
        XCTAssertTrue(clear.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(working.waitForNonExistence(timeout: 5))
        XCTAssertTrue(waiting.isHittable)
        XCTAssertEqual(clear.value as? String, "Needs you")
        assertTapTarget(clear)
        capture("ios-session-waiting", in: app)

        let search = app.descendants(matching: .any).matching(identifier: "ios.sessions.search").firstMatch
        search.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        search.typeText("build")
        let results = app.buttons["ios.sessions.results"]
        XCTAssertTrue(results.wait(for: \.isHittable, toEqual: true, timeout: 5))
        results.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 6))
        XCTAssertTrue(waiting.waitForNonExistence(timeout: 5))
        XCTAssertFalse(working.exists)
        clear.tap()
        XCTAssertTrue(working.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(search.value as? String, "build")
        XCTAssertFalse(waiting.exists)
        XCTAssertFalse(clear.exists)
    }

    // spec[verify ui.focus.navigation] spec[verify ui.focus.touch]
    func testSessionSearchAndVisibleActionsKeepTheFilter() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()
        let search = app.descendants(matching: .any).matching(identifier: "ios.sessions.search").firstMatch
        XCTAssertTrue(search.wait(for: \.isHittable, toEqual: true, timeout: 10))
        // UIKit can report only the text's frame. Exercise the hit area
        // above the text and inside the 44-point control directly.
        search.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 0, dy: -19)).tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        search.typeText("relay")
        let results = app.buttons["ios.sessions.results"]
        XCTAssertTrue(results.wait(for: \.isHittable, toEqual: true, timeout: 5))
        assertTapTarget(results)
        results.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let row = app.buttons["vapor.sessions.row.studio:studio-review"]
        let actions = app.buttons["ios.sessions.actions.studio:studio-review"]
        XCTAssertTrue(row.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(actions.isHittable)
        XCTAssertEqual(actions.label, "Session actions")
        XCTAssertEqual(actions.value as? String, "Review relay changes")
        assertTapTarget(row)
        assertTapTarget(actions)
        XCTAssertLessThanOrEqual(row.frame.maxX, actions.frame.minX + 0.5)
        actions.tap()
        let open = app.buttons["Open session"]
        let copy = app.buttons["Copy prompt"]
        assertSheetTarget(open, "Open session")
        assertSheetTarget(copy, "Copy prompt")
        assertSheetTarget(app.buttons["Close"], "Close")
        XCTAssertLessThanOrEqual(open.frame.maxY, copy.frame.minY + 0.5)
        capture("ios-session-actions", in: app)
        open.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 5))
        back.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "relay")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    // spec[verify ui.focus.touch]
    func testWithdrawingTheOnlySessionActionDismissesItsSheetAndKeepsTheRow() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "copy-only"
        app.launch()
        let actions = app.buttons["ios.sessions.actions.studio:studio-review"]
        XCTAssertTrue(actions.wait(for: \.isHittable, toEqual: true, timeout: 10), "Missing review actions before withdrawal.")
        actions.tap()
        let copy = app.buttons["Copy prompt"]
        assertSheetTarget(copy, "The sole Copy prompt action")
        XCTAssertFalse(app.buttons["Open session"].exists)
        let refresh = app.buttons["ios.preview.withdrawPrompt"]
        assertSheetTarget(refresh, "Withdraw prompt")
        let close = app.buttons["Close"]
        assertSheetTarget(close, "Close")
        refresh.tap()
        XCTAssertTrue(refresh.waitForNonExistence(timeout: 5), "The refresh control stayed visible after withdrawal.")
        XCTAssertTrue(close.waitForNonExistence(timeout: 5), "An empty session sheet stayed open.")
        XCTAssertFalse(copy.exists, "Copy prompt survived withdrawal.")
        let row = app.buttons["vapor.sessions.row.studio:studio-review"]
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5), "The original session row is unavailable.")
        XCTAssertTrue(actions.waitForNonExistence(timeout: 5), "The empty actions trigger stayed on the review row.")
        XCTAssertTrue(app.buttons["ios.sessions.actions.studio:studio-build"].exists, "Another session lost its actions.")
        row.tap()
        XCTAssertTrue(app.buttons["Back"].wait(for: \.isHittable, toEqual: true, timeout: 5), "The surviving session did not open.")
    }

    // spec[verify ui.focus.prompt] spec[verify compose.draft.recover]
    func testEscapeLeavesTheUnsentPromptAndPreservesBothLines() {
        leavePrompt(compact: false)
    }

    // spec[verify ui.focus.touch] spec[verify ui.focus.prompt]
    func testLargeTextKeepsTheWayBackAboveTheKeyboardAt320Points() {
        leavePrompt(compact: true)
    }

    // spec[verify ui.focus.prompt] spec[verify compose.draft.recover]
    func testCompactEditorKeepsRapidNativeInputAcrossDismissal() {
        leavePrompt(compact: true, nativeBurst: true)
    }

    // spec[verify ui.focus.prompt] spec[verify compose.draft.recover]
    func testRegularEditorKeepsRapidNativeInputAcrossDismissal() {
        leavePrompt(compact: false, nativeBurst: true)
    }

    func testCompactTypingStopsAtTheFirstMissingCharacter() {
        for text in ["Plan\nNext", "Review the meeting\nKeep the draft", "sample"] {
            for count in 0...text.count {
                var keys = ""
                let complete = enterPromptKeys(text, type: { keys += $0 }, received: { prefix in
                    String(keys.prefix(count)) == prefix
                })
                XCTAssertEqual(keys, String(text.prefix(count + 1)))
                XCTAssertEqual(complete, count == text.count)
            }
        }
    }

    private func checkExpansion(_ app: XCUIApplication, prompt: XCUIElement, text: String) {
        let send = app.buttons["ios.prompt.send"]
        let accessory = app.buttons["ios.prompt.keyboardAction"]
        let keyboard = app.keyboards.firstMatch
        let hide = app.buttons["Hide keyboard"]
        let tabs = app.buttons["vapor.compact.tab.sessions"]
        let expand = app.buttons["vapor.prompt.expand"]
        let beforeHeight = prompt.frame.height
        let destination = send.value as? String
        tapSheetTarget(expand, in: app, "Expand prompt")
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Collapse prompt", timeout: 5))
        XCTAssertTrue(tabs.waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitForToolbarButton(prompt, in: app, timeout: 5))
        XCTAssertGreaterThan(prompt.frame.height, beforeHeight)
        XCTAssertTrue(keyboard.exists && hide.isHittable)
        XCTAssertEqual(prompt.value as? String, text)
        XCTAssertEqual(send.value as? String, destination)
        XCTAssertEqual(accessory.value as? String, destination)
        let computer = app.staticTexts["ios.prompt.expandedComputer"]
        XCTAssertTrue(computer.waitForExistence(timeout: 5))
        XCTAssertEqual(computer.value as? String, "Mac Studio")
        XCTAssertLessThanOrEqual(computer.frame.maxY, send.frame.minY + 1)
        XCTAssertLessThanOrEqual(send.frame.maxY, prompt.frame.minY + 1)
        // The accessory sits above the keys and can cover a control even
        // when that control's center is still hittable.
        let hold = app.buttons["vapor.prompt.hold"]
        assertTapTarget(hold)
        XCTAssertTrue(hold.isHittable)
        XCTAssertLessThanOrEqual(hold.frame.maxY, hide.frame.minY + 1)
        XCTAssertLessThanOrEqual(hold.frame.maxY, keyboard.frame.minY + 1)
        assertTapTarget(expand)
        capture("ios-prompt-expanded", in: app)
        tapSheetTarget(expand, in: app, "Collapse prompt")
        XCTAssertTrue(tabs.waitForExistence(timeout: 5))
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Expand prompt", timeout: 5))
        XCTAssertTrue(waitForToolbarButton(prompt, in: app, timeout: 5))
        XCTAssertEqual(prompt.frame.height, beforeHeight, accuracy: 1)
        XCTAssertTrue(keyboard.exists && hide.isHittable)
        XCTAssertEqual(prompt.value as? String, text)
        XCTAssertEqual(send.value as? String, destination)
        XCTAssertFalse(computer.exists)
    }

    private func leavePrompt(compact: Bool, nativeBurst: Bool = false) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = compact ? "compact-prompt" : "session-row-actions"
        if nativeBurst { app.launchEnvironment["VAPOR_IOS_COMPACT_BURST"] = compact ? "1" : "regular" }
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        app.launch()
        tapNewSession(in: app)
        let prompt = app.textViews["vapor.compose.prompt"]
        // A live hit query can succeed while the text view is still moving.
        // Require a visible editor and press its settled center exactly once.
        guard waitForToolbarButton(prompt, in: app, timeout: 8) else {
            capture("failed-escape-target", in: app)
            return XCTFail("The prompt did not open in the active window.")
        }
        tapSheetTarget(prompt, in: app, "Prompt", briefPress: true)
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        let text = compact ? "Plan\nNext" : "Review the meeting\nKeep the draft"
        let hide = app.buttons["Hide keyboard"]
        let keyboard = app.keyboards.firstMatch
        // Text can arrive before the software keyboard finishes presenting its
        // accessory. Escape needs that accessory both before and after typing.
        guard keyboard.waitForExistence(timeout: 5), waitForToolbarButton(hide, in: app, timeout: 5) else {
            capture("failed-escape-before-entry", in: app)
            return XCTFail("The prompt did not show the keyboard and Escape control before typing.")
        }
        // XCTest sometimes delivers only "R" or "Pl" from a batch. Confirm each
        // key once at either width. The separate rapid runs use the real editor
        // in a single main-actor turn and must never receive extra keys here.
        let complete = nativeBurst ? waitForPromptValue(text, in: prompt)
            : enterPromptKeys(text, type: { prompt.typeText($0) }, received: { waitForPromptValue($0, in: prompt) })
        guard complete else {
            capture(compact ? "failed-compact-input" : "failed-escape-input", in: app)
            return XCTFail("The prompt lost input before Escape. Compact \(compact), rapid input \(nativeBurst).")
        }
        guard waitForToolbarButton(hide, in: app, timeout: 5), keyboard.exists else {
            capture("failed-escape-after-entry", in: app)
            return XCTFail("The keyboard or Escape control disappeared after typing.")
        }
        guard prompt.value as? String == text else {
            capture("failed-escape-text", in: app)
            return XCTFail("The complete two-line prompt changed before Escape.")
        }
        assertTapTarget(hide)
        if compact {
            let cancel = app.buttons["Cancel"]
            let send = app.buttons["ios.prompt.send"]
            let title = app.staticTexts["New session"]
            XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            XCTAssertEqual(send.label, "Send prompt")
            XCTAssertEqual(prompt.label, "Prompt")
            XCTAssertEqual(hide.label, "Hide keyboard")
            XCTAssertLessThanOrEqual(prompt.frame.width, 320)
            XCTAssertGreaterThan(prompt.frame.height, 100, "The editor did not grow with Larger Text.")
            XCTAssertTrue(title.exists)
            XCTAssertGreaterThan(title.frame.width, title.frame.height)
            for button in [cancel, send] {
                XCTAssertTrue(button.isHittable)
                assertTapTarget(button)
                XCTAssertLessThanOrEqual(title.frame.maxY, button.frame.minY + 1)
                XCTAssertLessThanOrEqual(button.frame.maxY, keyboard.frame.minY)
            }
            XCTAssertLessThanOrEqual(cancel.frame.maxX, send.frame.minX)
            if !nativeBurst { capture("ios-prompt-large-text", in: app) }
            let hold = app.buttons["vapor.prompt.hold"]
            XCTAssertEqual(hold.label, "Hold to dictate")
            assertTapTarget(hold)
            XCTAssertLessThanOrEqual(hold.frame.width, 320)
            XCTAssertLessThanOrEqual(hold.frame.maxY, keyboard.frame.minY)
            let tabs = app.buttons["vapor.compact.tab.sessions"]
            XCTAssertTrue(tabs.exists)
            XCTAssertLessThanOrEqual(hold.frame.maxY, tabs.frame.minY, "The tab bar covers the microphone.")
            XCTAssertTrue(hold.isHittable)
            let accessory = app.buttons["ios.prompt.keyboardAction"]
            XCTAssertTrue(accessory.exists)
            XCTAssertEqual(accessory.value as? String, send.value as? String)
            XCTAssertTrue((send.value as? String)?.contains("Mac Studio") == true)
            if !nativeBurst { checkExpansion(app, prompt: prompt, text: text) }
        }
        // The software keyboard simulator can log typeKey without delivering a
        // key press. The accessory dispatches the editor's registered Escape
        // UIKeyCommand, including its focus and composition guards.
        app.buttons["Move up one line"].tap()
        XCTAssertTrue(hide.exists, "The arrow left the prompt.")
        hide.tap()
        XCTAssertTrue(hide.waitForNonExistence(timeout: 5), "Escape left the prompt accessory visible.")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Escape left the keyboard visible.")
        XCTAssertTrue(prompt.exists, "Escape closed the whole composer.")
        XCTAssertEqual(prompt.value as? String, text)
        XCTAssertTrue(app.buttons["ios.prompt.send"].wait(for: \.isEnabled, toEqual: true, timeout: 5),
                      "Send stayed disabled after Escape.")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        if !compact && !nativeBurst { capture("ios-prompt-unfocused", in: app) }
        tapSheetTarget(app.buttons["Cancel"], in: app, "Leave the unsent draft")
        tapNewSession(in: app, timeout: 5)
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), "Prompt did not reopen.")
        XCTAssertEqual(prompt.value as? String, text)
    }

    private func enterText(_ text: String, in editor: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        editor.typeText(text)
        let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: editor)
        // A slow accessibility read can finish after the predicate times out.
        // Check the field once in either case without typing or refocusing.
        let result = XCTWaiter.wait(for: [typed], timeout: 5)
        guard result == .completed || result == .timedOut else {
            return XCTFail("Text read interrupted (\(result)).", file: file, line: line)
        }
        XCTAssertEqual(editor.value as? String, text, file: file, line: line)
    }

    // A single-line field may expose just the text rect. Use its settled
    // center for focus without treating that rect as a button hit area.
    private func tapHistorySearch(_ field: XCUIElement, in app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let result = measureSheetTarget(
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) },
            read: { field.exists && field.isEnabled && field.isHittable ? field.frame : nil }
        )
        let window = app.windows.firstMatch
        let bounds = window.frame
        guard result.stable, let frame = result.frame, app.state == .runningForeground,
              !bounds.isEmpty, bounds.contains(frame) else {
            return XCTFail("Search prompts did not settle inside the window.", file: file, line: line)
        }
        let offset = CGVector(dx: (frame.midX - bounds.minX) / bounds.width,
                              dy: (frame.midY - bounds.minY) / bounds.height)
        window.coordinate(withNormalizedOffset: offset).tap()
    }

    // spec[verify ui.focus.navigation] spec[verify compose.draft.recover]
    func testExpansionLeavesHistoryClosedWithCollapseAndBack() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()
        tapNewSession(in: app)
        let editor = app.textViews["vapor.compose.prompt"]
        let tabs = app.buttons["vapor.compact.tab.sessions"]
        let keyboard = app.keyboards.firstMatch
        let history = app.buttons["ios.prompt.history"]
        let search = app.textFields["vapor.composer.history.search"]
        let expand = app.buttons["vapor.prompt.expand"]
        XCTAssertTrue(editor.wait(for: \.isHittable, toEqual: true, timeout: 8))
        editor.tap()
        let text = "Keep this draft"
        enterText(text, in: editor)
        let hide = app.buttons["Hide keyboard"]
        XCTAssertTrue(hide.wait(for: \.isHittable, toEqual: true, timeout: 5))
        hide.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))

        for useBack in [false, true] {
            openHistory(in: app)
            assertVisible(search, in: app)
            reveal(expand, in: app)
            tapSheetTarget(expand, in: app, "Expand over previous history")
            XCTAssertTrue(tabs.waitForNonExistence(timeout: 5))
            XCTAssertFalse(search.exists)
            XCTAssertTrue(editor.wait(for: \.isHittable, toEqual: true, timeout: 5))
            if useBack {
                // The accessory invokes the editor's registered Escape command.
                // A simulator with a software keyboard can acknowledge typeKey
                // without delivering it. Back uses the header's Escape action.
                tapSheetTarget(editor, in: app, "Expanded prompt", briefPress: true)
                XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
                XCTAssertTrue(waitForToolbarButton(hide, in: app, timeout: 5))
                hide.tap()
                XCTAssertTrue(hide.waitForNonExistence(timeout: 5))
                XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
                XCTAssertFalse(tabs.exists)
                XCTAssertFalse(search.exists)
                XCTAssertEqual(editor.value as? String, text)
                let back = app.buttons["Back"]
                tapSheetTarget(back, in: app, "Back to regular prompt", titleBand: true)
            } else {
                tapSheetTarget(expand, in: app, "Collapse prompt")
            }
            XCTAssertTrue(tabs.waitForExistence(timeout: 5))
            XCTAssertTrue(expand.wait(for: \.label, toEqual: "Expand prompt", timeout: 5))
            XCTAssertEqual(history.value as? String, "Collapsed")
            XCTAssertFalse(search.exists)
            XCTAssertTrue(waitForToolbarButton(editor, in: app, timeout: 5))
            XCTAssertEqual(editor.value as? String, text)
        }
    }

    func testSearchingPastPromptsPreservesTheNewDraft() {
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        continueAfterFailure = false
        app.launch()
        tapNewSession(in: app, timeout: 8)
        let editor = app.textViews["vapor.compose.prompt"]
        guard editor.wait(for: \.isHittable, toEqual: true, timeout: 8) else {
            capture("failed-new-session-editor", in: app)
            return XCTFail("One tap on New session did not open an editable draft.")
        }
        editor.tap()
        enterText("Unsent rehearsal note", in: editor)
        let hideKeyboard = app.buttons["Hide keyboard"]
        XCTAssertTrue(hideKeyboard.waitForExistence(timeout: 4))
        hideKeyboard.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(hideKeyboard.waitForNonExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        let search = app.textFields["vapor.composer.history.search"]
        XCTAssertFalse(search.exists)
        openHistory(in: app)
        assertVisible(search, in: app)
        // Opening history scrolls the field into view. Tap its settled center
        // once and require a fresh keyboard without the prompt accessory.
        tapHistorySearch(search, in: app)
        guard keyboard.waitForExistence(timeout: 10), !hideKeyboard.exists,
              search.wait(for: \.isHittable, toEqual: true, timeout: 5), search.isEnabled else {
            capture("failed-history-search-focus", in: app)
            return XCTFail("Search prompts did not take keyboard focus.")
        }
        assertVisible(search, in: app, typing: true)
        enterText("realy", in: search)
        let match = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Review relay changes")).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 6))
        assertVisible(search, in: app, typing: true)
        assertVisible(match, in: app, typing: true)
        XCTAssertEqual(editor.value as? String, "Unsent rehearsal note")
        capture("ios-recent-search", in: app)
        XCTAssertEqual(match.value as? String, "Collapsed")
        match.tap()
        let expanded = expectation(for: NSPredicate(format: "value == %@", "Expanded"), evaluatedWith: match)
        wait(for: [expanded], timeout: 5)
        XCTAssertEqual(editor.value as? String, "Unsent rehearsal note")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testDeleteTargetsOnlyTheSameKeyInsideTheKeyboard() {
        let keyboard = CGRect(x: 16, y: 500, width: 320, height: 240)
        let key = CGRect(x: 276, y: 600, width: 40, height: 40)
        XCTAssertEqual(keyboardKeyCenter(key, in: keyboard, confirming: key), CGVector(dx: 0.875, dy: 0.5))
        XCTAssertNil(keyboardKeyCenter(key, in: keyboard, confirming: key.offsetBy(dx: -1, dy: 0)))
        XCTAssertNil(keyboardKeyCenter(key, in: keyboard.offsetBy(dx: -21, dy: 0), confirming: key))
        XCTAssertNil(keyboardKeyCenter(.zero, in: keyboard, confirming: .zero))
    }

    // spec[verify compose.draft.recover]
    func testHistoryRecoversBothDraftsAcrossRelaunchWithoutSending() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        app.launch()
        tapNewSession(in: app)
        let editor = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        let original = "A"
        let later = "Two"
        func expectPrompt(_ expected: String, after step: String, line: UInt = #line) {
            // UIKit can finish an edit before the accessibility value updates.
            // Wait for that edit without typing or applying the draft again.
            let first = editor.value as? String
            if first != expected {
                let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: editor)
                _ = XCTWaiter.wait(for: [changed], timeout: 10)
                let last = editor.value as? String
                guard last == expected else {
                    capture("ios-history-\(step)", in: app)
                    return XCTFail("After \(step), expected \(expected). First value \(first ?? "<missing>"), last value \(last ?? "<missing>").", line: line)
                }
            }
            XCTAssertEqual(editor.value as? String, expected, step, line: line)
        }
        editor.typeText(original)
        expectPrompt(original, after: "typing-original")
        let send = app.buttons["ios.prompt.send"]
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5), "Send never enabled for the original draft.")
        // A paused simulator can dismiss the keyboard between the two
        // edits. Resume at the end of the single character without retyping.
        let hideKeyboard = app.buttons["Hide keyboard"]
        if !hideKeyboard.exists {
            editor.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.15)).tap()
            XCTAssertTrue(hideKeyboard.waitForExistence(timeout: 5))
        }
        // One deletion creates one checkpoint. Verify the edit before
        // checking Send so a missed key and a stale button fail separately.
        pressKeyboardKey("delete", on: app.keyboards.firstMatch, in: app)
        // An empty UITextView can report nil or the empty string.
        let empty = NSPredicate(format: "exists == YES AND (value == nil OR value == '')")
        if !empty.evaluate(with: editor) {
            let cleared = XCTNSPredicateExpectation(predicate: empty, object: editor)
            _ = XCTWaiter.wait(for: [cleared], timeout: 5)
            guard empty.evaluate(with: editor) else {
                capture("ios-history-after-delete", in: app)
                return XCTFail("Delete did not clear the original prompt.")
            }
        }
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: false, timeout: 5), "Send stayed enabled with an empty prompt.")
        XCTAssertTrue(send.exists, "The composer lost its Send button.")
        editor.typeText(later)
        expectPrompt(later, after: "replacing-original")
        hideKeyboard.tap()
        app.buttons["Cancel"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 8), "The composer did not close before relaunch.")
        app.terminate()
        app.launch()
        tapNewSession(in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        expectPrompt(later, after: "relaunch")
        let use = app.buttons["vapor.composer.history.useDraft"]
        XCTAssertFalse(use.exists)
        XCTAssertFalse(app.buttons["Recover previous draft"].exists)
        let preview = app.buttons["vapor.composer.history.draft"]
        for expected in [original, later] {
            openHistory(in: app)
            reveal(preview, in: app)
            assertTapTarget(preview)
            XCTAssertFalse(use.exists)
            preview.tap()
            XCTAssertEqual(editor.value as? String, expected == original ? later : original)
            assertVisible(use, in: app)
            assertTapTarget(use)
            XCTAssertTrue(use.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            if expected == original { capture("ios-recent-preview", in: app) }
            use.tap()
            expectPrompt(expected, after: "recovering-\(expected)")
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
        tapNewSession(in: app)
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
            assertTapTarget(control)
        }
        app.buttons["Hide keyboard"].tap()
        let attach = app.buttons["ios.prompt.attach"]
        XCTAssertTrue(attach.waitForExistence(timeout: 8))
        let attachmentLabel = attach.label
        XCTAssertEqual(attachmentLabel, "Add attachment")
        for control in [attach, app.buttons["vapor.media.choose"], app.buttons["vapor.prompt.expand"]] {
            assertTapTarget(control)
        }
        let context = app.buttons["vapor.context.open"]
        XCTAssertFalse(context.exists)
        // The hint expires after two seconds. Check its identifier and label
        // in one snapshot so a second lookup cannot race the dismissal.
        let help = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "vapor.icon.tooltip", attachmentLabel
        )).firstMatch
        attach.press(forDuration: 0.65)
        // The gesture has already crossed the hold threshold. Query now,
        // before XCTest's first scheduled poll consumes half the hint lifetime.
        XCTAssertTrue(help.exists || help.waitForExistence(timeout: 2), "Missing Add attachment hint after holding the button.")
        capture("ios-attach-hint", in: app)
        XCTAssertFalse(context.exists)
        attach.tap()
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(context.isEnabled)
        for name in ["Photos…", "Camera…", "Files…"] {
            let choice = app.buttons[name]
            XCTAssertTrue(choice.exists)
            assertTapTarget(choice)
            XCTAssertFalse(choice.isEnabled, name)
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
        func failed(_ message: String) {
            if app.state == .runningForeground {
                let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                image.name = message
                image.lifetime = .keepAlways
                self.add(image)
            }
            XCTFail(message)
        }
        // Removing the context changes the layout. The disappearing menu
        // and the destination label must both settle before the return tap.
        var previous = "Mac Studio"
        for (id, name) in [("laptop", "MacBook"), ("studio", "Mac Studio")] {
            let chooser = app.buttons["ios.target.mac"]
            reveal(chooser, in: app)
            let viewport = app.scrollViews.containing(.button, identifier: "ios.target.mac").firstMatch
            let menu = app.buttons["ios.target.auto"]
            guard !menu.exists, chooser.label == "Computer", chooser.value as? String == previous,
                  chooser.isEnabled, viewport.exists, viewport.frame.intersection(app.frame).contains(chooser.frame)
            else { return failed("Expected the full Computer control for \(previous) before choosing \(name)") }
            tapSheetTarget(chooser, in: app, "Computer · " + previous)
            let host = app.buttons["ios.target.host." + id]
            guard host.waitForExistence(timeout: 5), host.isEnabled, !host.isSelected,
                  host.wait(for: \.isHittable, toEqual: true, timeout: 5)
            else { return failed("Expected the \(name) choice from \(previous)") }
            tapSheetTarget(host, in: app, name)
            // On a loaded simulator the first snapshot after the menu
            // closes can consume the entire five-second predicate wait.
            guard host.waitForNonExistence(timeout: 5), !menu.exists,
                  waitForSheetValue(name, now: { ProcessInfo.processInfo.systemUptime },
                                    pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
                                    read: { chooser.value as? String })
            else { return failed("Expected the menu to close and Computer to show \(name)") }
            previous = name
            XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.staticTexts["Time zone UTC"].exists)
            XCTAssertEqual(editor.value as? String, "Keep my draft")
        }
    }

    func testComputerSelectionRequiresTheExactDestinationAfterASlowRead() {
        func selected(_ value: String?) -> Bool {
            var clock: TimeInterval = 0
            var reads = 0
            let changed = waitForSheetValue("MacBook", now: { clock }, pause: { clock += $0 }) {
                reads += 1
                clock += 5.2
                return reads == 1 ? "Mac Studio" : value
            }
            XCTAssertTrue((2...3).contains(reads))
            return changed
        }
        XCTAssertTrue(selected("MacBook"))
        XCTAssertFalse(selected("Mac Studio"))
        XCTAssertFalse(selected("MacBook Pro"))
        XCTAssertFalse(selected(nil))
    }
}
