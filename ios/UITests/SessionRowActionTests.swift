// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
final class SessionRowActionTests: XCTestCase {
    private var startedFrameGroup = false

    private func checkpoint(_ name: String, in app: XCUIApplication, landscapeLeft: Bool = false,
                            check: (() -> Bool)? = nil) {
        let image: XCTAttachment
        if let check {
            guard app.state == .runningForeground, check() else {
                return XCTFail("Lost the expected screen before \(name).")
            }
            do {
                let png: Data
                if let frame = try QuestionFrame.request(name) {
                    if !startedFrameGroup {
                        addTeardownBlock { try QuestionFrame.endGroup(startingAt: name) }
                        startedFrameGroup = true
                    }
                    png = landscapeLeft ? try QuestionFrame.landscapeLeft(frame) : frame
                } else {
                    png = XCUIScreen.main.screenshot().pngRepresentation
                }
                image = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            } catch {
                return XCTFail("Could not capture \(name). \(error)")
            }
        } else {
            // Retain the actual failure screen even when a control never arrived.
            image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        }
        image.name = name
        image.lifetime = .keepAlways
        add(image)
        if let check {
            guard app.state == .runningForeground, check() else {
                return XCTFail("Lost the expected screen during \(name).")
            }
        }
    }

    // spec[verify session.live.phone] spec[verify session.timeline.composer]
    func testReviewAPracticeReplyAndKeepTheDraftOnReturn() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()
        func button(_ key: String) -> XCUIElement { app.buttons["ios.nearby." + key] }
        func ready(_ control: XCUIElement) -> Bool {
            control.wait(for: \.isHittable, toEqual: true, timeout: 12)
                && control.wait(for: \.isEnabled, toEqual: true, timeout: 6)
        }
        let field = app.descendants(matching: .any).matching(identifier: "ios.nearby.reply").firstMatch
        let preview = app.staticTexts["ios.nearby.review.text"]
        let accept = button("confirm")
        let back = button("return")
        let reply = "Keep the short version first."
        guard ready(button("open")) else { return XCTFail("Missing Nearby sessions on the session list.") }
        button("open").tap()
        guard ready(button("practice")) else { return XCTFail("Missing the offline practice session.") }
        let help = app.staticTexts["ios.nearby.updateHelp"]
        XCTAssertTrue(help.waitForExistence(timeout: 5))
        XCTAssertTrue(help.label.contains("Check for updates"))
        XCTAssertTrue(help.label.contains("practice offline"))
        XCTAssertFalse(help.frame.isEmpty)
        XCTAssertTrue(app.frame.contains(help.frame), "The update guidance is clipped.")
        XCTAssertGreaterThanOrEqual(help.frame.minY + 1, button("practice").frame.maxY)
        button("practice").tap()
        guard ready(field), button("respond").waitForExistence(timeout: 8) else {
            return XCTFail("Missing the practice composer.")
        }
        XCTAssertFalse(button("respond").isEnabled)
        field.tap()
        field.typeText(reply)
        guard waitForPromptValue(reply, in: field), ready(button("preview")) else {
            return XCTFail("The keyboard draft never reached Review reply.")
        }
        button("preview").tap()
        guard ready(accept), ready(back), preview.exists, preview.label == reply,
              accept.label == "Finish practice" else { return XCTFail("Review must show this draft without sending.") }
        assertTapTarget(accept)
        assertTapTarget(back)
        checkpoint("ios-reply-preview", in: app) {
            accept.isHittable && back.isHittable && preview.label == reply && (!field.exists || !field.isHittable)
        }
        back.tap()
        guard ready(field), waitForPromptValue(reply, in: field), ready(button("respond")) else {
            return XCTFail("Return lost the draft.")
        }
        assertTapTarget(button("respond"))
        checkpoint("ios-reply-edit", in: app) {
            field.value as? String == reply && !accept.exists && button("respond").label == "Practice"
        }
        button("respond").tap()
        guard ready(accept), preview.label == reply else { return XCTFail("The practice button skipped review.") }
        accept.tap()
        let receipt = app.staticTexts["Practice reply reviewed. Nothing was sent."]
        XCTAssertTrue(receipt.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForPromptValue(reply, in: field))
        XCTAssertFalse(accept.exists)
    }

    // spec[verify notification.needs-you.declared] spec[verify notification.answer.seen-version]
    // spec[verify session.live.phone]
    func testCheckQuestionReceiptAfterLostDeliveryResponse() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "paired-question"
        app.launchEnvironment["VAPOR_IOS_QUESTION_TEST_ID"] = UUID().uuidString
        app.launch()
        func tap(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons[name]
            guard button.wait(for: \.isHittable, toEqual: true, timeout: 12),
                  button.wait(for: \.isEnabled, toEqual: true, timeout: 6) else {
                checkpoint("ios-question-blocked-" + name, in: app)
                XCTFail("Expected an enabled, hittable \(name)", file: file, line: line)
                return
            }
            tapSheetTarget(button, in: app, name, file: file, line: line)
        }
        // The first scan requires an active scene. Keep the two frame
        // observations but resolve the live button again when tapping.
        let scan = app.buttons["ios.question.scan"]
        // One cold accessibility read took 19 seconds on the simulator.
        // Use the session row's startup budget so a second read can run.
        guard waitForToolbarButton(scan, in: app, timeout: 60),
              let frame = assertSheetTarget(scan, "Scan question"),
              app.state == .runningForeground, app.frame.contains(frame),
              scan.isEnabled, scan.isHittable else {
            checkpoint("ios-question-scan-unavailable", in: app)
            return XCTFail("The scan button did not settle in the active session.")
        }
        scan.tap()
        // The first cold layout can move the choices as the question settles.
        // Hittability alone doesn't tell us the choice landed or Review is enabled.
        let option = app.buttons["notification-form-option-0"]
        let choose = app.buttons["notification-form-choose"]
        guard choose.waitForExistence(timeout: 12) else {
            checkpoint("ios-question-missing-form", in: app)
            return XCTFail("The question did not open after one scan.")
        }
        XCTAssertTrue(choose.wait(for: \.isEnabled, toEqual: false, timeout: 6))
        tap("notification-form-option-0")
        guard option.wait(for: \.isSelected, toEqual: true, timeout: 6) else {
            checkpoint("ios-question-missing-choice", in: app)
            XCTFail("Now was not selected")
            return
        }
        tap("notification-form-choose")
        let confirm = app.buttons["notification-form-confirm"]
        guard confirm.wait(for: \.isHittable, toEqual: true, timeout: 6) else {
            checkpoint("ios-question-missing-review", in: app)
            XCTFail("Review did not open")
            return
        }
        XCTAssertEqual(app.staticTexts["notification-form-recipient"].label, "Answer to session studio-build")
        XCTAssertTrue(app.staticTexts["Now"].exists)
        checkpoint("ios-question-review", in: app) {
            confirm.isHittable && app.staticTexts["Now"].exists
                && app.staticTexts["notification-form-recipient"].label == "Answer to session studio-build"
        }
        // After a slow review capture a 150 ms press left the review unchanged.
        // Recheck the live choice and destination, then hold Send answer once.
        guard pressConfirmedButton(confirm, in: app, "Send answer", duration: 0.25, current: {
            let current = app.state == .runningForeground && confirm.label == "Send answer"
                && app.staticTexts["Now"].exists
                && app.staticTexts["notification-form-recipient"].label == "Answer to session studio-build"
                && !app.buttons["ios.question.receipt"].exists
            if !current { checkpoint("ios-question-changed-answer", in: app) }
            return current
        }) else { return }
        guard app.buttons["ios.question.receipt"].wait(for: \.isHittable, toEqual: true, timeout: 6) else {
            checkpoint("ios-question-no-receipt", in: app)
            return XCTFail("Check receipt did not appear after one press on Send answer.")
        }
        XCTAssertFalse(confirm.exists)
        XCTAssertFalse(option.exists)
        checkpoint("ios-question-check", in: app) { app.buttons["ios.question.receipt"].isHittable && !confirm.exists }
        app.terminate()
        app.launch()
        let resume = app.buttons["ios.question.resume"]
        XCTAssertTrue(resume.wait(for: \.isHittable, toEqual: true, timeout: 12))
        XCTAssertTrue(app.staticTexts["ios.question.pending"].exists)
        XCTAssertFalse(option.exists)
        XCTAssertFalse(confirm.exists)
        XCTAssertFalse(app.buttons["ios.question.receipt"].exists)
        checkpoint("ios-question-reopened", in: app) {
            resume.isHittable && app.staticTexts["ios.question.pending"].exists && !confirm.exists
        }
        // The app relaunched since the answer. Resolve its control again
        // after capture, and only check the existing receipt once.
        guard app.state == .runningForeground, let resumeFrame = assertSheetTarget(resume, "Check last answer"),
              app.frame.contains(resumeFrame), resume.isEnabled, resume.label == "Check last answer",
              app.staticTexts["ios.question.pending"].exists, !option.exists, !confirm.exists else {
            checkpoint("ios-question-lost-receipt", in: app)
            return XCTFail("Expected Check last answer in the reopened session.")
        }
        resume.tap()
        let result = app.staticTexts["ios.question.result"]
        guard result.wait(for: \.label, toEqual: "Your Mac received your last answer.", timeout: 8) else {
            checkpoint("ios-question-did-not-resolve", in: app)
            return XCTFail("The Mac did not confirm the outstanding answer after one receipt check.")
        }
        XCTAssertFalse(resume.exists)
        XCTAssertFalse(option.exists)
        XCTAssertFalse(confirm.exists)
        XCTAssertTrue(app.buttons["ios.question.scan"].waitForExistence(timeout: 6))
        checkpoint("ios-question-received", in: app) {
            result.label == "Your Mac received your last answer." && app.buttons["ios.question.scan"].exists
        }
    }

    // spec[verify notification.needs-you.declared] spec[verify notification.answer.seen-version]
    // spec[verify session.live.phone]
    func testReviewOnePermissionAndRemoveTheControlsOnWithdrawal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "paired-permission"
        app.launch()
        func tap(_ id: String) {
            let button = app.buttons[id]
            XCTAssertTrue(button.waitForExistence(timeout: 10), id)
            for _ in 0..<3 where !button.isHittable {
                if button.frame.midY < app.frame.midY { app.swipeDown() }
                else { app.swipeUp() }
            }
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 6), id)
            assertTapTarget(button)
            button.tap()
        }
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        let title = app.staticTexts["ios.permission.title"]
        let detail = app.staticTexts["ios.permission.detail"]
        let receipt = app.buttons["ios.question.receipt"]
        let confirm = app.buttons["notification-form-confirm"]
        let allow = app.buttons["notification-form-allow_once"]
        let reject = app.buttons["notification-form-reject_once"]
        tap("ios.question.scan")
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        XCTAssertEqual(title.label, "Edit **plan.md**?")
        XCTAssertEqual(app.staticTexts["ios.permission.body"].label, "Update the [release](plan) section.")
        XCTAssertEqual(detail.label, "Write `plan.md`")
        XCTAssertEqual(app.staticTexts["ios.permission.recipient"].label, "One-time permission on Mac Studio")
        XCTAssertTrue(app.staticTexts["ios.permission.scope"].exists)
        XCTAssertEqual(allow.label, "Allow once")
        XCTAssertEqual(reject.label, "Reject once")
        XCTAssertFalse(confirm.exists)
        XCTAssertFalse(app.buttons["notification-form-allow_always"].exists)
        XCTAssertFalse(app.buttons["notification-form-reject_always"].exists)
        tap("notification-form-allow_once")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["notification-form-recipient"].label, "Answer to session studio-build")
        XCTAssertTrue(app.staticTexts["Allow once"].exists)
        XCTAssertFalse(receipt.exists)
        capture("ios-permission-review")
        tap("notification-form-cancel")
        XCTAssertTrue(reject.waitForExistence(timeout: 6))
        XCTAssertFalse(receipt.exists)
        tap("notification-form-reject_once")
        XCTAssertTrue(app.staticTexts["Reject once"].waitForExistence(timeout: 5))
        tap("notification-form-confirm")
        XCTAssertTrue(receipt.waitForExistence(timeout: 6))
        XCTAssertFalse(confirm.exists)
        tap("ios.question.receipt")
        XCTAssertTrue(app.staticTexts["ios.question.received"].waitForExistence(timeout: 6))
        XCTAssertFalse(title.exists)
        capture("ios-permission-received")
        tap("ios.question.close")
        tap("ios.question.scan")
        tap("notification-form-allow_once")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        tap("ios.question.withdraw")
        XCTAssertTrue(app.staticTexts["ios.question.unavailable"].waitForExistence(timeout: 6))
        XCTAssertFalse(confirm.exists)
        XCTAssertFalse(reject.exists)
        XCTAssertFalse(allow.exists)
        XCTAssertFalse(detail.exists)
        XCTAssertFalse(title.exists)
        XCTAssertFalse(receipt.exists)
        capture("ios-permission-withdrawn")
        tap("ios.question.close")
        tap("ios.question.scan")
        tap("notification-form-allow_once")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(title.exists)
        tap("ios.question.expire")
        XCTAssertTrue(app.staticTexts["ios.question.expired"].waitForExistence(timeout: 6))
        XCTAssertFalse(confirm.exists)
        XCTAssertFalse(reject.exists)
        XCTAssertFalse(allow.exists)
        XCTAssertFalse(detail.exists)
        XCTAssertFalse(title.exists)
        XCTAssertFalse(receipt.exists)
        XCTAssertTrue(app.buttons["ios.question.close"].exists)
        capture("ios-permission-expired")
    }

    // spec[verify session.grid.layout]
    func testReturningFromALaterSessionKeepsTheListPosition() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "session-list"
        app.launch()
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        let first = app.buttons["vapor.sessions.row.studio:studio-build"]
        XCTAssertTrue(first.wait(for: \.isHittable, toEqual: true, timeout: 8))
        let last = app.buttons["vapor.sessions.row.studio:studio-closed"]
        XCTAssertFalse(last.exists, "The closed session loaded before reaching the first page boundary.")
        // Two rows in different sections share their title. VoiceOver
        // needs the same distinguishing suffix on each actions button.
        for (id, folder) in [("studio-build", "mobile/vapor"), ("studio-review", "services/vapor")] {
            let row = app.buttons["vapor.sessions.row.studio:" + id]
            let menu = app.buttons["ios.sessions.actions.studio:" + id]
            XCTAssertTrue(row.waitForExistence(timeout: 6))
            XCTAssertTrue(menu.waitForExistence(timeout: 6))
            XCTAssertEqual(menu.value as? String, "Review build, " + folder)
            XCTAssertTrue(row.label.contains(folder), row.label)
            assertTapTarget(row)
            assertTapTarget(menu)
        }
        capture("ios-list-start")
        let tabs = app.buttons["vapor.compact.tab.sessions"]
        XCTAssertTrue(tabs.exists)
        // A hittable row may still extend under the tabs. Start with a
        // fully exposed row so a necessary reveal is not counted as drift.
        for _ in 0..<8 {
            if last.exists && last.isHittable && last.frame.maxY <= tabs.frame.minY { break }
            app.swipeUp()
        }
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 5), "Scrolling never revealed the closed session.")
        XCTAssertLessThanOrEqual(last.frame.maxY, tabs.frame.minY, "The last session is behind the tabs.")
        let position = last.frame.midY
        capture("ios-list-end")
        for swipe in [false, true] {
            let action = swipe ? "Edge swipe" : "Back"
            last.tap()
            let back = app.buttons["Back"]
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            XCTAssertTrue(last.waitForNonExistence(timeout: 3), "The row remained accessible below its detail before \(action).")
            if swipe {
                let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.45))
                edge.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
            } else {
                back.tap()
            }
            XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 5), "\(action) did not restore the closed session.")
            XCTAssertEqual(last.frame.midY, position, accuracy: 2, "\(action) moved the row.")
            XCTAssertLessThanOrEqual(last.frame.maxY, tabs.frame.minY, "\(action) put the session behind the tabs.")
            XCTAssertFalse(first.isHittable, "\(action) revealed the first page.")
            capture(swipe ? "ios-list-swipe" : "ios-list-back")
        }
    }

    // spec[verify session.grid.layout]
    func testReturningFromAPushedSessionRevealsItsPageWithoutPriorScrolling() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "session-push"
        app.launch()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 8))
        let last = app.buttons["vapor.sessions.row.studio:studio-closed"]
        XCTAssertFalse(last.exists)
        back.tap()
        guard last.wait(for: \.isHittable, toEqual: true, timeout: 6) else {
            checkpoint("ios-list-push-missing", in: app)
            return XCTFail("Back did not reveal the session opened by the notification.")
        }
        XCTAssertFalse(app.buttons["vapor.sessions.row.studio:studio-build"].isHittable)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "ios-list-push"
        image.lifetime = .keepAlways
        add(image)
        last.tap()
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    // spec[verify session.live.revocation] spec[verify files.preview.from-paired-host] spec[verify files.preview.directory]
    func testNearbyFolderReturnsToTheSameListAndClosesOnDisconnect() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "folder"
        app.launch()
        openBuildSession(in: app)
        func control(_ id: String, named: String? = nil) -> XCUIElement {
            let buttons = app.buttons.matching(identifier: "ios." + id)
            let matches = named.map { buttons.matching(NSPredicate(format: "label CONTAINS %@", $0)) } ?? buttons
            let button = matches.firstMatch
            // A page change can expose the next row before it has a hit point.
            XCTAssertTrue(waitForToolbarButton(button, in: app, timeout: 8), id)
            XCTAssertEqual(matches.count, 1, id)
            return button
        }
        func tap(_ id: String, named: String? = nil) {
            let button = control(id, named: named)
            tapSheetTarget(button, in: app, id)
        }
        func capture(_ id: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = id
            image.lifetime = .keepAlways
            add(image)
        }
        let text = app.staticTexts["ios.files.text"]
        let png = app.images["ios.files.image"]
        let tab = control("files.open", named: "Shared folder")
        func checkClosed() {
            XCTAssertTrue(text.waitForNonExistence(timeout: 6))
            XCTAssertTrue(png.waitForNonExistence(timeout: 6))
            XCTAssertFalse(app.buttons["ios.folder.back"].exists)
            XCTAssertFalse(app.buttons["ios.folder.child"].exists)
            XCTAssertFalse(app.buttons["ios.folder.file"].exists)
            XCTAssertFalse(app.staticTexts["Drafts"].exists)
            XCTAssertFalse(tab.exists)
        }
        func openReview() {
            tap("folder.child", named: "Drafts")
            tap("folder.file", named: "Review.txt")
            XCTAssertTrue(text.wait(for: \.label, toEqual: "Ready for the second review.", timeout: 8))
        }
        func openImage() {
            tap("folder.file", named: "Review.png")
            XCTAssertTrue(png.waitForExistence(timeout: 8))
            XCTAssertEqual(png.label, "Shared PNG preview")
            XCTAssertFalse(text.exists)
        }
        XCTAssertFalse(tab.label.contains("Drafts"))
        XCTAssertFalse(app.buttons["ios.folder.child"].exists)
        tap("files.open")
        _ = control("folder.child", named: "Drafts")
        XCTAssertFalse(app.buttons["ios.folder.up"].exists)
        capture("ios-folder-list")
        openReview()
        capture("ios-folder-text")
        tap("folder.back")
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
        _ = control("folder.file", named: "Review.txt")
        openImage()
        tap("files.expand", named: "Expand")
        _ = control("files.expand", named: "Restore")
        XCTAssertTrue(png.isHittable)
        capture("ios-folder-image")
        tap("files.expand", named: "Restore")
        tap("folder.back")
        XCTAssertTrue(png.waitForNonExistence(timeout: 5))
        _ = control("folder.file", named: "Review.png")
        tap("folder.up")
        tap("folder.next")
        tap("folder.child", named: "Archives")
        XCTAssertTrue(app.staticTexts["ios.folder.empty"].waitForExistence(timeout: 6))
        XCTAssertFalse(text.exists)
        capture("ios-folder-empty")
        tap("folder.up")
        tap("folder.child", named: "Drafts")
        openImage()
        func navigate(_ label: String) {
            let button = app.buttons[label]
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8), label)
            tapSheetTarget(button, in: app, label)
        }
        navigate("Back")
        navigate("MacBook")
        XCTAssertTrue(app.buttons["vapor.sessions.row.laptop:laptop-docs"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["vapor.sessions.row.studio:studio-build"].exists)
        checkClosed()
        capture("ios-folder-switched")
        navigate("Mac Studio")
        openBuildSession(in: app)
        _ = control("files.open", named: "Shared folder")
        XCTAssertFalse(png.exists || text.exists)
        tap("files.open")
        tap("folder.child", named: "Drafts")
        openImage()
        let activity = app.staticTexts["ios.activity.message"]
        tap("preview.next")
        XCTAssertTrue(activity.wait(for: \.label, toEqual: "Editing files", timeout: 6))
        checkClosed()
        capture("ios-folder-withdrawn")
        tap("preview.next")
        _ = control("files.open", named: "Shared folder")
        XCTAssertFalse(text.exists)
        XCTAssertFalse(app.buttons["ios.folder.child"].exists)
        tap("files.open")
        openReview()
        tap("preview.next")
        XCTAssertTrue(app.staticTexts["ios.activity.heading"].wait(for: \.label, toEqual: "Updates paused", timeout: 6))
        checkClosed()
        tap("preview.next")
        XCTAssertTrue(activity.wait(for: \.label, toEqual: "Running commands", timeout: 6))
        checkClosed()
        capture("ios-folder-reconnected")
    }

    // spec[verify session.live.revocation] spec[verify files.preview.from-paired-host]
    // spec[verify files.preview.panel]
    func testNearbyFilePreviewReplacesTextWithPNGAndDisconnects() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "files"
        app.launch()
        openBuildSession(in: app)
        func tap(_ id: String) {
            let control = app.buttons["ios.files." + id]
            XCTAssertTrue(control.waitForExistence(timeout: 6), id)
            if id == "offerImage" {
                for _ in 0..<3 where !control.isHittable { app.swipeUp() }
            }
            XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 6), id)
            assertTapTarget(control)
            control.tap()
        }
        func capture(_ id: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = id
            image.lifetime = .keepAlways
            add(image)
        }
        let tab = app.buttons["ios.files.open"]
        let text = app.staticTexts["ios.files.text"]
        let title = app.staticTexts["ios.files.title"]
        XCTAssertTrue(tab.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(tab.label.hasPrefix("Files · Build report.txt · Shared text · "))
        assertTapTarget(tab)
        XCTAssertFalse(text.exists)
        XCTAssertFalse(title.exists)
        capture("ios-files-offer")
        tap("open")
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Build report.txt")
        XCTAssertEqual(text.label, "Build verified on Mac Studio.")
        capture("ios-files-text")
        tap("done")
        tap("offerImage")
        let imageOffered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'PNG'"), object: tab)
        XCTAssertEqual(XCTWaiter.wait(for: [imageOffered], timeout: 5), .completed)
        let prior = tab.label
        XCTAssertTrue(prior.hasPrefix("Files · Damaged.png · Shared PNG · "))
        tap("open")
        let png = app.images["ios.files.image"]
        let unavailable = app.staticTexts["ios.files.unavailable"]
        XCTAssertTrue(unavailable.wait(for: \.label, toEqual: "This PNG couldn’t be opened.", timeout: 6))
        XCTAssertFalse(png.exists)
        XCTAssertFalse(text.exists)
        XCTAssertEqual(title.label, "Damaged.png")
        capture("ios-files-unreadable")
        tap("done")
        tap("offerImage")
        let replacement = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS 'PNG' AND label != %@", prior), object: tab)
        XCTAssertEqual(XCTWaiter.wait(for: [replacement], timeout: 6), .completed)
        XCTAssertTrue(tab.label.hasPrefix("Files · Chart.png · Shared PNG · "))
        XCTAssertFalse(unavailable.exists)
        XCTAssertFalse(png.exists)
        for id in ["new", "expand", "app.files", "open.files"] {
            let button = app.buttons["vapor.panel." + id]
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8), id)
            if id == "new" || id == "expand" {
                assertTapTarget(button)
                button.tap()
            } else {
                tapSheetTarget(button, in: app, id)
            }
        }
        XCTAssertTrue(png.waitForExistence(timeout: 5))
        XCTAssertFalse(text.exists)
        XCTAssertFalse(unavailable.exists)
        XCTAssertEqual(title.label, "Chart.png")
        capture("ios-files-image")
        let next = app.buttons["ios.preview.next"]
        for _ in 0..<3 {
            XCTAssertTrue(next.wait(for: \.isHittable, toEqual: true, timeout: 6))
            next.tap()
        }
        XCTAssertTrue(png.waitForNonExistence(timeout: 5))
        XCTAssertFalse(tab.exists)
        XCTAssertFalse(text.exists)
        XCTAssertFalse(title.exists)
        capture("ios-files-withdrawn")
    }

    // spec[verify app.music.project] spec[verify session.live.revocation]
    func testMusicRestoresTwoTakesAndLinksOnlyTheChosenScore() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "music"
        app.launch()
        let original = "v19.Spring/tempo=165/keys:ep/A=chords:Am;keys:1-3-5-3-"
        let edit = "v19.Spring-Edit/tempo=165/keys:ep/A=chords:Am;keys:5-3-1-3-"
        let first = app.buttons["ios.music.take.0"]
        let second = app.buttons["ios.music.take.1"]
        let notice = app.staticTexts["ios.music.notice"]
        let score = app.staticTexts["ios.music.score"]
        let music = app.buttons["vapor.panel.tab.music"]
        let forum = app.buttons["vapor.panel.tab.forum"]
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = "ios-music-" + name
            image.lifetime = .keepAlways
            add(image)
        }
        func tap(_ id: String, title: Bool = false) {
            let control = app.buttons[id]
            guard control.wait(for: \.isHittable, toEqual: true, timeout: 10),
                  control.wait(for: \.isEnabled, toEqual: true, timeout: 5) else {
                capture("missing-" + id)
                return XCTFail("The Music replay could not use " + id)
            }
            tapSheetTarget(control, in: app, id, titleBand: title)
        }
        func openMusic() {
            tap("vapor.panel.new")
            tap("vapor.panel.expand")
            tap("vapor.panel.app.music")
            XCTAssertTrue(music.wait(for: \.isSelected, toEqual: true, timeout: 6))
            XCTAssertTrue(forum.exists)
            XCTAssertEqual(app.buttons.matching(identifier: music.identifier).count, 1)
        }
        func choose(_ sample: String) {
            tap("ios.music.import")
            tap("ios.music.sample." + sample)
        }
        func checkEdit() {
            XCTAssertTrue(score.wait(for: \.label, toEqual: edit, timeout: 8))
            XCTAssertTrue(second.isSelected)
            XCTAssertFalse(first.isSelected)
            XCTAssertTrue(first.label.contains("Studio"))
            XCTAssertTrue(second.label.contains("No clip credits"))
            XCTAssertLessThan(first.frame.maxY, second.frame.minY)
            XCTAssertFalse(app.buttons["ios.music.take.2"].exists)
            XCTAssertFalse(app.buttons["ios.music.play"].exists)
        }
        openBuildSession(in: app)
        openMusic()
        choose("Original")
        XCTAssertTrue(score.wait(for: \.label, toEqual: original, timeout: 8))
        XCTAssertTrue(first.isSelected)
        tap("ios.music.wav")
        tap("ios.music.sample.wav")
        // This control changes size and action in place. Aim at the named
        // button once and check the request separately from AVPlayer's state.
        let playback = app.buttons["ios.music.play"]
        let playing = app.staticTexts["ios.music.playing"]
        func tapPlayback(_ title: String) {
            // The sample can end during an accessibility query. Bind the tap
            // to its action so a late Stop cannot start a second playback.
            let action = app.buttons.matching(identifier: "ios.music.play")
                .matching(NSPredicate(format: "label == %@", title)).element
            guard waitForToolbarButton(action, in: app, timeout: 10) else {
                capture("play-control-unavailable")
                return XCTFail("Expected the Music control to offer " + title)
            }
            let target = measureSheetTarget(
                now: { ProcessInfo.processInfo.systemUptime },
                pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) },
                read: {
                    guard let sample = try? action.snapshot(), sample.isEnabled, sample.label == title else { return nil }
                    return sample.frame
                }
            )
            guard target.stable, let frame = target.frame, min(frame.width, frame.height) + 1e-9 >= 44,
                  app.state == .runningForeground, app.frame.contains(frame), action.isHittable else {
                capture("play-control-unavailable")
                return XCTFail("The Music control did not settle on " + title)
            }
            action.tap()
        }
        guard !playing.exists else {
            capture("play-before-request")
            return XCTFail("Attaching a WAV must leave playback stopped.")
        }
        tapPlayback("Play WAV")
        guard playback.wait(for: \.label, toEqual: "Stop", timeout: 6) else {
            capture("play-not-requested")
            return XCTFail("Play WAV did not change to Stop after one tap.")
        }
        guard playing.wait(for: \.label, toEqual: "Playing audio", timeout: 10) else {
            capture("play-not-started")
            return XCTFail("The selected WAV did not start after the play request.")
        }
        capture("playing")
        tapPlayback("Stop")
        guard playing.waitForNonExistence(timeout: 6),
              playback.wait(for: \.label, toEqual: "Play WAV", timeout: 6) else {
            capture("play-not-stopped")
            return XCTFail("Stop did not return the selected WAV to Play WAV.")
        }
        tap("ios.music.export")
        XCTAssertTrue(notice.wait(for: \.label, toEqual: original, timeout: 6))
        choose("Edit")
        checkEdit()
        for duplicate in ["Original", "Edit"] {
            choose(duplicate)
            XCTAssertTrue(notice.wait(for: \.label, toEqual: "This take is already open.", timeout: 6))
            checkEdit()
        }
        choose("Incomplete")
        XCTAssertTrue(notice.wait(for: \.label, toEqual: "Couldn’t open the project. Choose a complete .vmusic file.", timeout: 6))
        checkEdit()
        capture("interrupted")
        tap("vapor.panel.tab.forum")
        XCTAssertTrue(forum.wait(for: \.isSelected, toEqual: true, timeout: 5))
        tap("vapor.panel.tab.music")
        checkEdit()
        for (index, source) in [original, edit].enumerated() {
            let link = "https://vapor.town/music/" + source
            tap("ios.music.link.\(index)")
            XCTAssertTrue(app.staticTexts["ios.music.url"].wait(for: \.label, toEqual: link, timeout: 6))
            XCTAssertFalse(notice.exists)
            if index == 0 { capture("link") }
            tap("ios.music.copy")
            XCTAssertTrue(notice.wait(for: \.label, toEqual: link, timeout: 6))
            tap("ios.music.back")
            checkEdit()
        }
        tap("Return to conversation")
        tap("Back")
        tap("vapor.sessions.row.studio:studio-review", title: true)
        openMusic()
        XCTAssertTrue(app.buttons["ios.music.import"].waitForExistence(timeout: 6))
        XCTAssertFalse(first.exists || second.exists || score.exists)
        capture("separate")
        tap("Return to conversation")
        tap("Back")
        openBuildSession(in: app)
        openMusic()
        checkEdit()
        tap("ios.music.take.0")
        XCTAssertTrue(score.wait(for: \.label, toEqual: original, timeout: 6))
        XCTAssertTrue(app.buttons["ios.music.play"].exists)
        XCTAssertFalse(app.staticTexts["ios.music.playing"].exists)
        tap("Return to conversation")
        tap("ios.preview.next")
        XCTAssertTrue(app.staticTexts["ios.music.unavailable"].waitForExistence(timeout: 6))
        XCTAssertFalse(first.exists || second.exists || score.exists || app.buttons["ios.music.copy"].exists)
        capture("withdrawn")
        tap("ios.preview.next")
        tap("vapor.panel.expand")
        XCTAssertTrue(score.wait(for: \.label, toEqual: original, timeout: 8))
        XCTAssertTrue(first.isSelected)
        XCTAssertFalse(second.isSelected)
        XCTAssertTrue(app.buttons["ios.music.play"].exists)
        XCTAssertFalse(app.staticTexts["ios.music.playing"].exists)
        capture("restored")
    }

    // spec[verify app.panel.discovery+2] spec[verify app.panel.vocabulary]
    // spec[verify app.panel.built-ins+2] spec[verify field.tab.several]
    func testNewTabFindsAppsAndTheExactSharedItemAfterClosingEveryTab() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "reading"
        app.launch()
        openBuildSession(in: app)
        func tap(_ id: String, inSheet: Bool = true) {
            let button = app.buttons["vapor.panel." + id]
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8), id)
            if inSheet {
                tapSheetTarget(button, in: app, id)
            } else {
                assertTapTarget(button)
                button.tap()
            }
        }
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        let pages = app.staticTexts["ios.links.page"]
        let forum = app.buttons["vapor.panel.tab.forum"]
        let music = app.buttons["vapor.panel.tab.music"]
        XCTAssertTrue(app.buttons["ios.links.open"].waitForExistence(timeout: 8))
        tap("new", inSheet: false)
        tap("expand", inSheet: false)
        let docs = app.descendants(matching: .any)["vapor.panel.docs"]
        XCTAssertTrue(docs.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(docs.label.contains("guide to app tabs"))
        XCTAssertFalse(docs.label.contains("agent"))
        for name in ["forum", "browser", "music", "links", "notes", "files"] {
            let row = app.buttons["vapor.panel.app." + name]
            XCTAssertTrue(row.isHittable, name)
            assertTapTarget(row)
        }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", "Field")).count == 0)
        XCTAssertFalse(pages.exists)
        capture("ios-panel-apps")
        tap("app.music")
        XCTAssertTrue(music.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(forum.exists)
        XCTAssertTrue(app.descendants(matching: .any)["vapor.panel.music.web"].waitForExistence(timeout: 5))
        tap("tab.forum")
        XCTAssertTrue(forum.wait(for: \.isSelected, toEqual: true, timeout: 5))
        // Forum can be selected before New tab has a valid hit point.
        // The same button becomes Return to tab once the picker opens.
        let newTab = app.buttons.matching(identifier: "vapor.panel.new")
            .matching(NSPredicate(format: "label == %@", "New tab")).element
        guard pressConfirmedButton(newTab, in: app, "New tab", current: { forum.isSelected }) else { return }
        tap("app.music")
        XCTAssertTrue(music.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "vapor.panel.tab.music").count, 1)
        capture("ios-panel-tabs")
        tap("close")
        XCTAssertTrue(music.waitForNonExistence(timeout: 5))
        tap("close")
        XCTAssertTrue(forum.waitForNonExistence(timeout: 5))
        XCTAssertTrue(docs.waitForExistence(timeout: 5))
        tap("app.links")
        XCTAssertFalse(pages.exists)
        let offer = app.staticTexts["vapor.panel.offer"]
        XCTAssertTrue(offer.wait(for: \.label, toEqual: "Test flight", timeout: 6))
        let read = app.buttons["vapor.panel.open.links"]
        XCTAssertTrue(read.wait(for: \.isHittable, toEqual: true, timeout: 8))
        guard assertSheetTarget(read, "Read shared link") != nil else { return }
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertEqual(offer.label, "Test flight")
        XCTAssertEqual(read.label, "Read shared link")
        XCTAssertTrue(read.isEnabled)
        // The expanded panel is a sheet. Resolve its button when the touch
        // is delivered instead of replaying a point on the first window.
        read.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        guard pages.waitForExistence(timeout: 8) else {
            capture("ios-panel-missing-page")
            return XCTFail("After one tap, the reader did not appear. Offer still visible: \(offer.exists).")
        }
        XCTAssertEqual(pages.label, "Page 1 of 2")
        XCTAssertFalse(offer.exists)
        XCTAssertTrue(app.buttons["vapor.field.toggle"].wait(for: \.label, toEqual: "Expand Links", timeout: 5))
        capture("ios-panel-reading")
    }

    // spec[verify mission.keep.no-copy] spec[verify mission.domain.prompt-into]
    func testKeepRunningSessionAndReviewANewPromptAfterRefusal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "kept-session"
        app.launch()
        openBuildSession(in: app)
        func target(_ id: String) -> XCUIElement { app.buttons["vapor.kept." + id] }
        func tap(_ id: String) {
            let button = target(id)
            if id == "open" {
                for _ in 0..<4 where !button.isHittable { app.swipeUp() }
            }
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8), id)
            XCTAssertTrue(button.isEnabled)
            tapSheetTarget(button, in: app, id)
        }
        let match = app.staticTexts["vapor.kept.match"]
        let result = app.staticTexts["vapor.kept.result"]
        let prompt = app.descendants(matching: .any)["vapor.kept.prompt"]
        func scan(_ code: String) {
            tap("scan")
            tap("fixture")
            XCTAssertTrue(match.wait(for: \.label, toEqual: "Compare on Mac · " + code, timeout: 8))
            XCTAssertTrue(target("propose").waitForExistence(timeout: 6))
            XCTAssertFalse(result.exists)
        }
        tap("open")
        scan("A172F612")
        XCTAssertEqual(target("propose").label, "Ask Mac to keep session")
        XCTAssertFalse(prompt.exists)
        checkpoint("ios-session-keep", in: app) {
            match.label == "Compare on Mac · A172F612" && target("propose").isHittable && !prompt.exists
        }
        tap("propose")
        XCTAssertTrue(result.wait(for: \.label, toEqual: "Session kept. No new work started.", timeout: 7))
        XCTAssertFalse(target("propose").exists)
        checkpoint("ios-session-kept", in: app) {
            result.label == "Session kept. No new work started." && !target("propose").exists
        }
        tap("close")
        XCTAssertTrue(result.waitForNonExistence(timeout: 6))
        tap("open")
        scan("43E7A5B2")
        XCTAssertFalse(target("propose").isEnabled)
        XCTAssertTrue(prompt.wait(for: \.isHittable, toEqual: true, timeout: 6))
        tapSheetTarget(prompt, in: app, "New work in this Mission")
        let text = "Check release notes"
        enterReviewText(text, in: prompt, app: app)
        tap("done")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 8))
        tap("propose")
        XCTAssertTrue(result.wait(for: \.label, toEqual: "Your Mac declined. Nothing was submitted.", timeout: 7))
        XCTAssertFalse(match.exists)
        XCTAssertFalse(target("propose").exists)
        checkpoint("ios-session-declined", in: app) {
            result.label == "Your Mac declined. Nothing was submitted." && target("scan").isHittable && !match.exists
        }
        scan("A45A01F2")
        XCTAssertEqual(prompt.value as? String, text)
        XCTAssertEqual(target("propose").label, "Review prompt on Mac")
        checkpoint("ios-session-prompt", in: app) {
            match.label == "Compare on Mac · A45A01F2" && prompt.value as? String == text && target("propose").isHittable
        }
        tap("propose")
        XCTAssertTrue(result.wait(for: \.label, toEqual: "Prompt queued on your Mac.", timeout: 7))
        XCTAssertFalse(target("scan").exists)
        XCTAssertFalse(target("propose").exists)
        XCTAssertFalse(prompt.exists)
        checkpoint("ios-session-queued", in: app) {
            result.label == "Prompt queued on your Mac." && !target("propose").exists && !target("scan").exists
        }
    }

    // The folded header and the open picker both have a vapor.panel.new
    // button. Target the live New tab button once. Tapping again could
    // close the picker that the first tap opened.
    private func openAppsFromFoldedHeader(in app: XCUIApplication,
                                         file: StaticString = #filePath, line: UInt = #line) {
        let toggle = app.buttons["vapor.field.toggle"]
        let expand = app.buttons["vapor.panel.expand"]
        let button = app.buttons.matching(identifier: "vapor.panel.new")
            .matching(NSPredicate(format: "label == %@", "New tab")).element
        guard waitForToolbarButton(button, in: app, timeout: 8),
              toggle.exists, toggle.value as? String == "Collapsed", !expand.exists,
              button.isEnabled,
              let frame = assertSheetTarget(button, "New tab", file: file, line: line),
              app.windows.firstMatch.frame.contains(frame) else {
            checkpoint("ios-picker-missing-new-tab", in: app)
            return XCTFail("Expected New tab in the folded session header.", file: file, line: line)
        }
        // A short tap can leave the folded header untouched on a busy simulator.
        // A second action could close the picker, so send one brief press.
        button.press(forDuration: 0.15)
        let opened = waitForSheetValue(
            "Collapse Apps",
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
            read: {
                guard toggle.exists, toggle.value as? String == "Expanded",
                      expand.exists, expand.isHittable else { return nil }
                return toggle.label
            }
        )
        if !opened {
            checkpoint("ios-picker-did-not-open", in: app)
            XCTFail("New tab did not open the Apps picker with Expand available.", file: file, line: line)
        }
    }

    // spec[verify field.agent.tabs+2] spec[verify field.agent.visibility+2]
    func testReviewSessionTabsAfterAChangeAndKeepPersonalEdits() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "session-apps"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        app.launch()
        openBuildSession(in: app)

        func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons[id]
            guard button.wait(for: \.isHittable, toEqual: true, timeout: 12),
                  button.wait(for: \.isEnabled, toEqual: true, timeout: 6) else {
                checkpoint("ios-layout-missing-" + id, in: app)
                return XCTFail("Missing tab action \(id)", file: file, line: line)
            }
            tapSheetTarget(button, in: app, id, file: file, line: line)
        }
        func expandAndScan() {
            tap("vapor.panel.expand")
            tap("ios.layout.scan")
        }
        let use = app.buttons["ios.layout.use"]
        let issue = app.staticTexts["ios.layout.problem"]
        let scope = app.staticTexts["ios.layout.scope"]
        let preview = (0..<3).map { app.descendants(matching: .any)["vapor.layout.item.\($0)"] }
        func review() {
            tap("ios.layout.sample")
            XCTAssertTrue(use.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertTrue(scope.exists)
            XCTAssertFalse(issue.exists || app.buttons["ios.design.create"].exists)
            for (row, title) in zip(preview, ["1. Release files", "2. Examples", "3. Minutes"]) {
                XCTAssertTrue(row.label.contains(title))
            }
            XCTAssertTrue(preview[0].label.contains("Files") && preview[1].label.contains("Files"))
            XCTAssertTrue(preview[1].label.contains("Selected"))
            XCTAssertFalse(preview[0].label.contains("Selected"))
            XCTAssertTrue(preview[2].label.contains("Unpinned"))
        }
        func pin(_ name: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label == %@", name + ", layout only")).firstMatch
        }
        let toggle = app.buttons["vapor.field.toggle"]
        let forum = app.buttons["vapor.panel.tab.forum"]
        let examples = pin("Examples")
        let pocket = pin("Pocket")
        func apply() {
            tap("ios.layout.use")
            XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Expand Examples", timeout: 12))
            XCTAssertTrue(examples.wait(for: \.isSelected, toEqual: true, timeout: 8))
            XCTAssertTrue(forum.exists && pin("Release files").exists)
            XCTAssertFalse(pin("Minutes").exists || use.exists)
        }

        openAppsFromFoldedHeader(in: app)
        expandAndScan()
        review()
        let change = app.buttons["ios.layout.change"]
        let retry = app.buttons["ios.layout.retry"]
        func reviewing() -> Bool {
            scope.exists && preview[1].exists && use.exists && use.isEnabled && !issue.exists &&
                change.exists && change.isEnabled && change.value as? String == "Under review"
        }
        checkpoint("ios-layout-review", in: app, check: reviewing)
        guard app.state == .runningForeground,
              let reviewFrame = assertSheetTarget(change, "Change tabs on Mac"), app.windows.firstMatch.frame.contains(reviewFrame),
              change.label == "Change tabs on Mac", reviewing() else {
            checkpoint("ios-layout-lost-review", in: app)
            return XCTFail("Expected the reviewed tabs and the test Mac’s change button.")
        }
        change.tap()
        // The test Mac can acknowledge the tap before the phone checks its
        // next page. Only the withdrawn review and a fresh scan complete it.
        func revoked() -> Bool {
            issue.exists && issue.label.contains("Your tabs are unchanged") &&
                !use.exists && !change.exists && !scope.exists && preview.allSatisfy { !$0.exists } &&
                retry.exists && retry.isEnabled && retry.isHittable
        }
        let withdrawn = app.buttons.matching(identifier: "ios.layout.change")
            .matching(NSPredicate(format: "value == %@", "Changed on Mac")).firstMatch
        var acknowledged = false
        let changed = waitForSheetValue(
            "Scan a new code", timeout: 18,
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
            read: {
                guard app.state == .runningForeground else { return nil }
                if withdrawn.exists { acknowledged = true }
                guard revoked() else { return nil }
                return retry.label
            }
        )
        guard changed else {
            checkpoint("ios-layout-did-not-change", in: app)
            return XCTFail(acknowledged ? "The Mac changed its tabs but the phone did not retire the review."
                : "The phone did not show the changed tabs or acknowledge the Mac action.")
        }
        checkpoint("ios-layout-changed", in: app) { revoked() && retry.label == "Scan a new code" }
        tap("ios.layout.retry")
        review()
        apply()
        checkpoint("ios-layout-pins", in: app) { forum.exists && examples.isSelected && !pocket.exists }
        guard app.state == .runningForeground, toggle.label == "Expand Examples",
              toggle.value as? String == "Collapsed", toggle.isEnabled,
              let frame = assertSheetTarget(toggle, "Expand Examples"),
              app.windows.firstMatch.frame.contains(frame) else {
            checkpoint("ios-layout-not-folded", in: app)
            return XCTFail("Expected the folded Examples tab before expanding it.")
        }
        toggle.tap()
        let notice = app.staticTexts["vapor.layout.no-access"]
        let local = app.buttons["vapor.layout.local"]
        let expanded = waitForSheetValue(
            "Collapse Examples", timeout: 18,
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
            read: {
                guard app.state == .runningForeground, toggle.exists,
                      toggle.value as? String == "Expanded", notice.exists,
                      local.exists, local.isHittable else { return nil }
                return toggle.label
            }
        )
        guard expanded else {
            checkpoint("ios-layout-did-not-expand", in: app)
            return XCTFail("Expected the layout-only notice and the separate local action after expanding Examples.")
        }
        checkpoint("ios-layout-guide", in: app) { notice.exists && examples.isSelected && !app.buttons["vapor.panel.tab.files"].exists }
        tap("vapor.panel.edit")
        tap("vapor.panel.clear")
        let name = app.textFields["vapor.panel.name"]
        let save = app.buttons["vapor.panel.save"]
        enterReviewText("Pocket", in: name, app: app, firstEditEnables: save)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        tap("vapor.form.hide-keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 8))
        tap("vapor.panel.earlier")
        XCTAssertTrue(app.staticTexts["vapor.panel.position"].wait(for: \.label, toEqual: "Tab 2 of 4", timeout: 8))
        tap("vapor.panel.save")
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Collapse Pocket", timeout: 10))
        XCTAssertTrue(pocket.isSelected && notice.exists)
        tap("vapor.panel.new")
        expandAndScan()
        review()
        apply()
        XCTAssertTrue(pocket.exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Release files, layout only")).count, 1)
        checkpoint("ios-layout-kept", in: app) { pocket.exists && forum.exists && examples.isSelected }
    }

    // spec[verify app.native.local+3]
    func testOpenAnInstalledAppAndReopenThePrivateItem() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "session-apps"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        app.launch()
        openBuildSession(in: app)
        func capture(_ name: String) {
            XCTAssertEqual(app.state, .runningForeground)
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let control = app.buttons[id]
            guard control.wait(for: \.isHittable, toEqual: true, timeout: 10),
                  control.wait(for: \.isEnabled, toEqual: true, timeout: 5) else {
                capture("ios-installed-missing-" + id)
                XCTFail("Missing action \(id)", file: file, line: line)
                return
            }
            tapSheetTarget(control, in: app, id, file: file, line: line)
        }
        openAppsFromFoldedHeader(in: app)
        tap("vapor.panel.expand")
        XCTAssertFalse(app.buttons["ios.design.scan"].exists)
        let name = "Listening log"
        let installed = app.buttons["vapor.panel.installed.item"]
        func openLibrary() {
            tap("vapor.panel.installed")
            XCTAssertTrue(installed.waitForExistence(timeout: 10))
            XCTAssertEqual(app.buttons.matching(identifier: "vapor.panel.installed.item").count, 1)
            XCTAssertEqual(installed.label, name)
        }
        openLibrary()
        capture("ios-installed-library")
        tap("vapor.panel.installed.item")
        let addItem = app.buttons["vapor.panel.app.add"]
        XCTAssertTrue(addItem.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(app.staticTexts["No items yet."].waitForExistence(timeout: 6))
        let tab = app.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(tab.isSelected)
        capture("ios-installed-empty")
        tap("vapor.panel.app.add")
        let title = app.textFields["vapor.apps.item.title"]
        XCTAssertTrue(title.wait(for: \.isHittable, toEqual: true, timeout: 8))
        title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let introduction = app.otherElements["UIContinuousPathIntroductionView"]
        if introduction.waitForExistence(timeout: 2) { introduction.buttons["Continue"].tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        let saved = "River Light"
        title.typeText(saved)
        let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", saved), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [typed], timeout: 6), .completed)
        tap("vapor.form.hide-keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 8))
        tap("vapor.apps.item.save")
        let row = app.staticTexts[saved]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 8))
        capture("ios-installed-saved")
        tap("vapor.panel.close")
        XCTAssertTrue(tab.waitForNonExistence(timeout: 6))
        tap("vapor.panel.new")
        openLibrary()
        tap("vapor.panel.installed.item")
        XCTAssertTrue(installed.waitForNonExistence(timeout: 8))
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(tab.isSelected)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", name)).count, 1)
        capture("ios-installed-reopened")
    }

    // spec[verify files.preview.from-paired-host] spec[verify forum.page.rich+2]
    // spec[verify markdown.remote.no-fetch] spec[verify session.live.revocation]
    // spec[verify field.tab.forum-pinned+2]
    func testForumOpensOnlyTheReferencedShareAndReturnsAfterWithdrawal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "forum-image"
        app.launch()
        openBuildSession(in: app)
        let toggle = app.buttons["vapor.field.toggle"]
        let caption = app.descendants(matching: .any)["ios.forum.image.caption"]
        let guide = app.staticTexts["ios.forum.image.guide"]
        let open = app.buttons["ios.forum.image.open"]
        let files = app.buttons["ios.files.open"]
        let image = app.images["ios.files.image"]
        let next = app.buttons["ios.preview.next"]
        let expand = app.buttons["vapor.panel.expand"]
        func tap(_ control: XCUIElement, _ name: String) {
            XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 8), name)
            tapSheetTarget(control, in: app, name)
        }
        func checkCaption() {
            XCTAssertTrue(caption.wait(for: \.label, toEqual: "Six orange bars compare the build checks.", timeout: 8))
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "f_11111111")).firstMatch.exists)
            XCTAssertFalse(image.exists)
        }
        // A different library row has exactly the same image bytes.
        XCTAssertTrue(files.waitForExistence(timeout: 8))
        tap(toggle, "Open Forum")
        XCTAssertTrue(app.buttons["vapor.panel.tab.forum"].wait(for: \.isSelected, toEqual: true, timeout: 6))
        tap(expand, "Expand")
        tap(app.buttons["vapor.forum.thread.checks"], "Build checks")
        checkCaption()
        XCTAssertTrue(guide.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(open.exists)
        checkpoint("ios-forum-image-copy", in: app) {
            guide.isHittable && !open.exists && !image.exists
        }

        tap(app.buttons["Return to conversation"], "Return to conversation")
        tap(next, "Share the referenced file")
        tap(expand, "Expand")
        XCTAssertTrue(open.wait(for: \.isHittable, toEqual: true, timeout: 8))
        checkCaption()
        XCTAssertFalse(guide.exists)
        checkpoint("ios-forum-image-ready", in: app) {
            open.isHittable && !guide.exists && !image.exists
        }
        tap(open, "Open shared PNG")
        XCTAssertTrue(image.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Expand Forum", timeout: 5))
        XCTAssertEqual(image.label, "Shared PNG preview")
        checkpoint("ios-forum-image-open", in: app) {
            image.isHittable && image.label == "Shared PNG preview" && toggle.label == "Expand Forum"
        }

        tap(next, "Withdraw the shared file")
        XCTAssertTrue(image.waitForNonExistence(timeout: 8))
        XCTAssertTrue(files.waitForNonExistence(timeout: 8))
        tap(toggle, "Reopen Forum")
        tap(expand, "Expand")
        checkCaption()
        XCTAssertTrue(guide.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(open.exists)
        checkpoint("ios-forum-image-withdrawn", in: app) {
            guide.isHittable && !open.exists && !image.exists && !files.exists
        }
    }

    // spec[verify library.reader.chip] spec[verify library.reader.markdown] spec[verify session.live.revocation]
    // spec[verify library.reader.search] spec[verify library.reader.open] spec[verify library.reader.summary]
    func testReadOneSharedPDFAndClearItOnDisconnect() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "reading"
        app.launch()
        openBuildSession(in: app)
        func tap(_ id: String) {
            let control = app.buttons["ios.links." + id]
            XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 6), id)
            tapSheetTarget(control, in: app, id)
        }
        let page = app.staticTexts["ios.links.page"]
        let tab = app.buttons["ios.links.open"]
        let first = "Prepare the build."
        let second = "Publish the archive."
        let revised = "Check the signed archive."
        let summary = "Two stages."
        let replacement = "Three stages."
        func checkClosed(line: UInt = #line) {
            // The negative query over all descendants can time out on iOS 27.
            // Check every window in one snapshot of the open session.
            guard app.state == .runningForeground, let snapshot = try? app.snapshot() else {
                return XCTFail("Could not inspect the session with the reader closed.", line: line)
            }
            let hidden: Set<String> = [first, second, revised, summary, replacement, "Search links"]
            var pending = snapshot.children
            var foundActivity = false
            while let element = pending.popLast() {
                if hidden.contains(element.label) || element.identifier == "vapor.links.back" {
                    return XCTFail("The closed reader exposed PDF content or library controls.", line: line)
                }
                if element.identifier == "ios.activity.heading" { foundActivity = true }
                pending.append(contentsOf: element.children)
            }
            XCTAssertTrue(foundActivity, "Expected the session activity in the snapshot.", line: line)
        }
        XCTAssertTrue(tab.waitForExistence(timeout: 6))
        XCTAssertEqual(tab.label, "Test flight, example.org")
        XCTAssertFalse(page.exists)
        checkClosed()
        tap("open")
        XCTAssertTrue(page.wait(for: \.label, toEqual: "Page 1 of 2", timeout: 5))
        XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Preparation"].exists)
        XCTAssertFalse(app.staticTexts[summary].exists)
        XCTAssertFalse(app.buttons["vapor.links.back"].exists)
        tap("summary")
        XCTAssertTrue(app.staticTexts[summary].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["ios.links.edit"].exists)
        let editHelp = app.buttons.matching(identifier: "ios.links.editHelp")
        let help = editHelp.element
        let steps = app.staticTexts["ios.links.editSteps"]
        // The button changes width and label in place. Check the new frame
        // before asking XCTest for a hit point. A second tap reverses the action.
        func tapEditHelp(_ title: String) {
            let button = editHelp.matching(NSPredicate(format: "label == %@", title)).element
            guard waitForToolbarButton(button, in: app, timeout: 6) else {
                checkpoint("ios-links-help-unavailable", in: app)
                return XCTFail("Expected a visible, enabled " + title + " button.")
            }
            tapSheetTarget(button, in: app, title)
        }
        XCTAssertTrue(help.wait(for: \.label, toEqual: "How to edit", timeout: 5))
        tapEditHelp("How to edit")
        XCTAssertTrue(steps.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(steps.label.contains("Continue on iPhone"))
        XCTAssertTrue(steps.label.contains("show the session code"))
        XCTAssertLessThanOrEqual(steps.frame.maxY, app.buttons["ios.links.next"].frame.minY)
        XCTAssertFalse(app.buttons["ios.links.edit"].exists || app.buttons["ios.links.prepare"].exists)
        tapEditHelp("Hide steps")
        XCTAssertTrue(steps.waitForNonExistence(timeout: 5))
        tap("next")
        XCTAssertTrue(page.wait(for: \.label, toEqual: "Page 2 of 2", timeout: 5))
        XCTAssertTrue(app.staticTexts[second].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Release"].exists)
        XCTAssertFalse(app.staticTexts[first].exists)
        XCTAssertFalse(app.staticTexts[revised].exists)
        func capture(_ name: String) {
            XCTAssertEqual(app.state, .runningForeground)
            let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                      uniformTypeIdentifier: "public.png")
            XCTAssertEqual(app.state, .runningForeground)
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        capture("ios-links-page")
        tap("find")
        let search = app.descendants(matching: .any).matching(identifier: "ios.links.search").firstMatch
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(search.wait(for: \.isHittable, toEqual: true, timeout: 6))
        search.tap()
        let introduction = app.otherElements["UIContinuousPathIntroductionView"]
        if introduction.waitForExistence(timeout: 2) { introduction.buttons["Continue"].tap() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        search.typeText("build")
        tap("results")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6))
        XCTAssertEqual(search.value as? String, "build")
        tap("withText")
        tap("meaning")
        let mode = app.staticTexts["ios.links.mode"]
        let meaning = NSPredicate(format: "label IN %@", [
            "Closest passages by meaning", "Meaning search unavailable for this text. Showing text matches."
        ])
        let outcome = XCTNSPredicateExpectation(predicate: meaning, object: mode)
        XCTAssertEqual(XCTWaiter.wait(for: [outcome], timeout: 10), .completed)
        XCTAssertTrue(app.buttons["ios.links.hit.1"].exists)
        XCTAssertFalse(app.buttons["vapor.links.back"].exists)
        capture("ios-links-find")
        tap("text")
        XCTAssertTrue(mode.wait(for: \.label, toEqual: "Text matches", timeout: 6))
        XCTAssertFalse(app.buttons["ios.links.hit.2"].exists)
        tap("hit.1")
        XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: 6))
        tap("backToResults")
        XCTAssertTrue(app.buttons["ios.links.hit.1"].waitForExistence(timeout: 6))
        XCTAssertEqual(search.value as? String, "build")
        XCTAssertTrue(app.buttons["ios.links.withText"].isSelected)
        tap("closeSearch")
        XCTAssertTrue(page.wait(for: \.label, toEqual: "Page 2 of 2", timeout: 5))
        XCTAssertTrue(app.staticTexts[summary].exists)
        XCTAssertTrue(app.staticTexts[second].exists)
        tap("done")
        XCTAssertTrue(page.waitForNonExistence(timeout: 5))
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        checkClosed()
        tap("open")
        XCTAssertTrue(page.wait(for: \.label, toEqual: "Page 1 of 2", timeout: 5))
        XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: 5))
        tap("summary")
        XCTAssertTrue(app.staticTexts[summary].waitForExistence(timeout: 5))
        let next = app.buttons["ios.preview.next"]
        let activity = app.staticTexts["ios.activity.message"]
        tapSheetTarget(next, in: app, "Change the PDF on the Mac")
        XCTAssertTrue(activity.wait(for: \.label, toEqual: "Editing files", timeout: 6))
        XCTAssertTrue(page.waitForNonExistence(timeout: 5))
        XCTAssertFalse(tab.exists)
        XCTAssertFalse(app.buttons["ios.links.summary"].exists)
        checkClosed()
        capture("ios-links-changed")
        tapSheetTarget(next, in: app, "Review the revised PDF on the Mac")
        XCTAssertTrue(tab.waitForExistence(timeout: 6))
        XCTAssertFalse(page.exists)
        checkClosed()
        tap("open")
        XCTAssertTrue(page.wait(for: \.label, toEqual: "Page 1 of 3", timeout: 5))
        XCTAssertTrue(app.staticTexts[revised].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Review"].exists)
        tap("summary")
        XCTAssertTrue(app.staticTexts[replacement].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["ios.links.edit"].waitForExistence(timeout: 5))
        XCTAssertFalse(help.exists || steps.exists)
        XCTAssertFalse(app.staticTexts[summary].exists)
        XCTAssertFalse(app.staticTexts[first].exists)
        XCTAssertFalse(app.staticTexts[second].exists)
        capture("ios-links-reviewed")
        tap("find")
        tap("blank")
        XCTAssertTrue(app.buttons["ios.links.hit.3"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["ios.links.hit.1"].exists)
        tap("hit.3")
        XCTAssertTrue(app.staticTexts["No text on this page."].waitForExistence(timeout: 5))
        capture("ios-links-blank")
        tap("backToResults")
        tap("closeSearch")
        XCTAssertTrue(page.wait(for: \.label, toEqual: "Page 1 of 3", timeout: 5))
        tap("edit")
        let request = app.staticTexts["ios.links.request"]
        XCTAssertTrue(request.waitForExistence(timeout: 6))
        let draft = request.label
        XCTAssertTrue(draft.contains("085b45263ded1f86c0f180a2cf6b30b9c321aa2763ce28033ec2aa4385ef04c6"))
        XCTAssertTrue(draft.contains("c654269a08adf376be54f7a729ca4e075ef5b558ec873fe432d96c0af51004e1"))
        XCTAssertFalse(draft.contains(revised) || draft.contains(replacement))
        capture("ios-links-request")
        tap("prepare")
        let prompt = app.textFields["ios.input.text"]
        XCTAssertTrue(page.waitForNonExistence(timeout: 5))
        XCTAssertFalse(prompt.exists || app.buttons["ios.links.insert"].exists)
        let scan = app.buttons["ios.history.scanInput"]
        XCTAssertTrue(scan.wait(for: \.isHittable, toEqual: true, timeout: 6))
        tapSheetTarget(scan, in: app, "Scan a separate session code")
        // Scanning replaces the footer with a scrolling composer. Asking XCTest for
        // hittability before layout can fail outright on an invalid activation point.
        let insert = app.buttons["ios.links.insert"]
        let bounds = app.windows.firstMatch.frame
        let target = measureSheetTarget(
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
        ) {
            guard prompt.exists, insert.exists, insert.isEnabled, insert.label == "Insert edit request" else { return nil }
            let frame = insert.frame
            guard bounds.contains(frame), min(frame.width, frame.height) + 1e-9 >= 44 else { return nil }
            return frame
        }
        guard target.stable else {
            capture("ios-links-invitation-missing")
            return XCTFail("The approved edit request never settled in the composer. Last frame \(String(describing: target.frame)).")
        }
        let queue = app.buttons["ios.input.queue"]
        XCTAssertFalse(queue.isEnabled)
        tapSheetTarget(insert, in: app, "Insert the approved edit request")
        XCTAssertTrue(queue.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        XCTAssertEqual(prompt.value as? String, draft)
        XCTAssertFalse(app.staticTexts["ios.input.receipt.queue.queued"].exists)
        XCTAssertFalse(app.buttons["ios.links.insert"].exists)
        capture("ios-links-draft")
        tap("open")
        XCTAssertTrue(page.wait(for: \.label, toEqual: "Page 1 of 3", timeout: 5))
        tapSheetTarget(next, in: app, "Disconnect the Mac")
        XCTAssertTrue(app.staticTexts["ios.activity.heading"].wait(for: \.label, toEqual: "Updates paused", timeout: 6))
        XCTAssertTrue(page.waitForNonExistence(timeout: 5))
        XCTAssertTrue(tab.waitForNonExistence(timeout: 5))
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
        XCTAssertFalse(search.exists)
        checkClosed()
        capture("ios-links-cleared")
    }

    // The session and the reader can both scroll. Drag only the pane containing
    // the requested content. A long reply may span screens, a button must fit.
    private func revealTurnContent(_ element: XCUIElement, in viewport: XCUIElement,
                                   window: XCUIElement? = nil) -> Bool {
        guard element.waitForExistence(timeout: 8), viewport.waitForExistence(timeout: 6) else { return false }
        func visibleArea() -> CGRect {
            guard let window else { return viewport.frame }
            return window.frame.intersection(viewport.frame)
        }
        func fits() -> Bool {
            window == nil || visibleArea().insetBy(dx: -1, dy: -1).contains(element.frame)
        }
        for _ in 0..<6 {
            if element.isHittable && fits() { return true }
            let area = visibleArea()
            guard !area.isEmpty else { return false }
            let above = element.frame.midY < area.midY
            let start = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: above ? 0.28 : 0.72))
            let end = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: above ? 0.72 : 0.28))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return element.wait(for: \.isHittable, toEqual: true, timeout: 6) && fits()
    }

    // spec[verify summary.media.context] spec[verify session.attachment.verified]
    // spec[verify summary.reader.disclosure] spec[verify session.turn.fold+4]
    // spec[verify session.live.revocation] spec[verify session.content.relay-opt-in]
    func testReadOneOriginalReplyFoldAndRecoverAfterWithdrawal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "turn-reply"
        app.launch()
        openBuildSession(in: app)
        let title = app.staticTexts["ios.turnReply.label"]
        let summary = app.staticTexts["The launch fix passed all six checks."]
        let confirm = app.buttons["ios.turnReply.confirm"]
        let toggle = app.buttons["ios.turnReply.toggle"]
        let problem = app.staticTexts["ios.turnReply.problem"]
        let first = app.staticTexts["The first build showed an empty frame."]
        let middle = app.staticTexts["The third check caught a scroll jump."]
        let last = app.staticTexts["All six checks passed on the last build."]
        func reveal(_ element: XCUIElement, in viewport: XCUIElement) {
            XCTAssertTrue(revealTurnContent(element, in: viewport), "Could not reveal the requested reply content.")
        }
        func tap(_ id: String) {
            let identifier = "ios.turnReply." + id
            let button = app.buttons[identifier]
            reveal(button, in: app.scrollViews.containing(.button, identifier: identifier).firstMatch)
            tapSheetTarget(button, in: app, identifier)
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "ios-turn-reply-" + name
            shot.lifetime = .keepAlways
            add(shot)
        }
        func checkFolded() {
            XCTAssertTrue(first.waitForNonExistence(timeout: 6))
            XCTAssertFalse(middle.exists)
            XCTAssertFalse(last.exists)
            XCTAssertFalse(app.buttons["ios.turnReply.collapse"].exists)
        }
        func review(_ sample: String) {
            tap(sample)
            XCTAssertTrue(confirm.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertEqual(title.label, "Original reply from turn 5")
            XCTAssertTrue(summary.exists)
            XCTAssertFalse(toggle.exists)
            XCTAssertFalse(problem.exists)
            checkFolded()
        }
        func checkRetired(_ message: String) {
            XCTAssertTrue(problem.wait(for: \.label, toEqual: message, timeout: 8))
            XCTAssertFalse(title.exists)
            XCTAssertFalse(summary.exists)
            XCTAssertFalse(confirm.exists)
            XCTAssertFalse(toggle.exists)
            checkFolded()
        }
        tap("scan")
        XCTAssertTrue(app.staticTexts["ios.turnReply.instructions"].waitForExistence(timeout: 6))
        review("sample")
        capture("confirm")
        tap("confirm")
        let viewport = app.scrollViews.containing(.button, identifier: "ios.turnReply.toggle").firstMatch
        reveal(first, in: viewport)
        XCTAssertTrue(summary.exists)
        XCTAssertFalse(confirm.exists)
        capture("open")
        reveal(middle, in: viewport)
        reveal(last, in: viewport)
        capture("end")
        tap("collapse")
        checkFolded()
        XCTAssertTrue(summary.exists)
        XCTAssertEqual(toggle.label, "Show original")
        capture("folded")
        tap("toggle")
        reveal(first, in: viewport)
        tap("withdraw")
        checkRetired("Reply sharing ended. Share the reply again on your Mac to get a new code.")
        capture("withdrawn")
        tap("retry")
        review("damaged")
        tap("confirm")
        checkRetired("This reply couldn’t be opened. Check the latest turn and share it again on your Mac.")
        capture("unavailable")
        tap("retry")
        review("sample")
        tap("confirm")
        reveal(first, in: viewport)
        capture("recovered")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["ios.turnReply.scan"].waitForExistence(timeout: 6))
        checkFolded()
    }

    // spec[verify session.live.revocation] spec[verify session.content.relay-opt-in]
    func testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "turn-image"
        // XCTest can resume this async method after recording a launch
        // failure. Leave that failure intact and stop before the first tap.
        guard let run = testRun else { return XCTFail("Missing test run for the turn image.") }
        app.launch()
        guard run.totalFailureCount == 0 else { return }
        openBuildSession(in: app)
        guard run.totalFailureCount == 0 else { return }
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let window = app.windows.firstMatch
        let title = app.staticTexts["ios.turnImage.label"]
        let summary = app.staticTexts["The chart shows all six build checks."]
        let image = app.images["ios.turnImage.image"]
        let problem = app.staticTexts["ios.turnImage.problem"]
        let confirm = app.buttons["ios.turnImage.confirm"]
        func rotate(wide: Bool) async throws {
            let settled = try await rotateWindow(window, landscape: wide, seconds: 20) {
                !wide || (image.exists && image.frame.minX > title.frame.maxX)
            }
            if settled { return }
            // A live accessibility query can hang on the window that
            // just timed out. Keep the screenshot and the intended layout.
            struct RotationFailure: Error { let requested: String }
            let failure = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            failure.name = "Turn image rotation failed"
            failure.lifetime = .keepAlways
            add(failure)
            throw RotationFailure(requested: wide ? "landscape left" : "portrait")
        }
        struct ImageStepFailure: Error {
            let step: String
            let screen: String
        }
        func failed(_ step: String) -> ImageStepFailure {
            checkpoint("ios-turn-image-failed-" + step, in: app)
            let screen = "scan: \(app.buttons["ios.turnImage.scan"].exists), confirm: \(confirm.exists), " +
                "image: \(image.exists), problem: \(problem.exists)"
            return ImageStepFailure(step: step, screen: screen)
        }
        func tap(_ id: String) throws {
            let identifier = "ios.turnImage." + id
            let button = app.buttons[identifier]
            let viewport = app.scrollViews.containing(.button, identifier: identifier).firstMatch
            guard app.state == .runningForeground, revealTurnContent(button, in: viewport, window: window),
                  let frame = assertSheetTarget(button, identifier), window.frame.contains(frame),
                  app.state == .runningForeground, button.isEnabled else { throw failed(id) }
            // Window-coordinate synthesis timed out even after Scan opened.
            // Press the settled control once. Each caller checks the next
            // screen before sending another action.
            button.press(forDuration: 0.15)
        }
        func review(_ sample: String, label: String = "PNG from turn 5") throws {
            try tap(sample)
            guard confirm.wait(for: \.isHittable, toEqual: true, timeout: 8) else { throw failed("review-" + sample) }
            XCTAssertEqual(title.label, label)
            XCTAssertTrue(summary.exists)
            XCTAssertFalse(image.exists)
            XCTAssertFalse(problem.exists)
        }
        func verifyImage(label: String = "PNG from turn 5") throws {
            guard image.wait(for: \.isHittable, toEqual: true, timeout: 8) else { throw failed("display") }
            XCTAssertEqual(image.label, label)
            XCTAssertTrue(summary.exists)
            XCTAssertTrue(title.exists)
            XCTAssertFalse(confirm.exists)
            XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(image.frame))
        }
        func verifyRetired(_ message: String) throws {
            guard problem.wait(for: \.label, toEqual: message, timeout: 8) else { throw failed("retire") }
            XCTAssertFalse(image.exists)
            XCTAssertFalse(summary.exists)
            XCTAssertFalse(title.exists)
            XCTAssertFalse(confirm.exists)
        }
        try await rotate(wide: false)
        try tap("scan")
        guard app.staticTexts["ios.turnImage.instructions"].waitForExistence(timeout: 6) else {
            throw failed("open-scanner")
        }
        try review("sample")
        checkpoint("ios-turn-image-confirm", in: app) { confirm.isHittable && !image.exists }
        let portraitWidth = window.frame.width
        try tap("confirm")
        try verifyImage()
        XCTAssertGreaterThan(image.frame.minY, summary.frame.maxY)
        checkpoint("ios-turn-image-open", in: app) { image.isHittable && image.frame.minY > summary.frame.maxY }
        try await rotate(wide: true)
        XCTAssertGreaterThan(window.frame.width, portraitWidth)
        try verifyImage()
        checkpoint("ios-turn-image-wide", in: app, landscapeLeft: true) { image.isHittable && image.frame.minX > title.frame.maxX }
        try tap("withdraw")
        let ended = "Image sharing ended. Share the image again on your Mac to get a new code."
        try verifyRetired(ended)
        checkpoint("ios-turn-image-withdrawn", in: app, landscapeLeft: true) { problem.label == ended && !image.exists }
        try await rotate(wide: false)
        try tap("retry")
        try review("damaged")
        try tap("confirm")
        let damaged = "This PNG couldn’t be opened. Share the image again on your Mac."
        try verifyRetired(damaged)
        checkpoint("ios-turn-image-unavailable", in: app) { problem.label == damaged && !image.exists }
        try tap("retry")
        try review("sample")
        try tap("confirm")
        try verifyImage()
        checkpoint("ios-turn-image-recovered", in: app) { image.isHittable && image.label == "PNG from turn 5" }
        try tap("withdraw")
        try verifyRetired(ended)
        try tap("retry")
        let page = "First PDF page from turn 5"
        try review("page", label: page)
        let scope = app.staticTexts["ios.turnImage.scope"]
        XCTAssertTrue(scope.label.contains("The PDF stays on your Mac."))
        checkpoint("ios-turn-image-page-review", in: app) { confirm.isHittable && title.label == page && !image.exists }
        try tap("confirm")
        try verifyImage(label: page)
        XCTAssertFalse(scope.exists)
        checkpoint("ios-turn-image-page", in: app) { image.isHittable && image.label == page && !scope.exists }
        app.buttons["Close"].firstMatch.tap()
        guard app.buttons["ios.turnImage.scan"].waitForExistence(timeout: 5) else { throw failed("close") }
        XCTAssertFalse(image.exists)
    }

    // A second live hit query can fail inside XCTest even after the button
    // was reachable. Stop on the first hit and scroll only for a measured item.
    private func revealHistoryItem(_ element: XCUIElement, in viewport: XCUIElement, app: XCUIApplication,
                                   above bottom: CGFloat = .infinity, timeout: TimeInterval) -> Bool {
        let screen = app.frame
        let now = { ProcessInfo.processInfo.systemUptime }
        var poll: SheetTransitionPoll?
        var swipes = 0
        while app.state == .runningForeground {
            if let poll, now() >= poll.deadline { break }
            if let frame = try? element.snapshot().frame, !frame.isEmpty, !frame.isInfinite {
                if screen.intersects(frame), frame.maxY <= bottom, element.isHittable { return true }
                if swipes < 3 {
                    if frame.midY < viewport.frame.midY { viewport.swipeDown() }
                    else { viewport.swipeUp() }
                    swipes += 1
                    continue
                }
            }
            // One settling window for missing frames or the end of scrolling.
            if poll == nil { poll = SheetTransitionPoll(deadline: now() + timeout) }
            guard let delay = poll?.nextDelay(at: now()) else { break }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: delay))
        }
        return false
    }

    // spec[verify session.summary.generated+2] spec[verify session.timeline.live-history]
    // spec[verify session.timeline.chapter-reader] spec[verify session.live.revocation]
    // spec[verify summary.pending.original]
    func testLiveChangesKeepTheSelectedChapterReadableAndRetireItOnDisconnect() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "live-history"
        app.launch()
        openBuildSession(in: app)
        let conversation = app.scrollViews.containing(.staticText, identifier: "ios.activity.heading").firstMatch
        func reveal(_ element: XCUIElement, above bottom: CGFloat = .infinity) {
            XCTAssertTrue(element.waitForExistence(timeout: 8))
            XCTAssertTrue(revealHistoryItem(element, in: conversation, app: app, above: bottom, timeout: 6))
        }
        func tap(_ id: String, group: String = "history") {
            let control = app.buttons["ios." + group + "." + id]
            reveal(control)
            assertTapTarget(control)
            control.tap()
        }
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        let next = app.buttons["ios.preview.next"]
        let status = app.staticTexts["ios.activity.message"]
        let current = app.staticTexts["ios.history.chapter.3"]
        let latest = app.staticTexts["ios.history.latest"]
        let pending = app.staticTexts["ios.history.pending"]
        let first = app.staticTexts["ios.history.turn.3"]
        let signature = app.staticTexts["Verified the signature."]
        let tab = app.buttons["ios.files.open"]
        let image = app.images["ios.files.image"]
        let prompt = app.buttons["vapor.prompt.original"]
        reveal(prompt)
        XCTAssertEqual(prompt.label, "Show original")
        assertTapTarget(prompt)
        let copy = app.buttons["vapor.main.detail.copyPrompt"]
        XCTAssertTrue(copy.wait(for: \.isHittable, toEqual: true, timeout: 5))
        assertTapTarget(copy)
        prompt.tap()
        XCTAssertTrue(prompt.wait(for: \.label, toEqual: "Show formatted", timeout: 5))
        assertTapTarget(prompt)
        tap("read")
        XCTAssertTrue(app.staticTexts["Started release checks."].waitForExistence(timeout: 8))
        XCTAssertTrue(signature.waitForExistence(timeout: 8))
        XCTAssertEqual(latest.label, "Latest turn 4 summary")
        XCTAssertFalse(tab.exists)
        XCTAssertEqual(status.label, "Running commands")
        XCTAssertLessThan(current.frame.midY, latest.frame.midY)
        tap("turns.3")
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Checked the icons."].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["ios.history.turns.1"].exists)
        next.tap()
        XCTAssertTrue(status.wait(for: \.label, toEqual: "Editing files", timeout: 6))
        reveal(pending)
        XCTAssertEqual(pending.label, "No summary yet for turn 5.")
        XCTAssertEqual(prompt.label, "Show formatted")
        XCTAssertTrue(conversation.staticTexts["Build iOS companion"].exists)
        XCTAssertTrue(first.exists)
        XCTAssertEqual(latest.label, "Turn 4 summary")
        XCTAssertTrue(signature.exists)
        XCTAssertLessThan(latest.frame.midY, pending.frame.midY)
        capture("ios-history-pending")
        next.tap()
        let newChapter = app.staticTexts["ios.history.chapter.5"]
        XCTAssertTrue(newChapter.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Published the build."].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Uploaded the release."].waitForExistence(timeout: 6))
        XCTAssertEqual(status.label, "Running commands")
        XCTAssertFalse(pending.exists)
        XCTAssertEqual(prompt.label, "Show formatted")
        XCTAssertEqual(latest.label, "Latest turn 5 summary")
        XCTAssertLessThan(newChapter.frame.midY, latest.frame.midY)
        XCTAssertTrue(current.waitForExistence(timeout: 6))
        XCTAssertLessThan(latest.frame.midY, current.frame.midY)
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["ios.history.turn.4"].wait(for: \.label, toEqual: "Turn 4 summary", timeout: 6))
        // The turn 3 heading alone can fit while turn 4 is below the tab bar.
        // Show both answers in the rollover checkpoint.
        let tabs = app.buttons["vapor.compact.tab.sessions"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 5))
        reveal(signature, above: tabs.frame.minY)
        let icons = app.staticTexts["Checked the icons."]
        XCTAssertTrue(icons.isHittable)
        XCTAssertLessThanOrEqual(icons.frame.maxY, tabs.frame.minY)
        XCTAssertLessThanOrEqual(signature.frame.maxY, tabs.frame.minY)
        XCTAssertTrue(app.staticTexts["Prepared the build."].waitForExistence(timeout: 6))
        capture("ios-history-rollover")
        tap("offerImage", group: "files")
        reveal(tab)
        XCTAssertTrue(tab.label.contains("Shared PNG"))
        XCTAssertFalse(tab.label.localizedCaseInsensitiveContains("turn"))
        XCTAssertFalse(image.exists)
        tap("open", group: "files")
        XCTAssertTrue(image.waitForExistence(timeout: 6))
        tap("done", group: "files")
        XCTAssertTrue(image.waitForNonExistence(timeout: 6))
        reveal(latest)
        XCTAssertEqual(latest.label, "Latest turn 5 summary")
        capture("ios-history-file")
        next.tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: 6))
        XCTAssertFalse(newChapter.exists)
        XCTAssertFalse(latest.exists)
        XCTAssertFalse(tab.exists)
        XCTAssertFalse(app.staticTexts["Uploaded the release."].exists)
        next.tap()
        XCTAssertTrue(app.buttons["ios.history.read"].waitForExistence(timeout: 6))
        XCTAssertFalse(first.exists)
        XCTAssertFalse(latest.exists)
        XCTAssertFalse(tab.exists)
        capture("ios-history-reconnect")
        tap("read")
        reveal(latest)
        XCTAssertEqual(latest.label, "Latest turn 5 summary")
        XCTAssertTrue(app.staticTexts["Uploaded the release."].waitForExistence(timeout: 6))
        XCTAssertFalse(first.exists)
        XCTAssertFalse(tab.exists)
        XCTAssertFalse(image.exists)
        XCTAssertTrue(app.staticTexts["Published the build."].exists)
        // A finished turn can supply the identical result for the status,
        // chapter and latest turn. Keep the roles, but read its prose once.
        guard app.state == .runningForeground, next.isEnabled,
              let frame = assertSheetTarget(next, "Next"),
              app.windows.firstMatch.frame.contains(frame) else {
            return XCTFail("Expected Next in the reconnected session header.")
        }
        // The last update retires Next. Keep one press and capture a missed transition.
        next.press(forDuration: 0.15)
        let idle = status.wait(for: \.label, toEqual: "Idle", timeout: 6)
        if !idle { capture("ios-history-missed-next") }
        XCTAssertTrue(idle, "The last preview update did not reach Idle.")
        XCTAssertTrue(latest.wait(for: \.label, toEqual: "Current chapter and latest turn 5 summary", timeout: 6))
        let result = app.staticTexts.matching(NSPredicate(format: "label == %@", "Uploaded the release."))
        XCTAssertEqual(result.count, 1)
        XCTAssertFalse(app.staticTexts["Published the build."].exists)
        XCTAssertTrue(app.buttons["ios.history.earlier"].exists)
        XCTAssertTrue(prompt.exists)
        XCTAssertTrue(copy.exists)
        reveal(result.firstMatch, above: tabs.frame.minY)
        capture("ios-history-restored")
    }

    // spec[verify session.live.revocation] spec[verify session.timeline.chapter-reader]
    // spec[verify session.summary.generated+2] spec[verify session.timeline.live-history]
    // spec[verify session.timeline.composer]
    func testSummaryHistoryClosesWhenUpdatesPause() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "history"
        app.launch()
        openBuildSession(in: app)
        let conversation = app.scrollViews.containing(.staticText, identifier: "ios.activity.heading").firstMatch
        func reveal(_ element: XCUIElement, in viewport: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 6))
            guard revealHistoryItem(element, in: viewport, app: app, timeout: 4) else {
                let failure = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                failure.name = "ios-history-unreachable"
                failure.lifetime = .keepAlways
                add(failure)
                XCTFail("\(element.identifier) at \(element.frame) unreachable within \(viewport.frame)")
                return
            }
        }
        func tap(_ id: String) {
            let control = app.buttons["ios.history." + id]
            reveal(control, in: conversation)
            assertTapTarget(control)
            control.tap()
        }
        let heading = app.staticTexts["ios.activity.heading"]
        let activity = app.staticTexts["ios.activity.message"]
        let next = app.buttons["ios.preview.next"]
        let current = app.staticTexts["ios.history.chapter.3"]
        let chapter = app.staticTexts["Started release checks."]
        let latest = app.staticTexts["ios.history.latest"]
        let turn = app.staticTexts["Verified the signature."]
        let earlier = app.staticTexts["Prepared the build."]
        let first = app.staticTexts["ios.history.turn.1"]
        let firstText = app.staticTexts["Built the app."]
        let secondText = app.staticTexts["Signed the archive."]
        func checkSummaries() {
            XCTAssertTrue(current.wait(for: \.label, toEqual: "Current chapter summary", timeout: 5))
            XCTAssertTrue(latest.wait(for: \.label, toEqual: "Latest turn 3 summary", timeout: 5))
            XCTAssertTrue(chapter.waitForExistence(timeout: 5))
            XCTAssertTrue(turn.waitForExistence(timeout: 5))
            XCTAssertLessThan(current.frame.midY, chapter.frame.midY)
            XCTAssertLessThan(chapter.frame.midY, latest.frame.midY)
            XCTAssertLessThan(latest.frame.midY, turn.frame.midY)
        }
        func checkClosed() {
            XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
            for element in [current, chapter, turn, earlier, first, firstText, secondText] {
                XCTAssertFalse(element.exists)
            }
        }
        XCTAssertTrue(activity.wait(for: \.label, toEqual: "Running commands", timeout: 5))
        checkClosed()
        tap("read")
        checkSummaries()
        let scan = app.buttons["ios.history.scanInput"]
        XCTAssertTrue(scan.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(conversation.waitForExistence(timeout: 5))
        XCTAssertLessThan(abs(scan.frame.minY - conversation.frame.maxY), 44,
                          "The collapsed input control should sit directly below the conversation.")
        XCTAssertFalse(earlier.exists)
        tap("earlier")
        XCTAssertTrue(earlier.waitForExistence(timeout: 5))
        XCTAssertFalse(firstText.exists)
        tap("turns.1")
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(firstText.waitForExistence(timeout: 5))
        XCTAssertTrue(secondText.waitForExistence(timeout: 5))
        XCTAssertLessThan(firstText.frame.midY, secondText.frame.midY)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "ios-summary-turns"
        image.lifetime = .keepAlways
        add(image)
        tap("turns.1")
        XCTAssertTrue(first.waitForNonExistence(timeout: 4))
        XCTAssertFalse(firstText.exists)
        let prompt = app.textFields["ios.input.text"]
        XCTAssertFalse(prompt.exists)
        tap("scanInput")
        XCTAssertTrue(prompt.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertLessThan(latest.frame.midY, prompt.frame.minY)
        XCTAssertFalse(app.buttons["ios.input.queue"].isEnabled)
        prompt.tap()
        prompt.typeText("Check the app")
        let queue = app.buttons["ios.input.queue"]
        XCTAssertTrue(queue.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        reveal(queue, in: app.scrollViews.containing(.button, identifier: "ios.input.queue").firstMatch)
        assertTapTarget(queue)
        queue.tap()
        let queued = app.staticTexts["ios.input.receipt.queue.queued"]
        XCTAssertTrue(queued.waitForExistence(timeout: 5))
        let receipt = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        receipt.name = "ios-history-reply"
        receipt.lifetime = .keepAlways
        add(receipt)
        next.tap()
        XCTAssertTrue(heading.wait(for: \.label, toEqual: "Question", timeout: 5))
        checkSummaries()
        XCTAssertTrue(earlier.exists)
        next.tap()
        XCTAssertTrue(heading.wait(for: \.label, toEqual: "Permission", timeout: 5))
        XCTAssertTrue(earlier.exists)
        next.tap()
        XCTAssertTrue(heading.wait(for: \.label, toEqual: "Updates paused", timeout: 5))
        checkClosed()
        XCTAssertFalse(prompt.exists)
        XCTAssertFalse(queued.exists)
        XCTAssertFalse(app.buttons["ios.history.read"].exists)
        next.tap()
        XCTAssertTrue(app.buttons["ios.history.read"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["ios.history.scanInput"].exists)
        checkClosed()
        XCTAssertFalse(prompt.exists)
        XCTAssertFalse(queued.exists)
        tap("read")
        XCTAssertTrue(activity.wait(for: \.label, toEqual: "Working", timeout: 5))
        checkSummaries()
        XCTAssertFalse(earlier.exists)
        tap("earlier")
        tap("turns.1")
        XCTAssertTrue(firstText.waitForExistence(timeout: 5))
        next.tap()
        XCTAssertTrue(activity.wait(for: \.label, toEqual: "Editing files", timeout: 5))
        checkSummaries()
        reveal(firstText, in: conversation)
        XCTAssertTrue(secondText.exists)
    }

    // spec[verify session.timeline.one-across-harnesses] spec[verify session.live.revocation]
    // spec[verify session.activity.thinking-first] spec[verify session.activity.tools-summarized]
    func testHarnessSwitchRetainsOneSessionButRequiresFreshSummaryAccess() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "handoff"
        app.launch()
        openBuildSession(in: app)
        let next = app.buttons["ios.preview.next"]
        let message = app.staticTexts["ios.activity.message"]
        let recent = app.staticTexts["ios.activity.recent"]
        let change = app.staticTexts["ios.activity.switch"]
        let read = app.buttons["ios.history.read"]
        let latest = app.staticTexts["ios.history.latest"]
        func advance(_ label: String) {
            XCTAssertTrue(next.wait(for: \.isHittable, toEqual: true, timeout: 8))
            next.tap()
            XCTAssertTrue(message.wait(for: \.label, toEqual: label, timeout: 8))
        }
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        XCTAssertTrue(message.wait(for: \.label, toEqual: "Running commands", timeout: 8))
        XCTAssertTrue(read.wait(for: \.isHittable, toEqual: true, timeout: 8))
        read.tap()
        XCTAssertTrue(latest.waitForExistence(timeout: 6))
        advance("Reading files")
        advance("Thinking")
        XCTAssertTrue(recent.wait(for: \.label, toEqual: "Recent tools · Running commands · Reading files", timeout: 6))
        XCTAssertTrue(app.staticTexts["Verified the signature."].exists)
        XCTAssertFalse(change.exists)
        capture("ios-activity-thinking")
        advance("Working")
        XCTAssertTrue(change.wait(for: \.label, toEqual: "Switched from Codex to Claude", timeout: 6))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "/private/fixture")).firstMatch.exists)
        XCTAssertFalse(recent.exists)
        XCTAssertTrue(latest.waitForNonExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["Verified the signature."].exists)
        XCTAssertTrue(read.wait(for: \.isHittable, toEqual: true, timeout: 6))
        capture("ios-activity-switched")
        advance("Searching")
        read.tap()
        XCTAssertTrue(app.staticTexts["Uploaded the release."].waitForExistence(timeout: 6))
        XCTAssertEqual(app.staticTexts.matching(identifier: "ios.activity.switch").count, 1)
        XCTAssertEqual(app.staticTexts.matching(identifier: "ios.history.latest").count, 1)
        XCTAssertFalse(app.buttons["ios.history.scanInput"].exists)
        capture("ios-activity-continued")
        advance("Waiting for an update from Mac Studio.")
        XCTAssertTrue(latest.waitForNonExistence(timeout: 6))
        XCTAssertFalse(change.exists)
        XCTAssertFalse(recent.exists)
    }

    // spec[verify session.live.freshness]
    // spec[verify session.grid.activity] spec[verify approval-request.left-needs-you]
    // spec[verify markdown.rich.shared]
    func testOpenSessionTracksActivityAndRetiresOldRequests() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "1"
        app.launch()
        let row = openBuildSession(in: app)
        let heading = app.staticTexts["ios.activity.heading"]
        let message = app.staticTexts["ios.activity.message"]
        let help = app.staticTexts["ios.activity.guidance"]
        let updated = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Updated ")).firstMatch
        let rexInstructions = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "Rex", "Mac Studio"))
        func expect(_ title: String, _ text: String) {
            XCTAssertTrue(message.wait(for: \.label, toEqual: text, timeout: 8))
            XCTAssertTrue(message.isHittable)
            XCTAssertEqual(heading.label, title)
        }
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        expect("Current turn", "Running commands")
        XCTAssertTrue(updated.exists)
        let next = app.buttons["ios.preview.next"]
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        next.tap()
        let question = app.descendants(matching: .any)["ios.activity.question"]
        let text = question.descendants(matching: .staticText).firstMatch
        XCTAssertTrue(text.wait(for: \.label, toEqual: "Run the tests again?", timeout: 8))
        XCTAssertTrue(text.isHittable)
        XCTAssertEqual(heading.label, "Question")
        XCTAssertTrue(help.label.contains("Rex"))
        XCTAssertEqual(rexInstructions.count, 1)
        XCTAssertTrue(app.buttons["Copy session info"].isHittable)
        next.tap()
        expect("Permission", "Review **the**  file change.")
        XCTAssertFalse(question.exists)
        XCTAssertEqual(rexInstructions.count, 1)
        XCTAssertFalse(app.buttons["Allow once"].exists)
        next.tap()
        expect("Updates paused", "Waiting for an update from Mac Studio.")
        XCTAssertFalse(updated.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "file change.")).firstMatch.exists)
        if row.exists { XCTAssertFalse(row.label.contains("file change.")) }
        XCTAssertFalse(help.exists)
        XCTAssertFalse(app.buttons["Copy session info"].exists)
        XCTAssertFalse(app.buttons["vapor.session.draftBrief"].exists)
        capture("ios-activity-paused")
        next.tap()
        expect("Current turn", "Working")
        XCTAssertFalse(app.staticTexts["ios.session.state"].exists)
        XCTAssertFalse(help.exists)
        next.tap()
        expect("Current turn", "Editing files")
        XCTAssertTrue(updated.exists)
        capture("ios-activity-resumed")
        next.tap()
        expect("Current turn", "Waiting for client status")
        XCTAssertFalse(question.exists)
        XCTAssertFalse(help.exists)
        let back = app.buttons["Back"]
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 5))
        back.tap()
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(row.label.contains("Waiting for client status"), row.label)
        XCTAssertFalse(row.label.contains("Editing files"), row.label)
        capture("ios-activity-waiting")
        openBuildSession(in: app)
        expect("Current turn", "Waiting for client status")
        next.tap()
        expect("Status", "Waiting for your next message")
        XCTAssertFalse(question.exists)
        XCTAssertFalse(help.exists)
        capture("ios-activity-ready")
        XCTAssertFalse(next.exists)
        XCTAssertEqual(rexInstructions.count, 0)
        XCTAssertTrue(app.buttons["Copy session info"].isHittable)

        // The next launch replaces the running app. A separate terminate()
        // timed out after the last activity checkpoint on iOS 27.
        checkQuestionWhileReadingALongPrompt(in: app)
    }

    // A partial name or prompt can already enable the action. Never replay
    // a keystroke, and confirm the complete field before saving or sending.
    private func enterReviewText(_ text: String, in field: XCUIElement, app: XCUIApplication,
                                 firstEditEnables save: XCUIElement? = nil,
                                 file: StaticString = #filePath, line: UInt = #line) {
        let introduction = app.otherElements["UIContinuousPathIntroductionView"]
        if introduction.waitForExistence(timeout: 2) { introduction.buttons["Continue"].tap() }
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitForExistence(timeout: 10), field.isHittable, field.isEnabled else {
            return XCTFail("The review editor did not open the keyboard.", file: file, line: line)
        }

        var used = false
        var confirmed: String?
        var diagnostic: XCUIScreenshot?
        func received(_ expected: String) -> Bool {
            let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: field)
            let result = XCTWaiter.wait(for: [typed], timeout: 6)
            guard result == .completed || result == .timedOut else { return false }
            guard app.state == .runningForeground else { return false }
            let observed = field.value as? String
            if observed == expected { return true }
            guard result == .timedOut, let save else { return false }

            let guidance = app.staticTexts["vapor.panel.name-guidance"]
            let position = app.staticTexts["vapor.panel.position"]
            let hide = app.buttons["vapor.form.hide-keyboard"]
            func editing() -> Bool {
                app.state == .runningForeground && keyboard.exists && hide.exists && hide.isHittable &&
                    field.exists && field.isEnabled && field.isHittable && guidance.exists &&
                    save.exists && save.isEnabled && position.exists && position.label == "Tab 3 of 4"
            }
            let accepted = confirmLateTabLetter(expected, previous: confirmed, observed: observed, used: &used,
                                                editing: editing, capture: { diagnostic = XCUIScreen.main.screenshot() },
                                                read: { app.textFields["vapor.panel.name"].value as? String })
            if accepted { diagnostic = nil }
            return accepted
        }

        let complete: Bool
        if let save {
            // A valid first letter must enable Save without dismissing the
            // keyboard or moving the rest of the form. Never refocus the
            // field or repeat input to complete a failed edit.
            let first = String(text.prefix(1))
            let guidance = app.staticTexts["vapor.panel.name-guidance"]
            let hide = app.buttons["vapor.form.hide-keyboard"]
            guard text.count > 1, save.exists, save.wait(for: \.isEnabled, toEqual: false, timeout: 6),
                  guidance.exists, hide.exists else {
                checkpoint("ios-layout-name-empty", in: app)
                return XCTFail("Expected name guidance and disabled Save after Clear.", file: file, line: line)
            }
            let height = guidance.frame.height
            pressKeyboardKey(first, on: keyboard, in: app)
            guard received(first) else {
                checkpoint("ios-layout-name-start", in: app)
                return XCTFail("Expected only the first letter of the tab name.", file: file, line: line)
            }
            guard save.wait(for: \.isEnabled, toEqual: true, timeout: 6) else {
                checkpoint("ios-layout-name-save", in: app)
                return XCTFail("Expected the first character to enable Save in the tab editor.", file: file, line: line)
            }
            guard keyboard.exists, hide.exists, hide.isHittable, field.isHittable, field.value as? String == first else {
                checkpoint("ios-layout-name-focus", in: app)
                return XCTFail("Expected the tab name to keep keyboard focus after the first letter.", file: file, line: line)
            }
            guard height > 0, guidance.exists, abs(guidance.frame.height - height) < 1 else {
                checkpoint("ios-layout-name-guidance", in: app)
                return XCTFail("Expected the tab name guidance to stay in place during editing.", file: file, line: line)
            }
            confirmed = first
            complete = enterPromptKeys(String(text.dropFirst()), type: { pressKeyboardKey($0, on: keyboard, in: app) }) { tail in
                guard received(first + tail), keyboard.exists, hide.exists, hide.isHittable, field.isHittable else { return false }
                confirmed = first + tail
                return true
            }
        } else {
            field.typeText(text)
            complete = received(text)
        }
        guard complete else {
            if let diagnostic {
                let image = XCTAttachment(screenshot: diagnostic)
                image.name = "ios-review-text-incomplete"
                image.lifetime = .keepAlways
                add(image)
            } else {
                checkpoint("ios-review-text-incomplete", in: app)
            }
            return XCTFail("The review editor did not accept the complete text.", file: file, line: line)
        }
        XCTAssertEqual(field.value as? String, text, file: file, line: line)
    }

    // A window tap can wait for system interruptions and land on an old
    // position. Activate the named row only after both buttons settle.
    @discardableResult
    private func openBuildSession(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let rowID = "vapor.sessions.row.studio:studio-build"
        let actionsID = "ios.sessions.actions.studio:studio-build"
        let row = app.buttons[rowID]
        func failed(_ message: String) -> XCUIElement {
            if app.state == .runningForeground {
                let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                attachment.name = "Open studio build"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            XCTFail(message, file: file, line: line)
            return row
        }
        guard app.wait(for: .runningForeground, timeout: 10) else {
            return failed("The session list did not enter the foreground.")
        }
        let window = app.windows.firstMatch
        let actions = app.buttons[actionsID]
        guard let target = SettledSessionRow.measure(
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
            read: {
                guard app.state == .runningForeground,
                      let sample = SettledSessionRow.sample(in: window, rowID: rowID, actionsID: actionsID),
                      app.frame.contains(sample.row), row.isHittable, actions.isHittable else { return nil }
                return sample
            }
        ) else {
            return failed("The Mac Studio build row and its actions did not settle in the foreground window.")
        }
        guard app.state == .runningForeground, window.frame == target.window else {
            return failed("The build row lost its settled window.")
        }
        // Holding the row can open Session actions. Tap the title once,
        // relative to the live button so a scroll cannot leave a stale point.
        row.coordinate(withNormalizedOffset: target.titleOffset).tap()
        let heading = app.staticTexts["ios.activity.heading"]
        guard heading.waitForExistence(timeout: 8) else {
            let menuOpen = app.buttons["Open session"].exists && app.buttons["Close"].exists
            return failed("No activity after opening the build at \(target.row). Actions open: \(menuOpen).")
        }
        guard heading.wait(for: \.label, toEqual: "Current turn", timeout: 8) else {
            return failed("The build opened without its current turn.")
        }
        // Both review flows open the real session panel. Only scripted
        // activity previews have a Next button to advance the clock.
        let mode = app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] ?? ""
        let destination = ["session-apps", "kept-session"].contains(mode)
            ? app.buttons["vapor.panel.new"] : app.buttons["ios.preview.next"]
        // The heading can arrive before the control has a frame. Asking
        // XCTest for a hit point then can end the run inside the query.
        guard waitForToolbarButton(destination, in: app, timeout: 8) else {
            return failed("The current turn opened without its expected session control.")
        }
        return row
    }

    // spec[verify notification.browser.private] spec[verify view.browser.pin]
    func testBrowserRequestsPointToTheRightDeviceAndLeavePermissionsAlone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "browser"
        app.launch()
        openBuildSession(in: app)
        let next = app.buttons["ios.preview.next"]
        let heading = app.staticTexts["ios.activity.heading"]
        let text = app.staticTexts["ios.activity.message"]
        let copy = app.buttons["Copy session info"]
        let pin = app.buttons["vapor.panel.browser.pin"]
        let tab = app.buttons["vapor.panel.tab.shared-browser"]
        XCTAssertTrue(text.wait(for: \.label, toEqual: "Running commands", timeout: 8),
                      "The simulator opened a different session before the first Browser request.")
        for (checkpoint, expected) in [
            ("ios-session-point", "Point to an element in Vapor Browser on Mac Studio."),
            ("ios-session-browser", "Continue in Vapor Browser on Mac Studio."),
            ("ios-session-shared", "Mac Studio is sharing a tab with your paired iPhone."),
        ] {
            next.tap()
            XCTAssertTrue(text.wait(for: \.label, toEqual: expected, timeout: 8))
            XCTAssertTrue(text.isHittable, checkpoint)
            XCTAssertEqual(heading.label, "Vapor Browser")
            XCTAssertFalse(copy.exists)
            XCTAssertFalse(app.staticTexts["ios.activity.guidance"].exists)
            if checkpoint == "ios-session-shared" {
                XCTAssertTrue(pin.wait(for: \.isHittable, toEqual: true, timeout: 8))
                assertTapTarget(pin)
            } else {
                XCTAssertFalse(pin.exists)
            }
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = checkpoint
            image.lifetime = .keepAlways
            add(image)
        }
        pin.tap()
        XCTAssertTrue(tab.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(tab.wait(for: \.isSelected, toEqual: true, timeout: 8))
        XCTAssertFalse(app.descendants(matching: .any)["ios.browser.page"].exists)
        next.tap()
        XCTAssertTrue(heading.wait(for: \.label, toEqual: "Permission", timeout: 8))
        XCTAssertTrue(tab.wait(for: \.exists, toEqual: false, timeout: 8))
        XCTAssertFalse(pin.exists)
        XCTAssertEqual(text.label, "Review changes")
        XCTAssertTrue(app.staticTexts["ios.activity.guidance"].label.contains("Rex"))
        XCTAssertFalse(app.buttons["Allow once"].exists)
        XCTAssertTrue(copy.wait(for: \.isHittable, toEqual: true, timeout: 8))
        next.tap()
        XCTAssertTrue(text.wait(for: \.label, toEqual: "Editing files", timeout: 8))
        XCTAssertFalse(pin.exists)
        XCTAssertFalse(next.exists)
    }

    private func checkQuestionWhileReadingALongPrompt(in app: XCUIApplication) {
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "scrolled"
        app.launch()
        openBuildSession(in: app)
        let heading = app.staticTexts["ios.activity.heading"]
        XCTAssertTrue(heading.wait(for: \.isHittable, toEqual: true, timeout: 5))
        // The composer can occupy the middle of the screen. Scroll the
        // conversation itself until the original heading leaves its viewport.
        let conversation = app.scrollViews.containing(.staticText, identifier: "ios.activity.heading").firstMatch
        XCTAssertTrue(conversation.waitForExistence(timeout: 5))
        for _ in 0..<3 where heading.isHittable { conversation.swipeUp() }
        XCTAssertTrue(heading.wait(for: \.isHittable, toEqual: false, timeout: 5))
        app.buttons["ios.preview.next"].tap()
        let question = app.descendants(matching: .any)["ios.activity.question"]
        let text = question.descendants(matching: .staticText).firstMatch
        XCTAssertTrue(text.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(text.label, "Run the tests again?")
        XCTAssertTrue(app.buttons["Copy session info"].isHittable)
        XCTAssertFalse(app.buttons["Answer in Mission"].exists)
    }

    // spec[verify ui.action.primary] spec[verify session.archive.stop-before-close]
    func testIdleSessionShowsItsTitleAndOneCopyableRexPathWithoutADecision() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-archive"
        app.launch()
        let row = app.buttons["vapor.sessions.row.studio:studio-review"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let heading = app.staticTexts["ios.activity.heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        let title = app.staticTexts.matching(NSPredicate(format: "label == %@", "Review relay changes"))
        XCTAssertEqual(title.count, 1, "Only the detail title should be accessible.")
        XCTAssertLessThan(title.firstMatch.frame.maxY, heading.frame.minY)
        XCTAssertFalse(app.staticTexts["ios.activity.guidance"].exists)
        let info = app.buttons["Copy session info"]
        XCTAssertEqual(info.value as? String, "Mac Studio / vapor / review")
        assertTapTarget(info)
        let draft = app.buttons["vapor.session.draftBrief"]
        let archive = app.buttons["Archive session"]
        assertTapTarget(draft)
        assertTapTarget(archive)
        XCTAssertLessThan(draft.frame.maxX, archive.frame.minX)
    }

    func testHoldingAnIconShowsHelpAndASessionSupportsEdgeBack() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()

        let newSession = app.buttons["New session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 8))
        newSession.press(forDuration: 0.65)
        let tip = app.staticTexts["vapor.icon.tooltip"]
        XCTAssertTrue(tip.waitForExistence(timeout: 2))
        XCTAssertEqual(tip.label, "New session")
        XCTAssertFalse(app.buttons["Cancel"].exists)
        newSession.tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        cancel.tap()

        let row = app.descendants(matching: .any).matching(identifier: "vapor.sessions.row.studio:studio-review").firstMatch
        row.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        center.press(forDuration: 0.1, thenDragTo: right)
        XCTAssertTrue(back.exists)
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.45))
        edge.press(forDuration: 0.1, thenDragTo: center)
        XCTAssertTrue(row.waitForExistence(timeout: 3))
    }

    func testLongPressAndSwipeOpenTheSameSessionActions() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launch()
        let row = app.descendants(matching: .any).matching(identifier: "vapor.sessions.row.studio:studio-review").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        // This Mac reports Waiting without an attention request.
        XCTAssertTrue(app.buttons["Copy session info"].exists)
        XCTAssertFalse(app.staticTexts["ios.activity.guidance"].exists)
        back.tap()
        row.press(forDuration: 0.65)
        let open = app.buttons["Open session"]
        XCTAssertTrue(open.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Copy prompt"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.swipeLeft()
        XCTAssertTrue(open.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Copy prompt"].exists)
        open.tap()
        XCTAssertTrue(back.waitForExistence(timeout: 3))
    }
}
