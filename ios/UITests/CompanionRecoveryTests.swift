// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class CompanionRecoveryTests: XCTestCase {
    private let app = XCUIApplication()

    private func launch(_ scenario: String) {
        continueAfterFailure = false
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = scenario
        app.launch()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @discardableResult
    private func button(_ id: String) -> XCUIElement {
        let item = app.buttons[id]
        XCTAssertTrue(item.exists || item.waitForExistence(timeout: 8), id)
        return item
    }

    #if DEBUG && targetEnvironment(simulator)
    private func sessionNotification(in home: XCUIApplication) -> XCUIElement? {
        let title = "Session needs you"
        let label = NSPredicate(format: "label CONTAINS %@", title)
        func keepOnFailure(_ step: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = "ios-notification-\(step)"
            image.lifetime = .deleteOnSuccess
            add(image)
        }
        func findCard() -> XCUIElement? {
            let button = home.buttons.matching(label).firstMatch
            _ = button.waitForExistence(timeout: 4)
            // An offscreen title can exist before history is visible. A card
            // can also expose a separate title instead of a button.
            for item in [button, home.staticTexts.matching(label).firstMatch,
                         home.cells.matching(label).firstMatch, home.otherElements.matching(label).firstMatch]
                where item.exists && item.wait(for: \.isHittable, toEqual: true, timeout: 1.5) {
                return item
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
            let edge = home.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0))
            let bottom = home.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.82))
            edge.press(forDuration: 0.1, thenDragTo: bottom)
            if let card = findCard() { return card }
            keepOnFailure("edge-\(visit)")
            let search = home.searchFields.firstMatch
            if search.exists && search.isHittable { continue }

            // Quiet notifications can be below the fold in history. Reveal
            // them before leaving the shade. Only the caller taps a card.
            let start = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
            let end = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            start.press(forDuration: 0.1, thenDragTo: end)
            if let card = findCard() { return card }
            keepOnFailure("history-\(visit)")
        }
        let matches = home.descendants(matching: .any).matching(label).count
        XCTFail("Notification Center did not show \(title) in new notifications or history. Title matches=\(matches).")
        return nil
    }

    // spec[verify notification.reach.interfaces-and-triggers]
    func testOpeningNotificationReturnsToAskingSession() {
        launch("session-alert")
        button("vapor.sessions.row.studio:studio-review")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended,
                      "Vapor did not enter the background.")
        let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        guard let alert = sessionNotification(in: home) else { return }
        // A provisional alert can include Keep and Turn Off in its frame.
        // Tap the title once it has settled on screen, above those controls.
        // SpringBoard accessibility reads can each take a second on a busy
        // simulator. Allow two full observations, still requiring a single tap.
        let screen = home.frame
        let settleBy = ProcessInfo.processInfo.systemUptime + 10
        var observations = 0
        var lastTitle: CGPoint?
        var titleOffset: CGVector?
        repeat {
            if alert.exists && alert.isHittable {
                let frame = alert.frame
                let title = CGPoint(x: frame.midX, y: frame.minY + min(frame.height / 2, 28))
                if !frame.isEmpty, screen.contains(title) {
                    observations += 1
                    if let lastTitle, abs(title.x - lastTitle.x) < 1, abs(title.y - lastTitle.y) < 1 {
                        titleOffset = CGVector(dx: 0.5, dy: (title.y - frame.minY) / frame.height)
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
        guard let titleOffset else {
            return XCTFail("The session notification did not settle on screen. Hittable observations: \(observations).")
        }
        alert.coordinate(withNormalizedOffset: titleOffset).tap()
        let open = home.buttons["Open"]
        // The system can return directly or reveal Open after the swipe settles.
        // Stop looking for the system action once Vapor has returned.
        let deadline = ProcessInfo.processInfo.systemUptime + 9
        var tappedOpen = false
        while app.state != .runningForeground && ProcessInfo.processInfo.systemUptime < deadline {
            if !tappedOpen && open.exists && open.isHittable && app.state != .runningForeground {
                open.tap()
                tappedOpen = true
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        XCTAssertEqual(app.state, .runningForeground,
                       tappedOpen ? "Vapor did not return after tapping Open." : "Neither Vapor nor a usable Open button appeared.")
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

    // spec[verify ui.empty.next-action]
    func testAccessRetryThenSwitchMacAndChooseADifferentDestinationForTheDraft() {
        launch("access-retry")
        button("ios.access.refresh").tap()
        XCTAssertTrue(app.descendants(matching: .any)["ios.access.unavailable"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["vapor.sessions.row.studio:studio-review"].exists)
        capture("ios-access-retry")

        button("ios.access.settings").tap()
        let plan = app.descendants(matching: .any)["ios.settings.planStatus"]
        XCTAssertTrue(plan.waitForExistence(timeout: 5))
        XCTAssertEqual(plan.value as? String, "Unavailable")
        XCTAssertTrue(app.staticTexts["Vapor couldn't check Cloud Relay access. Check your connection and try again."].exists)
        capture("ios-settings-retry")
        button("ios.settings.refresh").tap()
        let approved = NSPredicate(format: "value == %@", "Vapor Pro")
        let changed = expectation(for: approved, evaluatedWith: plan)
        wait(for: [changed], timeout: 5)
        XCTAssertFalse(app.buttons["ios.settings.refresh"].exists)
        capture("ios-harness-settings")

        button("ios.settings.macs").tap()
        XCTAssertTrue(button("ios.host.studio").isSelected)
        let laptop = button("ios.host.laptop")
        XCTAssertFalse(laptop.isSelected)
        capture("ios-connected-macs")
        laptop.tap()
        button("vapor.sessions.row.laptop:laptop-docs")
        XCTAssertFalse(app.buttons["vapor.sessions.row.studio:studio-review"].exists)
        XCTAssertTrue(button("MacBook").isSelected)
        XCTAssertTrue(app.descendants(matching: .any)["Connection: Offline"].exists)
        capture("ios-switched-sessions")

        button("New session").tap()
        let send = button("ios.prompt.send")
        XCTAssertFalse(send.isEnabled)
        let chooser = button("ios.target.mac")
        if !chooser.isHittable { app.swipeUp() }
        // This saved prompt came from a version without draft destinations.
        chooser.tap()
        let offline = button("ios.target.host.laptop")
        XCTAssertFalse(offline.isSelected)
        XCTAssertFalse(button("ios.target.host.studio").isSelected)
        offline.tap()
        XCTAssertFalse(send.isEnabled)
        chooser.tap()
        let studio = button("ios.target.host.studio")
        XCTAssertTrue(button("ios.target.host.laptop").isSelected)
        capture("ios-session-mac-picker")
        studio.tap()
        XCTAssertTrue(send.isEnabled, "An approved, online Mac can receive the unchanged draft.")
        chooser.tap()
        button("ios.target.auto").tap()
        XCTAssertTrue(send.isEnabled)
        let model = button("vapor.dispatch.model")
        if !model.isHittable { app.swipeUp() }
        model.tap()
        button("vapor.model.frontier").tap()
        XCTAssertFalse(send.isEnabled, "A model tier needs a specific Mac.")
        chooser.tap()
        studio.tap()
        XCTAssertTrue(send.isEnabled)
        XCTAssertEqual(app.textViews["vapor.compose.prompt"].value as? String, "Review the reconnect test.")
        button("Cancel").tap()
        XCTAssertTrue(button("MacBook").isSelected)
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
        button("All Macs").tap()
        let harness = Data("codex:work".utf8).base64EncodedString()
        XCTAssertTrue(button("ios.harness.studio:%" + harness).isEnabled)
        XCTAssertTrue(app.staticTexts["Offline"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Reconnect this Mac to make changes."].exists)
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
