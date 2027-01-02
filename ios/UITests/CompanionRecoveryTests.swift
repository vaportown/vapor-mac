// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
final class CompanionRecoveryTests: XCTestCase {
    private let app = XCUIApplication()

    private func launch(_ scenario: String) {
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = scenario
        app.launch()
    }

    private func capture(_ name: String, check: (() -> Bool)? = nil) {
        guard app.state == .runningForeground || app.wait(for: .runningForeground, timeout: 5) else {
            return XCTFail("Vapor left the foreground before \(name).")
        }
        if let check, !check() {
            return XCTFail("Lost the expected screen before \(name).")
        }
        // Only the ordered access and model checks use the simulator handoff.
        // Local runs and failure diagnostics still capture the screen directly.
        let png: Data
        do {
            if check != nil, let frame = try QuestionFrame.request(name) {
                png = frame
            } else {
                png = XCUIScreen.main.screenshot().pngRepresentation
            }
        } catch {
            return XCTFail("Could not capture \(name). \(error)")
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(app.state, .runningForeground, "Vapor left the foreground during \(name).")
        if let check { XCTAssertTrue(check(), "Lost the expected screen during \(name).") }
    }

    @discardableResult
    private func button(_ id: String) -> XCUIElement {
        let item = app.buttons[id]
        XCTAssertTrue(item.exists || item.waitForExistence(timeout: 8), id)
        return item
    }

    #if DEBUG && targetEnvironment(simulator)
    // The first key can arrive before the keyboard accepts the rest of a
    // synthetic burst. Wait for that exact edit before sending the suffix.
    private func typeOnce(_ text: String, send: (String, String) -> Bool) -> Bool {
        let first = String(text.prefix(1))
        guard !first.isEmpty else { return false }
        guard send(first, first) else { return false }
        let rest = String(text.dropFirst())
        return rest.isEmpty || send(rest, text)
    }

    func testOnlyAConfirmedFirstEditAllowsTheRestOfTheMessage() {
        var parts: [String] = []
        var values: [String] = []
        func record(_ piece: String, _ expected: String) -> Bool {
            parts.append(piece)
            values.append(expected)
            return true
        }
        XCTAssertFalse(typeOnce("", send: record))
        XCTAssertTrue(typeOnce("C", send: record))
        XCTAssertFalse(typeOnce("Check") { part, value in
            _ = record(part, value)
            return false
        })
        XCTAssertEqual(parts, ["C", "C"])
        XCTAssertTrue(typeOnce("🧑‍💻 ok", send: record))
        XCTAssertEqual(parts, ["C", "C", "🧑‍💻", " ok"])
        XCTAssertEqual(values, ["C", "C", "🧑‍💻", "🧑‍💻 ok"])
        XCTAssertFalse(typeOnce("Check") { part, value in
            _ = record(part, value)
            return part == "C"
        })
        XCTAssertEqual(parts.suffix(2), ["C", "heck"])
        XCTAssertEqual(values.suffix(2), ["C", "Check"])
    }

    /// Changing either receipt can move the message field.
    /// Resolve the new layout before the one tap. Never replay a typed piece.
    private func typeMessage(_ text: String, stage: String, file: StaticString = #filePath, line: UInt = #line) {
        let prompt = app.textFields["ios.input.text"]
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitForNonExistence(timeout: 6),
              prompt.wait(for: \.isEnabled, toEqual: true, timeout: 8) else {
            capture("ios-input-\(stage)-blocked")
            return XCTFail("The session input did not settle before editing.", file: file, line: line)
        }
        tapSheetTarget(prompt, in: app, "Message this session", file: file, line: line)
        let introduction = app.otherElements["UIContinuousPathIntroductionView"]
        if introduction.waitForExistence(timeout: 2) { introduction.buttons["Continue"].tap() }
        guard keyboard.waitForExistence(timeout: 8), prompt.isHittable, prompt.isEnabled else {
            capture("ios-input-\(stage)-focus")
            return XCTFail("The session input did not open the keyboard.", file: file, line: line)
        }
        let entered = typeOnce(text) { piece, expected in
            guard app.state == .runningForeground, keyboard.exists,
                  prompt.exists, prompt.isHittable, prompt.isEnabled else { return false }
            // A synthetic first edit can leave just the capital in the field
            // and dismiss the keyboard. Tap that key before typing the suffix.
            if expected.count == 1 {
                tapLetter(piece, on: keyboard)
            } else {
                prompt.typeText(piece)
            }
            let value = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: prompt)
            _ = XCTWaiter.wait(for: [value], timeout: 6)
            return prompt.value as? String == expected
        }
        guard entered, prompt.value as? String == text else {
            capture("ios-input-\(stage)-incomplete")
            return XCTFail("The message did not match the typed draft.", file: file, line: line)
        }
    }

