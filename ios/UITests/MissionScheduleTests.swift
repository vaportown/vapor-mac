// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class MissionScheduleTests: XCTestCase {
    func testSwitchAppsOnlyWhenHomeLeavesThePreviewInFront() {
        XCTAssertEqual(scheduleRetry(settings: .runningBackground), .openSimulatorSettings)
        XCTAssertEqual(scheduleRetry(settings: .runningBackgroundSuspended), .openSimulatorSettings)
        XCTAssertEqual(scheduleRetry(settings: .notRunning), .home)
        XCTAssertEqual(scheduleRetry(settings: .unknown), .home)
        XCTAssertNil(scheduleRetry(settings: .runningForeground))
        func verify(_ results: [XCUIApplication.State], recheck: XCUIApplication.State = .runningForeground,
                    actions expected: [BackgroundAction], entered: Bool) {
            var actions: [BackgroundAction] = []
            let result = pressHomeToBackground(state: { actions.isEmpty ? .runningForeground : recheck },
                                               retry: .openSimulatorSettings) { action in
                actions.append(action)
                return results.indices.contains(actions.count - 1) ? results[actions.count - 1] : .unknown
            }
            XCTAssertEqual(actions, expected)
            XCTAssertEqual(result, entered)
        }
        verify([.runningBackground], actions: [.home], entered: true)
        verify([.runningForeground], recheck: .runningBackgroundSuspended, actions: [.home], entered: true)
        verify([.runningForeground], recheck: .notRunning, actions: [.home], entered: false)
        verify([.unknown], actions: [.home], entered: false)
        verify([.runningForeground, .runningBackground], actions: [.home, .openSimulatorSettings], entered: true)
        verify([.runningForeground, .runningForeground], actions: [.home, .openSimulatorSettings], entered: false)
        verify([.runningForeground, .notRunning], actions: [.home, .openSimulatorSettings], entered: false)
    }

    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal] spec[verify mission.edit.metered+2]
    func testReviewOnePausedIntervalAndCheckALostReceiptWithoutSendingAgain() {
        continueAfterFailure = false
        addTeardownBlock { try QuestionFrame.endGroup(startingAt: "ios-interval-draft") }
        let app = XCUIApplication()
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "mission-schedule-review"
        app.launch()
        func attachScreen(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        func capture(_ name: String, showing: () -> Bool) {
            guard app.state == .runningForeground, showing() else {
                return XCTFail("The schedule changed before \(name).")
            }
            do {
                if let png = try QuestionFrame.request(name) {
                    let image = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                    image.name = name
                    image.lifetime = .keepAlways
                    add(image)
                } else {
                    attachScreen(name)
                }
            } catch {
                return XCTFail("Could not capture \(name). \(error)")
            }
            guard app.state == .runningForeground, showing() else {
                return XCTFail("The schedule changed during \(name).")
            }
        }
        func target(_ id: String, _ name: String) -> XCUIElement {
            let button = app.buttons[id]
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertTrue(button.isEnabled)
            assertSheetTarget(button, name)
            return button
        }
        let start = app.buttons["vapor.mission.schedule.edit"]
        // The first Mission card can move after a cold launch. Measure the
        // complete target, then let XCTest resolve the live button at touch time.
        func openSchedule() -> Bool {
            guard waitForToolbarButton(start, in: app, timeout: 12),
                  let frame = assertSheetTarget(start, "Edit schedule"),
                  app.state == .runningForeground, app.frame.contains(frame),
                  start.isEnabled, start.isHittable, start.frame == frame else {
                attachScreen("schedule-edit-unavailable")
                XCTFail("Edit schedule did not settle in the active Mission.")
                return false
            }
            start.press(forDuration: 0.15)
            return true
        }
        guard openSchedule() else { return }
        let draft = app.descendants(matching: .any)["vapor.schedule.draft"]
        guard draft.waitForExistence(timeout: 8) else {
            attachScreen("schedule-draft-missing")
            return XCTFail("One press on Edit schedule did not open the draft.")
        }
        XCTAssertEqual(draft.value as? String, "Check every two hours.")
        let current = app.staticTexts["vapor.schedule.current"]
        XCTAssertEqual(current.label, "Current interval · 1 hour")
        XCTAssertTrue(app.staticTexts["This Mission will stay paused."].exists)
        XCTAssertTrue(app.staticTexts["Not enough fuel for the next run. Changing the interval won’t add fuel."].exists)
        XCTAssertTrue(app.staticTexts["Up to 3 fuel · 60 sec"].exists)
        let scan = app.buttons["vapor.schedule.scan"]
        let notice = app.staticTexts["vapor.schedule.result"]
        let match = app.staticTexts["vapor.schedule.match"]
        let request = app.buttons["vapor.schedule.confirm"]
        func preview(_ code: String) {
            // A short tap after a slow screen capture can leave the draft
            // unchanged. Hold the settled control briefly, never rescan.
            tapSheetTarget(target("vapor.schedule.scan", "Scan Mac code"), in: app, "Scan Mac code", briefPress: true)
            let simulated = app.buttons["vapor.schedule.fixture"]
            guard simulated.wait(for: \.isHittable, toEqual: true, timeout: 10), simulated.isEnabled else {
                attachScreen("schedule-scanner-missing")
                return XCTFail("One press on Scan Mac code did not present the simulated scanner.")
            }
            tapSheetTarget(simulated, in: app, "Use simulated Mac code")
            XCTAssertTrue(request.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(request.isEnabled)
            XCTAssertEqual(match.label, "Match " + code)
        }
        func closedPreview() {
            XCTAssertTrue(scan.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertEqual(current.label, "Current interval · 1 hour")
            XCTAssertEqual(draft.value as? String, "Check every two hours.")
            XCTAssertFalse(match.exists)
            XCTAssertFalse(request.exists)
            XCTAssertFalse(app.buttons["vapor.schedule.check"].exists)
            XCTAssertEqual(notice.label, "The preview closed. Your draft is still here. Helper used 0.375 fuel.")
        }
        XCTAssertTrue(scan.isHittable)
        capture("ios-interval-draft") { scan.isHittable && draft.exists && !request.exists }
        preview("C64D210B")
        tapSheetTarget(target("vapor.schedule.close", "Close"), in: app, "Close")
        guard openSchedule() else { return }
        closedPreview()
        capture("ios-interval-return") { scan.isHittable && draft.exists && !match.exists }

        preview("B65F3B18")
        guard pressHomeToBackground(app, retry: .openSimulatorSettings) else {
            return XCTFail("Vapor did not enter the background. State \(app.state).")
        }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        closedPreview()
        capture("ios-interval-resume") { scan.isHittable && draft.exists && !match.exists }

        preview("78DCA974")
        XCTAssertEqual(app.staticTexts["vapor.schedule.before"].label, "Before · 1 hour")
        XCTAssertEqual(app.staticTexts["vapor.schedule.after"].label, "After · 2 hours")
        XCTAssertEqual(app.staticTexts["vapor.schedule.wake"].label, "Stays paused. Scheduled time stays 2030-01-01 00:00:00 UTC.")
        XCTAssertEqual(app.staticTexts["vapor.schedule.usage"].label, "Helper used 0.375 fuel.")
        assertTapTarget(app.buttons["vapor.schedule.discard"])
        XCTAssertFalse(draft.exists)
        capture("ios-interval-review") { request.isHittable && match.label == "Match 78DCA974" }
        tapSheetTarget(request, in: app, "Ask Mac to save")

        let check = target("vapor.schedule.check", "Check Mission")
        XCTAssertTrue(notice.label.hasPrefix("Couldn’t confirm the save."))
        XCTAssertTrue(notice.label.contains("0.375 fuel"))
        XCTAssertFalse(request.exists)
        XCTAssertFalse(scan.exists)
        capture("ios-interval-pending") {
            check.isHittable && !request.exists && notice.label.hasPrefix("Couldn’t confirm the save.")
        }
        tapSheetTarget(check, in: app, "Check Mission")
        // One slow accessibility snapshot can outlast the read itself.
        // Wait for the saved value without repeating Check Mission.
        let refreshed = waitForSheetValue(
            "Current interval · 2 hours", timeout: 35,
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
            read: { current.exists ? current.label : nil }
        )
        guard refreshed else {
            attachScreen("ios-mission-check-failed")
            return XCTFail("Check Mission did not show the saved two-hour interval.")
        }
        XCTAssertEqual(current.label, "Current interval · 2 hours")
        XCTAssertTrue(notice.label.hasPrefix("The Mission changed."))
        XCTAssertTrue(notice.label.contains("0.375 fuel"))
        XCTAssertTrue(app.staticTexts["This Mission will stay paused."].exists)
        XCTAssertEqual(draft.value as? String, "Check every two hours.")
        XCTAssertFalse(check.exists)
        XCTAssertFalse(request.exists)
        capture("ios-interval-checked") {
            !check.exists && !request.exists && current.label == "Current interval · 2 hours"
        }
        tapSheetTarget(target("vapor.schedule.close", "Close"), in: app, "Close")
        XCTAssertTrue(start.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertFalse(check.exists)
    }
}