    // spec[verify session.live.reply]
    // spec[verify session.live.phone]
    func testQueueThenCancelASharedSessionMessage() {
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "paired-input"
        launch("session-row-actions")
        func tap(_ id: String) {
            let target = button(id)
            XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 10), id)
            XCTAssertTrue(target.wait(for: \.isEnabled, toEqual: true, timeout: 6), id)
            assertTapTarget(target)
            target.tap()
        }
        tap("ios.input.scan.studio")
        let prompt = app.textFields["ios.input.text"]
        guard prompt.wait(for: \.isHittable, toEqual: true, timeout: 10) else {
            capture("ios-input-open-failed")
            return XCTFail("The approved session did not open an editable message field.")
        }
        XCTAssertFalse(button("ios.input.queue").isEnabled)
        XCTAssertFalse(app.buttons["ios.input.reply"].exists)
        typeMessage("Check the app", stage: "queue")
        XCTAssertTrue(button("ios.input.steer").wait(for: \.isEnabled, toEqual: true, timeout: 5))
        capture("ios-input-ready")
        tap("ios.input.queue")
        let queued = app.staticTexts["ios.input.receipt.queue.queued"]
        XCTAssertTrue(queued.waitForExistence(timeout: 8))
        XCTAssertEqual(queued.label, "Queued for the next turn.")
        XCTAssertFalse(app.buttons["ios.input.queue"].exists)
        XCTAssertEqual(button("ios.input.check.queue").label, "Check queue receipt")
        capture("ios-input-queued")

        // Correct this turn without replacing or cancelling the next prompt.
        typeMessage("Use the local mirror", stage: "correction")
        tap("ios.input.steer")
        let accepted = app.staticTexts["ios.input.receipt.steer.submitted"]
        XCTAssertTrue(accepted.waitForExistence(timeout: 8))
        XCTAssertEqual(accepted.label, "Steering submitted to the turn you chose.")
        XCTAssertTrue(queued.exists)
        XCTAssertTrue(button("ios.input.check.queue").isHittable)
        XCTAssertFalse(app.buttons["ios.input.check.steer"].exists)
        XCTAssertFalse(app.buttons["ios.input.edit"].exists)
        XCTAssertFalse(app.buttons["ios.input.queue"].exists)
        capture("ios-input-steered")
        tap("ios.input.cancel")
        XCTAssertTrue(app.staticTexts["ios.input.receipt.queue.cancelled"].waitForExistence(timeout: 8))
        XCTAssertTrue(accepted.exists)
        XCTAssertFalse(queued.exists)
        XCTAssertFalse(app.buttons["ios.input.check.queue"].exists)
        XCTAssertFalse(app.buttons["ios.input.cancel"].exists)
        XCTAssertFalse(button("ios.input.queue").isEnabled)
        capture("ios-input-cancelled")
        XCTAssertFalse(app.buttons["ios.input.edit"].exists)

        // spec[verify session.live.outcome] spec[verify session.live.steer]
        typeMessage("Check the tests", stage: "steer")
        tap("ios.input.steer")
        let declined = app.staticTexts["ios.input.receipt.steer.refused"]
        XCTAssertTrue(declined.waitForExistence(timeout: 8))
        XCTAssertEqual(declined.label, "Your Mac declined the steering message.")
        XCTAssertFalse(accepted.exists)
        let reply = button("ios.input.reply")
        XCTAssertFalse(reply.isEnabled)
        XCTAssertFalse(app.buttons["ios.input.steer"].exists)
        XCTAssertFalse(app.buttons["ios.input.queue"].exists)
        tap("ios.input.edit")
        XCTAssertTrue(reply.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        XCTAssertEqual(prompt.value as? String, "Check the tests")
        XCTAssertTrue(declined.exists)
        XCTAssertFalse(app.buttons["ios.input.edit"].exists)
        XCTAssertFalse(queued.exists)
        XCTAssertFalse(app.staticTexts["ios.input.receipt.queue.outcome_unknown"].exists)
        XCTAssertFalse(app.staticTexts["ios.input.receipt.steer.outcome_unknown"].exists)
        capture("ios-input-restored")
    }

    // Notification Center can publish a matching button offscreen, before
    // it has an activation point. Even a live hit query can then fail XCTest.
    private func notificationFrame(_ item: XCUIElement, on screen: CGRect, previous: inout CGRect?) -> CGRect? {
        let sample = try? item.snapshot()
        let frame = sample.flatMap { $0.isEnabled ? $0.frame : nil }
        return settledNotification(frame, on: screen, previous: &previous) { item.isHittable }
    }

    private func settledNotification(_ frame: CGRect?, on screen: CGRect, previous: inout CGRect?,
                                     hit: () -> Bool) -> CGRect? {
        guard let frame, !frame.isEmpty, !frame.isInfinite, screen.contains(frame) else {
            previous = nil
            return nil
        }
        defer { previous = frame }
        return previous == frame && hit() ? frame : nil
    }

    private func sessionNotification(in home: XCUIApplication) -> XCUIElement? {
        let title = "Session needs you"
        let label = NSPredicate(format: "label CONTAINS %@", title)
        func findCard() -> XCUIElement? {
            let button = home.buttons.matching(label).firstMatch
            _ = button.waitForExistence(timeout: 4)
            // An offscreen title can exist before history is visible. A card
            // can also expose a separate title instead of a button.
            let screen = home.frame
            for item in [button, home.staticTexts.matching(label).firstMatch,
                         home.cells.matching(label).firstMatch, home.otherElements.matching(label).firstMatch]
                where item.exists {
                let end = ProcessInfo.processInfo.systemUptime + 1.5
                var previous: CGRect?
                repeat {
                    if notificationFrame(item, on: screen, previous: &previous) != nil { return item }
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                } while ProcessInfo.processInfo.systemUptime < end
            }
            return nil
        }
        // SpringBoard can report an offscreen icon first. Its hit target has
        // no bearing on a system edge gesture. Wait for the Home transition,
        // then verify the result by locating the actual notification.
        for visit in 0..<2 {
            if visit > 0 { XCUIDevice.shared.press(.home) }
            _ = home.icons.firstMatch.waitForExistence(timeout: 6)
            let x: CGFloat = visit == 0 ? 0.22 : 0.13
            // A drag from the exact display boundary can leave Home visible.
            // Start the second visit just inside the left status bar.
            let y: CGFloat = visit == 0 ? 0 : 0.01
            let edge = home.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            let bottom = home.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.82))
            edge.press(forDuration: 0.1, thenDragTo: bottom)
            if let card = findCard() { return card }
            notificationCheckpoint("edge-\(visit)")
            let search = home.searchFields.firstMatch
            if search.exists && search.isHittable { continue }

            // Quiet notifications can be below the fold in history. Reveal
            // them before leaving the shade. Only the caller taps a card.
            let start = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
            let end = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            start.press(forDuration: 0.1, thenDragTo: end)
            if let card = findCard() { return card }
            notificationCheckpoint("history-\(visit)")
        }
        let matches = home.descendants(matching: .any).matching(label).count
        notificationCheckpoint("missing")
        XCTFail("Notification Center did not show \(title) in new notifications or history. Title matches=\(matches).")
        return nil
    }

    // spec[verify ui.design.site-and-app] spec[verify ui.focus.touch]
    func testTextStylesKeepIndependentChoicesWhenSettingsReopens() {
        launch("session-row-actions")
        button("vapor.compact.tab.settings").tap()
        func reveal(_ id: String) -> XCUIElement {
            let choice = button(id)
            let scroll = app.scrollViews.firstMatch
            XCTAssertTrue(scroll.waitForExistence(timeout: 5))
            // A role moves when the previous group folds. Reveal it in
            // either direction and keep the whole target out of the tabs.
            for _ in 0..<8 {
                let frame = scroll.frame
                if choice.isHittable && frame.insetBy(dx: -1, dy: 1).contains(choice.frame) { break }
                let above = choice.frame.midY < frame.midY
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: above ? 0.25 : 0.71))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: above ? 0.71 : 0.25))
                start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTAssertTrue(choice.wait(for: \.isHittable, toEqual: true, timeout: 6), id)
            assertTapTarget(choice)
            return choice
        }
        func choose(_ id: String) {
            let choice = reveal("vapor.type." + id)
            choice.tap()
            XCTAssertTrue(choice.wait(for: \.isSelected, toEqual: true, timeout: 5), id)
        }
        let settings = "ios.settings.typefaces"
        func closeStyles() {
            reveal(settings).tap()
            XCTAssertTrue(app.buttons["vapor.type.role.ui"].waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.buttons["vapor.type.role.code"].exists)
            XCTAssertTrue(app.buttons[settings].isHittable)
        }
        XCTAssertFalse(app.buttons["vapor.type.role.ui"].exists)
        reveal(settings).tap()
        XCTAssertTrue(app.buttons[settings].isHittable)
        XCTAssertTrue(app.buttons["ios.settings.macs"].exists)
        choose("ui.plexMono")
        reveal("vapor.type.role.reading").tap()
        XCTAssertTrue(app.buttons["vapor.type.ui.plexMono"].waitForNonExistence(timeout: 5))
        choose("reading.plexSerif")
        capture("ios-text-reading")
        closeStyles()
        let sessions = button("vapor.compact.tab.sessions")
        sessions.tap()
        XCTAssertTrue(sessions.wait(for: \.isSelected, toEqual: true, timeout: 6))
        button("vapor.compact.tab.settings").tap()
        reveal(settings).tap()
        XCTAssertTrue(reveal("vapor.type.ui.plexMono").isSelected)
        choose("ui.host")
        reveal("vapor.type.role.reading").tap()
        XCTAssertTrue(reveal("vapor.type.reading.plexSerif").isSelected)
        choose("reading.host")
        reveal("vapor.type.role.code").tap()
        XCTAssertTrue(reveal("vapor.type.code.host").isSelected)
        capture("ios-text-code")
        closeStyles()
        XCTAssertTrue(app.buttons["ios.settings.macs"].exists)
    }

    // spec[verify ui.settings.current] spec[verify ui.settings.confirm] spec[verify app.notes.transcribe]
    func testMicrophoneSettingsAndRecordingAgreeBeforeAndAfterRevocation() {
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "microphone-return"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = UUID().uuidString
        launch("session-row-actions")
        func tap(_ id: String) {
            let target = button(id)
            XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 8), id)
            tapSheetTarget(target, in: app, id)
        }
        let restore = "ios.preview.restoreMicrophone"
        let revoke = "ios.preview.disableMicrophone"
        tap("vapor.compact.tab.settings")
        let control = button(restore)
        for _ in 0..<3 where !control.isHittable { app.swipeUp(velocity: .slow) }
        let system = app.descendants(matching: .any)["ios.microphone.system"]
        XCTAssertTrue(system.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(system.value as? String, "Off")
        let settings = button("ios.microphone.settings")
        XCTAssertFalse(settings.isEnabled, "This fixture must not leave Vapor.")
        assertTapTarget(settings)
        capture("ios-microphone-off")
        tap(restore)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 6))
        XCTAssertEqual(system.value as? String, "Allowed")
        capture("ios-microphone-allowed")
        tap(revoke)
        XCTAssertTrue(settings.waitForExistence(timeout: 6))
        XCTAssertEqual(system.value as? String, "Off")

        tap("vapor.compact.tab.sessions")
        tap("New session")
        let warning = app.staticTexts["vapor.prompt.microphone.access"]
        XCTAssertTrue(warning.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(warning.label.contains("Settings"))
        XCTAssertFalse(button("vapor.prompt.microphone.settings").isEnabled)
        XCTAssertFalse(app.buttons["vapor.prompt.model.download"].exists)
        XCTAssertFalse(button("vapor.meeting.review").isEnabled)
        capture("ios-microphone-blocked")
        tap(restore)
        XCTAssertTrue(warning.waitForNonExistence(timeout: 6))
        XCTAssertFalse(button("vapor.meeting.review").isEnabled)
        tap("vapor.prompt.model.download")
        let record = button("vapor.prompt.record")
        XCTAssertTrue(record.wait(for: \.isHittable, toEqual: true, timeout: 6))
        assertTapTarget(record)
        XCTAssertTrue(record.isEnabled)
        tap("vapor.meeting.review")
        let start = button("vapor.meeting.start")
        XCTAssertTrue(start.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(start.isEnabled)
        capture("ios-microphone-ready")
        tap(revoke)
        XCTAssertTrue(warning.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(record.waitForNonExistence(timeout: 6))
        XCTAssertTrue(start.exists)
        XCTAssertFalse(start.isEnabled)
        XCTAssertFalse(app.buttons["vapor.meeting.stop"].exists)
        capture("ios-microphone-revoked")
    }

    // spec[verify ui.settings.current]
    // spec[verify ui.settings.confirm]
    func testReturningFromNotificationSettingsKeepsSystemAndRelaySeparate() {
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "notification-return"
        launch("session-row-actions")
        button("vapor.compact.tab.settings").tap()
        let disable = button("ios.preview.disableNotifications")
        for _ in 0..<3 where !disable.isHittable { app.swipeUp() }
        XCTAssertTrue(disable.isHittable)
        let system = app.descendants(matching: .any)["ios.notifications.system"]
        let relay = app.descendants(matching: .any)["ios.notifications.relay"]
        XCTAssertEqual(system.value as? String, "Allowed")
        XCTAssertEqual(relay.value as? String, "Registered")
        disable.tap()
        let restore = button("ios.preview.restoreNotifications")
        XCTAssertEqual(system.value as? String, "Off")
        XCTAssertEqual(relay.value as? String, "Registered")
        XCTAssertFalse(app.buttons["ios.notifications.register"].exists)
        let settings = button("ios.notifications.settings")
        assertTapTarget(settings)
        XCTAssertFalse(settings.isEnabled, "The preview cannot leave Vapor.")
        capture("ios-notifications-off")
        restore.tap()
        XCTAssertTrue(disable.waitForExistence(timeout: 5))
        XCTAssertEqual(system.value as? String, "Allowed")
        XCTAssertEqual(relay.value as? String, "Registered")
        XCTAssertFalse(settings.exists)
        assertTapTarget(button("ios.notifications.register"))
        capture("ios-notifications-restored")
    }

    // System UI snapshots and the screen recording are not PNG attachments.
    // Include SpringBoard in the failure images while Vapor is backgrounded.
    private func notificationCheckpoint(_ phase: String) {
        let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                  uniformTypeIdentifier: "public.png")
        image.name = "ios-alert-" + phase
        image.lifetime = .deleteOnSuccess
        add(image)
    }

    // SpringBoard can expose the whole provisional card or just its
    // title. The card midpoint can fall among the notification controls.
    private func notificationTitle(_ card: CGRect) -> CGPoint {
        CGPoint(x: card.midX, y: card.minY + min(card.height / 2, 28))
    }

    private func notificationOpenPoint(_ action: CGRect, card: CGRect, screen: CGRect) -> CGPoint? {
        let point = CGPoint(x: action.midX, y: notificationTitle(card).y)
        guard !action.isEmpty, !card.isEmpty, screen.contains(action),
              abs(action.midY - card.midY) <= max(action.height, card.height) / 2,
              action.contains(point) else { return nil }
        return CGPoint(x: point.x - screen.minX, y: point.y - screen.minY)
    }

    func testNotificationHitRequiresTwoVisibleFrames() {
        let screen = CGRect(x: 0, y: 0, width: 393, height: 852)
        let row = CGRect(x: 16, y: 696, width: 361, height: 90)
        var previous: CGRect?
        for sample in [nil, row, .zero, row, .infinite, row, row.offsetBy(dx: 0, dy: 80),
                       row.offsetBy(dx: 0, dy: 1), row] as [CGRect?] {
            XCTAssertNil(settledNotification(sample, on: screen, previous: &previous) {
                XCTFail("Live hit query before the card settled")
                return true
            })
        }
        XCTAssertNil(settledNotification(row, on: screen, previous: &previous) { false })
        XCTAssertEqual(settledNotification(row, on: screen, previous: &previous) { true }, row)
    }

    func testNotificationOpenTargetsOnlyTheVisibleSessionRow() {
        let screen = CGRect(x: 12, y: 20, width: 393, height: 852)
        let card = CGRect(x: 28, y: 551, width: 361, height: 172)
        let action = CGRect(x: 28, y: 551, width: 86, height: 172)
        let title = CGRect(x: 88, y: 569, width: 190, height: 20)
        let expected = CGPoint(x: 59, y: 559)
        XCTAssertEqual(notificationOpenPoint(action, card: card, screen: screen), expected)
        XCTAssertEqual(notificationOpenPoint(action, card: title, screen: screen), expected)
        let compact = CGRect(x: 28, y: 551, width: 361, height: 44)
        XCTAssertEqual(notificationOpenPoint(action, card: compact, screen: screen), CGPoint(x: 59, y: 553))
        let controls = CGRect(x: 28, y: 617, width: 86, height: 44)
        XCTAssertNil(notificationOpenPoint(controls, card: card, screen: screen))
        XCTAssertNil(notificationOpenPoint(action.offsetBy(dx: -20, dy: 0), card: card, screen: screen))
        XCTAssertNil(notificationOpenPoint(action.offsetBy(dx: 0, dy: -180), card: card, screen: screen))
        XCTAssertNil(notificationOpenPoint(.zero, card: card, screen: screen))
    }

    func testNotificationHomeRetriesOnlyAMissedPress() {
        func verify(_ results: [XCUIApplication.State], expected: Bool, presses: Int,
                    initial: XCUIApplication.State = .runningForeground,
                    beforeRetry: XCUIApplication.State = .runningForeground) {
            var attempts = 0
            let entered = pressHomeToBackground(state: { attempts == 0 ? initial : beforeRetry }) { action in
                XCTAssertEqual(action, .home)
                defer { attempts += 1 }
                return attempts < results.count ? results[attempts] : .unknown
            }
            XCTAssertEqual(entered, expected)
            XCTAssertEqual(attempts, presses)
        }
        verify([], expected: false, presses: 0, initial: .runningBackground)
        verify([.runningBackground], expected: true, presses: 1)
        verify([.runningBackgroundSuspended], expected: true, presses: 1)
        verify([.runningForeground], expected: true, presses: 1, beforeRetry: .runningBackgroundSuspended)
        verify([.runningForeground], expected: false, presses: 1, beforeRetry: .notRunning)
        verify([.runningForeground, .runningBackgroundSuspended], expected: true, presses: 2)
        verify([.runningForeground, .runningForeground], expected: false, presses: 2)
        verify([.notRunning, .runningBackground], expected: false, presses: 1)
        verify([.unknown, .runningBackground], expected: false, presses: 1)
    }

    // spec[verify notification.reach.interfaces-and-triggers]
    func testOpeningNotificationReturnsToAskingSession() throws {
        continueAfterFailure = false
        let launchID: String?
        if let data = try QuestionFrame.request("ios-alert-launch") {
            // Attach to the standalone fixture. A second launch would replace
            // its process while iOS is answering the permission request.
            let receipt = try JSONDecoder().decode([String: String].self, from: data)
            launchID = try XCTUnwrap(receipt["nonce"])
            guard app.state == .runningForeground || app.wait(for: .runningForeground, timeout: 8) else {
                return XCTFail("The notification preview did not reach the foreground.")
            }
        } else {
            launchID = nil
            launch("session-alert")
        }
        let row = app.buttons["vapor.sessions.row.studio:studio-review"]
        guard row.exists || row.waitForExistence(timeout: 8) else {
            notificationCheckpoint("initial")
            return XCTFail("The asking session did not appear before sending the notification.")
        }
        XCTAssertEqual(app.state, .runningForeground)
        let send = button("ios.preview.sessionAlert")
        if let launchID, send.value as? String != launchID {
            return XCTFail("The notification preview belongs to another launch.")
        }
        // On a fresh iOS 27 simulator the permission request alone can
        // outlast the entire delivery check. Start that check after Send.
        let accessStart = ProcessInfo.processInfo.systemUptime
        guard send.isEnabled || send.wait(for: \.isEnabled, toEqual: true, timeout: 20) else {
            notificationCheckpoint("access")
            let step = (try? send.snapshot().label) ?? "Missing notification control"
            return XCTFail("Vapor could not confirm notification access. Last step \(step).")
        }
        print("Waited \(ProcessInfo.processInfo.systemUptime - accessStart)s for notification access.")
        send.tap()
        guard send.wait(for: \.label, toEqual: "Session notification delivered", timeout: 8) else {
            notificationCheckpoint("delivery")
            let step = (try? send.snapshot().label) ?? "Missing notification control"
            return XCTFail("Notification Center did not confirm the session notification. Last step \(step).")
        }
        XCTAssertTrue(row.exists)
        XCTAssertEqual(app.state, .runningForeground)
        guard pressHomeToBackground(app) else {
            notificationCheckpoint("home")
            return XCTFail("Vapor did not enter the background. State \(app.state).")
        }
        let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        guard let alert = sessionNotification(in: home) else { return }
        // A provisional alert can include Keep and Turn Off in its frame.
        // Tap the title once it has settled on screen, above those controls.
        // SpringBoard accessibility reads can each take a second on a busy
        // simulator. Allow two full observations, still requiring a single tap.
        let screen = home.frame
        let settleBy = ProcessInfo.processInfo.systemUptime + 10
        var observations = 0
        var previous: CGRect?
        var lastTitle: CGPoint?
        var settled: (card: CGRect, offset: CGVector)?
        repeat {
            if let frame = notificationFrame(alert, on: screen, previous: &previous) {
                let title = notificationTitle(frame)
                if !frame.isEmpty, screen.contains(title) {
                    observations += 1
                    if let lastTitle, abs(title.x - lastTitle.x) < 1, abs(title.y - lastTitle.y) < 1 {
                        settled = (frame, CGVector(dx: 0.5, dy: (title.y - frame.minY) / frame.height))
                        break
                    }
                    lastTitle = title
                } else {
                    lastTitle = nil
                }
            } else {
                lastTitle = nil
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        } while ProcessInfo.processInfo.systemUptime < settleBy
        guard let settled else {
            notificationCheckpoint("moving")
            return XCTFail("The session notification did not settle on screen. Hittable observations: \(observations).")
        }
        notificationCheckpoint("title")
        alert.coordinate(withNormalizedOffset: settled.offset).tap()
        let open = home.buttons["Open"]
        // The title can open Vapor directly or slide out a system action.
        // Require two visible positions for that button too, then use it once.
        let actionDeadline = ProcessInfo.processInfo.systemUptime + 12
        var lastOpen: CGPoint?
        var openDuration: TimeInterval?
        while app.state != .runningForeground && ProcessInfo.processInfo.systemUptime < actionDeadline {
            // Check geometry twice before asking SpringBoard for a hit point.
            let point = open.exists ? notificationOpenPoint(open.frame, card: settled.card, screen: screen) : nil
            if let point, let lastOpen, abs(point.x - lastOpen.x) < 1, abs(point.y - lastOpen.y) < 1,
               app.state != .runningForeground, open.exists, open.isHittable {
                // Targeting the swipe button directly can make XCTest wait
                // for the notification itself to disappear as an interruption.
                // Tap Open once at the title height, relative to SpringBoard.
                let target = home.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: point.x, dy: point.y))
                guard app.state != .runningForeground else { break }
                let start = ProcessInfo.processInfo.systemUptime
                target.tap()
                openDuration = ProcessInfo.processInfo.systemUptime - start
                notificationCheckpoint("opened")
                break
            }
            lastOpen = point
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        // XCTest waits for SpringBoard to idle inside tap(), sometimes for
        // longer than the entire action search. Give the app its own deadline
        // after that call returns. Never activate Vapor or tap a second time.
        guard app.state == .runningForeground || app.wait(for: .runningForeground, timeout: 20) else {
            notificationCheckpoint("return-failed")
            let action = openDuration.map { "Open coordinate tap took \($0)s." } ?? "No settled Open action."
            return XCTFail("Vapor did not return. \(action) State \(app.state), title \(String(describing: lastTitle)), Open \(String(describing: lastOpen)).")
        }
        // The offline preview cannot refresh a question after entering the background.
        button("vapor.field.toggle")
        XCTAssertTrue(app.staticTexts["Review relay changes"].waitForExistence(timeout: 8),
                      "Opening the notification did not show the asking session.")
        XCTAssertTrue(app.staticTexts["Mac Studio"].waitForExistence(timeout: 8),
                      "The asking session did not show its host.")
    }
    #endif

    // spec[verify markdown.rich.shared]
    func testSessionQuestionPointsToTheOwningMac() {
        launch("session-detail")
        let question = app.descendants(matching: .any)["ios.activity.question"]
        let text = question.descendants(matching: .staticText).firstMatch
        XCTAssertTrue(text.wait(for: \.label, toEqual: "Should I test a reconnect after a timeout?", timeout: 8))
        XCTAssertEqual(app.staticTexts["ios.activity.heading"].label, "Question")
        XCTAssertTrue(app.staticTexts["ios.activity.guidance"].label.contains("Rex on Mac Studio"))
        XCTAssertFalse(app.buttons["Answer in Mission"].exists)
        XCTAssertFalse(app.buttons["Allow once"].exists)
    }

    // spec[verify approval-request.left-needs-you]
    func testPausedPermissionRemainsBrowsableWithoutAnAlert() {
        app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "paused"
        launch("session-row-actions")
        let row = button("vapor.sessions.row.studio:studio-build")
        XCTAssertTrue(app.staticTexts["UPDATES PAUSED"].waitForExistence(timeout: 8),
                      "The sessions list did not publish its paused state.")
        XCTAssertFalse(app.staticTexts["NEEDS YOU"].exists)
        XCTAssertEqual(button("vapor.compact.tab.sessions").value as? String, "0 active sessions")
        XCTAssertFalse(row.label.contains("file change."))
        row.tap()
        let heading = app.staticTexts["ios.activity.heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 8), "The paused session did not open.")
        XCTAssertEqual(heading.label, "Updates paused")
        XCTAssertFalse(app.staticTexts["ios.activity.guidance"].exists)
        XCTAssertFalse(app.buttons["Copy session info"].exists)
        XCTAssertFalse(app.buttons["vapor.session.draftBrief"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "file change.")).firstMatch.exists)
    }

    // spec[verify ui.button.effect] spec[verify field.panel.above-title]
    func testForumExpandsAboveTheSessionHeader() {
        launch("session-row-actions")
        button("vapor.sessions.row.studio:studio-review").tap()
        let back = button("Back")
        let field = button("vapor.field.toggle")
        assertTapTarget(back)
        assertTapTarget(field)
        let collapsed = field.frame.minY
        XCTAssertLessThanOrEqual(field.frame.maxY, back.frame.minY + 1)
        field.tap()
        XCTAssertTrue(field.wait(for: \.label, toEqual: "Collapse Forum", timeout: 5))
        XCTAssertGreaterThan(field.frame.minY, collapsed)
        XCTAssertLessThanOrEqual(field.frame.maxY, back.frame.minY + 1)
        field.tap()
        XCTAssertTrue(field.wait(for: \.label, toEqual: "Expand Forum", timeout: 5))
        XCTAssertEqual(field.frame.minY, collapsed, accuracy: 1)
        back.tap()
        button("vapor.sessions.row.studio:studio-review")
    }

    func testSlowSheetReadStillRequiresTwoConsecutiveHittableFrames() {
        let auto = CGRect(x: 38, y: 519, width: 318, height: 48)
        func check(_ frames: [CGRect?], slowRead: Int = 0, stable: Bool, line: UInt = #line) {
            var time: TimeInterval = 0
            var reads = 0
            let result = measureSheetTarget(now: { time }, pause: { time += 0.1 }) {
                defer { reads += 1 }
                if reads == slowRead { time += 6 }
                return reads < frames.count ? frames[reads] : nil
            }
            XCTAssertEqual(reads, frames.count, line: line)
            XCTAssertEqual(result.stable, stable, line: line)
        }
        check([auto, auto], stable: true)
        check([auto, auto.offsetBy(dx: 0.5, dy: 0)], stable: false)
        check([auto, nil], stable: false)
        check([auto, nil, auto, auto], slowRead: 2, stable: true)
        check([auto, nil, auto, nil], slowRead: 2, stable: false)
        check([.zero], stable: false)
        check([nil], stable: false)
    }

    func testDelayedCheckpointWakeRequiresTheExactHostReceipt() throws {
        enum Reply { case ready, pending, otherNonce, noReceipt, replacedReceipt, badPNG, failed, launched, staleLaunch }
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10, 42])
        func run(_ reply: Reply, at wakes: [Int], name: String = "ios-settings-retry", line: UInt = #line) throws -> Data {
            let fm = FileManager.default
            let device = UUID().uuidString
            let folder = fm.temporaryDirectory.appendingPathComponent(device)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: folder) }
            let start = ContinuousClock.now
            var clock = start
            var nonce: String?
            var reads = 0
            defer { XCTAssertEqual(reads, wakes.count, line: line) }
            return try QuestionFrame.capture(name, device: device, in: folder, now: { clock }) {
                guard reads < wakes.count else {
                    XCTFail("Wait continued past the last scheduled wake.", line: line)
                    throw QuestionFrame.Failure("Unexpected wait.")
                }
                clock = start + .seconds(wakes[reads])
                reads += 1
                let request = folder.appendingPathComponent("request")
                if nonce == nil {
                    let item = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: request))
                    XCTAssertEqual(item["name"], name, line: line)
                    XCTAssertEqual(item["device"], device, line: line)
                    nonce = reply == .otherNonce ? UUID().uuidString : item["nonce"]
                    let id = try XCTUnwrap(nonce)
                    if reply != .noReceipt { try fm.moveItem(at: request, to: folder.appendingPathComponent(id + ".accepted")) }
                }
                guard reads == wakes.count, reply != .pending else { return }
                let id = try XCTUnwrap(nonce)
                if reply == .failed { try Data().write(to: folder.appendingPathComponent("failed")) }
                if reply == .replacedReceipt { try Data().write(to: folder.appendingPathComponent(id + ".accepted")) }
                if reply == .launched || reply == .staleLaunch {
                    let accepted = try Data(contentsOf: folder.appendingPathComponent(id + ".accepted"))
                    try (reply == .launched ? accepted : Data()).write(to: folder.appendingPathComponent(id + ".activated"))
                    return
                }
                try (reply == .badPNG ? Data() : png).write(to: folder.appendingPathComponent(id + ".png"))
            }
        }
        // The host may have finished before XCTest gets another timeslice.
        XCTAssertEqual(try run(.ready, at: [64]), png)
        XCTAssertEqual(try run(.ready, at: [16, 51, 59]), png)
        XCTAssertEqual(try run(.ready, at: [20, 96, 104], name: "ios-access-retry"), png)
        XCTAssertEqual(try run(.ready, at: [1, 52, 87], name: "ios-connected-macs"), png)
        XCTAssertEqual(try run(.ready, at: [1, 97, 102], name: "ios-notes-auto"), png)
        let launch = try run(.launched, at: [1, 2], name: "ios-alert-launch")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: launch)["name"], "ios-alert-launch")
        XCTAssertThrowsError(try run(.staleLaunch, at: [1], name: "ios-alert-launch"))
        XCTAssertThrowsError(try run(.ready, at: [50], name: "ios-alert-launch"))
        // Reading the same receipt again cannot restart either timer.
        XCTAssertThrowsError(try run(.pending, at: [16, 110, 111], name: "ios-interval-background"))
        XCTAssertThrowsError(try run(.pending, at: [1, 97, 124, 125], name: "ios-notes-auto"))
        XCTAssertThrowsError(try run(.pending, at: [39, 124, 125]))
        XCTAssertThrowsError(try run(.pending, at: [50]))
        XCTAssertThrowsError(try run(.pending, at: [95], name: "ios-access-retry"))
        XCTAssertThrowsError(try run(.otherNonce, at: [49, 50]))
        XCTAssertThrowsError(try run(.noReceipt, at: [1]))
        XCTAssertThrowsError(try run(.replacedReceipt, at: [1, 6]))
        XCTAssertThrowsError(try run(.badPNG, at: [1]))
        XCTAssertThrowsError(try run(.failed, at: [64]))
    }

    // A cold URLSession can still be delivering the simulated first reply.
    // Only a visible check gets the remainder of the relay request budget.
    private func waitForAccessFailure(now: () -> TimeInterval, waitForFailure: (TimeInterval) -> Bool,
                                      checking: () -> Bool, unavailable: () -> Bool) -> Bool {
        let deadline = now() + 15
        if !waitForFailure(5), now() < deadline, checking() {
            let remaining = deadline - now()
            guard remaining > 0, waitForFailure(remaining) else { return false }
        }
        // The reply may have arrived during the check of the disabled button.
        return now() <= deadline && unavailable() && now() <= deadline
    }

    func testOnlyCheckingCanUseTheRemainingAccessBudget() {
        func verify(_ reply: TimeInterval, pending: Bool, inspection: TimeInterval = 0,
                    waits expected: [TimeInterval], result: Bool) {
            var elapsed: TimeInterval = 0
            var waits: [TimeInterval] = []
            let failed = waitForAccessFailure(now: { elapsed }, waitForFailure: { budget in
                waits.append(budget)
                elapsed = min(elapsed + budget, reply)
                return elapsed >= reply
            }, checking: {
                elapsed += inspection
                return pending && elapsed < reply
            }, unavailable: { elapsed >= reply })
            XCTAssertEqual(failed, result)
            XCTAssertEqual(waits, expected)
        }
        verify(1, pending: false, waits: [5], result: true)
        verify(6, pending: false, waits: [5], result: false)
        verify(6, pending: true, inspection: 2, waits: [5], result: true)
        verify(15, pending: true, inspection: 3, waits: [5, 7], result: true)
        verify(16, pending: true, inspection: 3, waits: [5, 7], result: false)
        verify(16, pending: true, inspection: 10, waits: [5], result: false)
        verify(16, pending: true, inspection: 11, waits: [5], result: false)
    }

    // spec[verify ui.empty.next-action]
    func testDesktopInstructionsWorkBeforeSignIn() {
        app.launchEnvironment["VAPOR_IOS_TEST_DESKTOP_HELP"] = "1"
        launch("onboarding")
        let setup = app.staticTexts["ios.onboarding.setup"]
        XCTAssertTrue(setup.waitForExistence(timeout: 12))
        XCTAssertTrue(setup.label.contains("Rex"))
        let apps = button("ios.onboarding.apps")
        XCTAssertTrue(apps.isHittable)
        checkDesktopInstructions()
        XCTAssertTrue(setup.exists)
        XCTAssertTrue(apps.isHittable)
        XCTAssertTrue(button("ios.onboarding.signIn").isEnabled)
        XCTAssertFalse(app.buttons["vapor.compact.tab.sessions"].exists)
    }

    private func checkDesktopInstructions() {
        // Open only the local steps. Do not open a browser or contact a server.
        let help = button("ios.desktop.help")
        XCTAssertEqual(help.label, "How to use Rex")
        assertTapTarget(help)
        help.tap()
        let guide = app.descendants(matching: .any)["ios.desktop.guide"]
        XCTAssertTrue(guide.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["Continue a Vapor session"].exists)
        assertTapTarget(guide)
        button("ios.desktop.done").tap()
        XCTAssertTrue(help.wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    // spec[verify ui.empty.next-action]
    func testAccessRetryThenSwitchMacAndChooseADifferentDestinationForTheDraft() {
        launch("access-retry")
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "Access recovery did not reach the foreground.")
        let sessions = button("vapor.compact.tab.sessions")
        let blocked = app.descendants(matching: .any)["ios.accessBanner"]
        let unavailable = app.descendants(matching: .any)["ios.access.unavailable"]
        // On a cold phone XCTest spent 50 seconds checking interruptions
        // between finding the first control and sending the touch. Reselect
        // the current tab first. It cannot consume a fixture access reply.
        guard sessions.isSelected, sessions.isEnabled, blocked.exists || blocked.waitForExistence(timeout: 8),
              !unavailable.exists else {
            return XCTFail("Expected Sessions with Cloud Relay blocked before the first touch.")
        }
        tapSheetTarget(sessions, in: app, "Sessions")
        let refresh = button("ios.access.refresh")
        guard app.state == .runningForeground, sessions.isSelected, blocked.exists,
              !unavailable.exists, refresh.isEnabled else {
            return XCTFail("Sessions did not keep the initial access check ready.")
        }
        tapSheetTarget(refresh, in: app, "Refresh Cloud Relay access")
        let failed = waitForAccessFailure(
            now: { ProcessInfo.processInfo.systemUptime },
            waitForFailure: { unavailable.waitForExistence(timeout: $0) },
            checking: {
                self.app.state == .runningForeground && sessions.isSelected && blocked.exists
                    && refresh.exists && !refresh.isEnabled
            },
            unavailable: { unavailable.exists }
        )
        guard failed, app.state == .runningForeground, sessions.isSelected, unavailable.exists, refresh.isEnabled else {
            capture("ios-access-refresh-failed")
            return XCTFail("The first Cloud Relay refresh did not show the unavailable access status.")
        }
        XCTAssertFalse(app.buttons["vapor.sessions.row.studio:studio-review"].exists)
        capture("ios-access-retry") { unavailable.exists }

        let settings = button("ios.access.settings")
        guard app.state == .runningForeground, sessions.isSelected, unavailable.exists, settings.isEnabled else {
            return XCTFail("Expected Open settings on the unavailable Cloud Relay card.")
        }
        guard pressConfirmedButton(settings, in: app, "Open settings", current: {
            sessions.isSelected && unavailable.exists
        }) else {
            capture("ios-access-settings-unavailable")
            return
        }
        let relayAccess = app.descendants(matching: .any)["ios.settings.relayAccess"]
        guard relayAccess.waitForExistence(timeout: 5) else {
            capture("ios-access-settings-failed")
            return XCTFail("Settings did not show Cloud Relay access.")
        }
        XCTAssertTrue(app.buttons["vapor.compact.tab.settings"].isSelected)
        XCTAssertFalse(sessions.isSelected)
        XCTAssertEqual(relayAccess.value as? String, "Unavailable")
        XCTAssertTrue(app.staticTexts["Vapor couldn't check Cloud Relay access. Check your connection and try again."].exists)
        capture("ios-settings-retry") { relayAccess.value as? String == "Unavailable" }
        button("ios.settings.refresh").tap()
        let approved = NSPredicate(format: "value == %@", "Available")
        let changed = expectation(for: approved, evaluatedWith: relayAccess)
        wait(for: [changed], timeout: 5)
        XCTAssertFalse(app.buttons["ios.settings.refresh"].exists)
        XCTAssertFalse(app.buttons["ios.settings.plan"].exists)
        capture("ios-harness-settings") {
            relayAccess.value as? String == "Available" && !self.app.buttons["ios.settings.refresh"].exists
        }

        checkDesktopInstructions()
        XCTAssertEqual(relayAccess.value as? String, "Available")

        let computers = button("ios.settings.macs")
        XCTAssertEqual(computers.label, "Computers")
        assertTapTarget(computers)
        computers.tap()
        XCTAssertTrue(app.staticTexts["Computers"].waitForExistence(timeout: 5))
        XCTAssertTrue(button("ios.host.studio").isSelected)
        let laptop = button("ios.host.laptop")
        XCTAssertTrue(laptop.label.contains("Linux PC"))
        XCTAssertTrue(laptop.label.contains("Offline"))
        XCTAssertFalse(laptop.isSelected)
        capture("ios-connected-macs") {
            self.app.buttons["ios.host.studio"].isSelected && laptop.label.contains("Offline")
        }
        laptop.tap()
        button("vapor.sessions.row.laptop:laptop-docs")
        XCTAssertFalse(app.buttons["vapor.sessions.row.studio:studio-review"].exists)
        XCTAssertTrue(button("Linux PC").isSelected)
        XCTAssertTrue(app.descendants(matching: .any)["Connection: Offline"].exists)
        capture("ios-switched-sessions") {
            self.app.buttons["Linux PC"].isSelected && self.app.descendants(matching: .any)["Connection: Offline"].exists
        }

        button("New session").tap()
        let send = button("ios.prompt.send")
        XCTAssertFalse(send.isEnabled)
        let chooser = button("ios.target.mac")
        if !chooser.isHittable { app.swipeUp() }
        // This saved prompt came from a version without draft destinations.
        assertTapTarget(chooser)
        XCTAssertEqual(chooser.label, "Computer")
        XCTAssertEqual(chooser.value as? String, "Choose a computer")
        chooser.tap()
        let offline = button("ios.target.host.laptop")
        assertTapTarget(offline)
        XCTAssertFalse(offline.isSelected)
        XCTAssertFalse(button("ios.target.host.studio").isSelected)
        offline.tap()
        let selected = expectation(for: NSPredicate(format: "value == %@", "Linux PC"), evaluatedWith: chooser)
        wait(for: [selected], timeout: 5)
        XCTAssertTrue(app.staticTexts["Choose an online computer before sending."].exists)
        XCTAssertFalse(send.isEnabled)
        chooser.tap()
        let studio = button("ios.target.host.studio")
        assertTapTarget(studio)
        XCTAssertTrue(button("ios.target.host.laptop").isSelected)
        capture("ios-session-mac-picker") {
            studio.isHittable && self.app.buttons["ios.target.host.laptop"].isSelected
        }
        studio.tap()
        XCTAssertTrue(send.isEnabled, "An approved, online Mac can receive the unchanged draft.")
        chooser.tap()
        button("ios.target.auto").tap()
        XCTAssertTrue(send.isEnabled)
        let model = button("vapor.dispatch.model")
        if !model.isHittable { app.swipeUp() }
        XCTAssertTrue(model.wait(for: \.isHittable, toEqual: true, timeout: 5), "Model selector is out of reach.")
        assertTapTarget(model)
        XCTAssertEqual(model.label, "Model")
        XCTAssertEqual(model.value as? String, "Auto")
        capture("ios-model-closed") { model.isHittable && model.value as? String == "Auto" }
        func modelButton(_ id: String) -> XCUIElement {
            XCTAssertEqual(app.state, .runningForeground, "Vapor left the foreground before showing \(id).")
            let control = button("vapor.model." + id)
            assertSheetTarget(control, "Model picker \(id)")
            return control
        }
        model.tap()
        _ = modelButton("done")
        let expand = modelButton("expand.frontier")
        let frontier = modelButton("frontier")
        XCTAssertLessThanOrEqual(frontier.frame.maxX, expand.frame.minX + 0.5)
        capture("ios-model-tiers") { frontier.isHittable && expand.isHittable }
        expand.tap()
        let back = modelButton("back")
        let fable = modelButton("fable")
        XCTAssertTrue(fable.isEnabled, "Expanding Frontier must expose a selectable model.")
        capture("ios-model-frontier") { back.isHittable && fable.isEnabled }
        back.tap()
        XCTAssertTrue(frontier.wait(for: \.isHittable, toEqual: true, timeout: 5), "Back did not restore the model tiers.")
        XCTAssertTrue(modelButton("auto").isSelected, "Browsing the models changed the draft's selection.")
        frontier.tap()
        XCTAssertTrue(frontier.waitForNonExistence(timeout: 5), "Selecting Frontier did not close the picker.")
        XCTAssertEqual(model.value as? String, "Frontier")
        XCTAssertFalse(send.isEnabled, "A model tier needs a specific Mac.")
        capture("ios-model-selected") {
            !frontier.exists && model.value as? String == "Frontier" && !send.isEnabled
        }
        chooser.tap()
        studio.tap()
        XCTAssertTrue(send.isEnabled)
        XCTAssertEqual(app.textViews["vapor.compose.prompt"].value as? String, "Review the reconnect test.")
        button("Cancel").tap()
        XCTAssertTrue(button("Linux PC").isSelected)
        button("New session").tap()
        XCTAssertTrue(button("ios.prompt.send").isEnabled, "Reopening keeps the chosen Mac, even under another filter.")
        XCTAssertEqual(app.textViews["vapor.compose.prompt"].value as? String, "Review the reconnect test.")
        button("Cancel").tap()
        button("Mac Studio").tap()
        button("vapor.sessions.row.studio:studio-review")
        XCTAssertFalse(app.buttons["vapor.sessions.row.laptop:laptop-docs"].exists)
    }

    func testAllMacsShowsBothOwnersAndOnlyOffersHoldOnTheOnlineMac() {
        launch("session-row-actions")
        button("vapor.compact.tab.pool").tap()
        button("All computers").tap()
        let harness = Data("codex:work".utf8).base64EncodedString()
        XCTAssertTrue(button("ios.harness.studio:%" + harness).isEnabled)
        XCTAssertTrue(app.staticTexts["Offline"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Reconnect this computer to make changes."].exists)
        XCTAssertTrue(app.staticTexts["Mac Studio"].exists)
        XCTAssertTrue(app.staticTexts["MacBook"].exists)
        XCTAssertFalse(app.buttons["ios.harness.laptop:%" + harness].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Pause routing")).count, 1)
        capture("ios-pool-owners")
    }

    func testSavedMacRemainsBrowsableWithoutAuthorizingTheDraft() {
        launch("saved-macs")
        let studio = button("ios.host.studio")
        XCTAssertFalse(studio.label.contains("Online"))
        capture("ios-saved-macs")
        studio.tap()
        button("vapor.sessions.row.studio:studio-review")
        XCTAssertFalse((button("Mac Studio").value as? String ?? "").contains("Online"))
        button("New session").tap()
        XCTAssertFalse(button("ios.prompt.send").isEnabled)
    }
}
