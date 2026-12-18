// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PromptShareTests: XCTestCase {
    private func capture(_ name: String) {
        let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                  uniformTypeIdentifier: "public.png")
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    // XCTest can discover a ShareLink while the editor is still moving.
    // Wait for the same hittable frame twice, then send exactly one tap.
    private func settled(_ button: XCUIElement) -> Bool {
        measureSheetTarget(
            now: { ProcessInfo.processInfo.systemUptime },
            pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) },
            read: { button.exists && button.isEnabled && button.isHittable ? button.frame : nil }
        ).stable
    }

    private func tapSample(_ button: XCUIElement, in app: XCUIApplication,
                           file: StaticString = #filePath, line: UInt = #line) {
        guard settled(button) else {
            if app.state == .runningForeground { capture("failed-share-sample") }
            XCTFail("The sample share button did not settle.", file: file, line: line)
            return
        }
        button.tap()
    }

    // An idle application can still have no controls in its accessibility
    // tree after relaunch. Resolve the new window before the single tap.
    private func newSession(in app: XCUIApplication, after phase: String) -> XCUIElement {
        let button = app.buttons["New session"]
        if !button.wait(for: \.isHittable, toEqual: true, timeout: 12) || !settled(button) {
            if app.state == .runningForeground { capture("failed-share-" + phase) }
            XCTFail("New session was unavailable after \(phase).")
        }
        return button
    }

    private func compose() -> (XCUIApplication, String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        let id = UUID().uuidString
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = id
        app.launchEnvironment["VAPOR_IOS_SAMPLE_SHARE"] = "1"
        app.launch()
        let compose = newSession(in: app, after: "first-launch")
        XCTAssertFalse(app.buttons["Review shared item"].exists,
                       "The simulator had a pending share before this test started.")
        compose.tap()
        return (app, id)
    }

    // The system can expose a stationary shareCell before it accepts taps.
    // Count only consecutive observations of a unique, hittable target.
    // Tap through the window so the remote cell need not supply an activation point.
    private func activityPoint(_ elements: XCUIElementQuery, in container: XCUIElement,
                               window: XCUIElement, timeout: TimeInterval) -> XCUICoordinate? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var previous: CGRect?
        repeat {
            guard container.exists else { return nil }
            let screen = window.frame
            let visible = container.frame.intersection(screen)
            let candidates = elements.allElementsBoundByIndex.compactMap { element -> (XCUIElement, CGRect)? in
                let frame = element.frame
                guard !frame.isEmpty, visible.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
                return (element, frame)
            }
            let ready: CGRect?
            if candidates.count == 1, let (element, frame) = candidates.first, element.isHittable {
                ready = frame
            } else {
                ready = nil
            }
            if let frame = ready, let previous,
               abs(frame.midX - previous.midX) < 1, abs(frame.midY - previous.midY) < 1 {
                let offset = CGVector(dx: (frame.midX - screen.minX) / screen.width,
                                      dy: (frame.midY - screen.minY) / screen.height)
                return window.coordinate(withNormalizedOffset: offset)
            }
            previous = ready
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return nil
    }

    // The simulator can drop a selection while the remote activity row is mounting.
    // Spend one launch deadline. Only the unchanged row may be selected again.
    private func waitForExtension<Point>(
        directRow: Bool, timeout: TimeInterval, now: () -> TimeInterval,
        waitForSave: (TimeInterval) -> Bool, stillChoosing: () -> Bool,
        resolveRow: (TimeInterval) -> Point?, select: (Point) -> Void
    ) -> Bool {
        guard directRow else { return waitForSave(timeout) }
        let deadline = now() + timeout
        if waitForSave(min(10, timeout)) { return true }
        if deadline - now() > 2, stillChoosing() {
            // Reading the remote sheet twice can cost more than two seconds.
            // Keep at least half of the remaining time for the extension.
            let remaining = deadline - now()
            if remaining > 2, let point = resolveRow(min(6, remaining / 2)),
               stillChoosing(), now() < deadline {
                select(point)
            }
        }
        return waitForSave(max(0, deadline - now()))
    }

    // spec[verify files.compose.system-share]
    func testOnlyAnUnchangedActivityRowGetsOneMoreSelection() {
        func check(direct: Bool = true, opensOnWait: Int? = nil, visible: [Bool] = [true, true],
                   stable: Bool = true, delay: TimeInterval = 1, stalled: Bool = false,
                   expected: Int = 0, line: UInt = #line) {
            var time: TimeInterval = 0
            var selections = 0
            var waits = 0
            var states = visible.makeIterator()
            let found = waitForExtension(
                directRow: direct, timeout: 40, now: { time },
                waitForSave: { seconds in
                    time += seconds
                    waits += 1
                    return opensOnWait == waits
                },
                stillChoosing: { states.next() ?? false },
                resolveRow: { budget in
                    XCTAssertGreaterThan(budget, 0, line: line)
                    XCTAssertLessThanOrEqual(budget, 6, line: line)
                    if stalled { time = 40; return 1 }
                    time += min(delay, budget)
                    return stable && delay <= budget ? 1 : nil
                },
                select: { _ in selections += 1 }
            )
            XCTAssertEqual(found, opensOnWait != nil, line: line)
            XCTAssertEqual(selections, expected, line: line)
            XCTAssertEqual(time, opensOnWait == 1 ? 10 : 40, line: line)
        }
        check(expected: 1)
        check(opensOnWait: 2, expected: 1)
        check(direct: false)
        check(opensOnWait: 1)
        check(visible: [false])
        check(visible: [true, false])
        check(stable: false)
        // The system can take three seconds to report consecutive frames
        // of a stationary shareCell during a cold launch.
        check(opensOnWait: 2, delay: 3, expected: 1)
        check(visible: [true, false], delay: 3)
        check(delay: 7)
        check(stalled: true)
    }

    @discardableResult
    private func chooseVapor(in app: XCUIApplication, phase: String) -> XCUIElement {
        // The system sheet and the extension each start a separate process.
        // Allow a cold launch for either without repeating the share action.
        let launchTimeout: TimeInterval = 40
        let window = app.windows.firstMatch
        let choices = app.collectionViews["activityCollectionView"]
        XCTAssertTrue(choices.waitForExistence(timeout: launchTimeout), "\(phase) share sheet missing. \(app.debugDescription)")
        let vapor = choices.cells.matching(NSPredicate(format: "label == %@", "Vapor"))
        let route: String
        let original: CGPoint?
        if let point = activityPoint(vapor, in: choices, window: window, timeout: 6) {
            original = point.screenPoint
            route = "the activity row at \(point.screenPoint)"
            point.tap()
        } else {
            let more = choices.cells.matching(NSPredicate(format: "label == %@", "More"))
            _ = more.firstMatch.waitForExistence(timeout: 10)
            if let late = activityPoint(vapor, in: choices, window: window, timeout: 1) {
                original = late.screenPoint
                route = "the activity row at \(late.screenPoint) after More appeared"
                late.tap()
            } else {
                let expand = activityPoint(more, in: choices, window: window, timeout: 5)
                XCTAssertNotNil(expand, "\(phase) neither Vapor nor More appeared. \(app.debugDescription)")
                expand?.tap()
                // Ignore the original horizontal row while More is in front.
                let rows = app.staticTexts.matching(
                    NSPredicate(format: "identifier == %@ AND label == %@", "activityTitleLabel", "Vapor")
                )
                let row = activityPoint(rows, in: window, window: window, timeout: 10)
                XCTAssertNotNil(row, "\(phase) Vapor missing under More. \(app.debugDescription)")
                route = "More"
                original = nil
                row?.tap()
            }
        }
        let save = app.buttons["vapor.share.save"]
        let cancel = app.buttons["vapor.share.cancel"]
        let found = waitForExtension(
            directRow: original != nil, timeout: launchTimeout, now: { ProcessInfo.processInfo.systemUptime },
            waitForSave: { save.waitForExistence(timeout: $0) },
            stillChoosing: { choices.exists && !cancel.exists && !save.exists },
            resolveRow: { budget -> XCUICoordinate? in
                guard let original,
                      let point = activityPoint(vapor, in: choices, window: window, timeout: budget),
                      abs(point.screenPoint.x - original.x) < 1,
                      abs(point.screenPoint.y - original.y) < 1 else { return nil }
                return point
            },
            select: { point in
                print("\(phase) still on the original Vapor activity. Selecting it once more.")
                point.tap()
            }
        )
        if !found, app.state == .runningForeground { capture("failed-share-extension") }
        XCTAssertTrue(found, "\(phase) extension did not open from \(route). \(app.debugDescription)")
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 10),
                      "\(phase) extension did not load its selection. \(app.debugDescription)")
        return save
    }

    private enum ShareAction { case save, cancel }

    private func finishShare(_ action: ShareAction, in app: XCUIApplication, phase: String) {
        let save = app.buttons["vapor.share.save"]
        let cancel = app.buttons["vapor.share.cancel"]
        let button = action == .save ? save : cancel
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8),
                      "\(phase) action unavailable. \(app.debugDescription)")
        let prompt = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(prompt.wait(for: \.isHittable, toEqual: false, timeout: 8),
                      "\(phase) did not cover the editor. \(app.debugDescription)")
        tapSheetTarget(button, in: app, phase)
        // Save returns to the editor. Cancel can leave the system share sheet
        // open, ready to choose a different app. Both actions close the extension.
        if action == .save && !prompt.wait(for: \.isHittable, toEqual: true, timeout: 20) {
            capture("share-editor-blocked")
            XCTFail("\(phase) did not return to the editor. \(app.debugDescription)")
            return
        }
        if !button.waitForNonExistence(timeout: 20) || save.exists || cancel.exists {
            capture("share-extension-open")
            XCTFail("\(phase) extension did not close. \(app.debugDescription)")
        }
    }

    func testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce() {
        let (app, id) = compose()
        let prompt = app.textViews["vapor.compose.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        prompt.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        prompt.typeText("original writing")
        app.buttons["Hide keyboard"].tap()
        let share = app.buttons["vapor.fixture.share-link"]
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        tapSample(share, in: app)
        let save = chooseVapor(in: app, phase: "Save link")
        capture("ios-share-extension")
        assertTapTarget(save)
        XCTAssertGreaterThan(save.frame.midY, app.frame.midY, "Save \(save.frame), screen \(app.frame)")
        finishShare(.save, in: app, phase: "Save link")
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertEqual(prompt.value as? String, "original writing")
        app.terminate()
        app.launchEnvironment["VAPOR_IOS_SAMPLE_SHARE"] = "review"
        app.launch()
        newSession(in: app, after: "save-link").tap()
        let add = app.buttons["vapor.share.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), app.debugDescription)
        let disclosure = app.staticTexts["Record keeps the mic on when you switch apps or lock the screen."]
        XCTAssertTrue(disclosure.exists)
        let reviewHeight = disclosure.frame.height
        XCTAssertEqual(prompt.value as? String, "original writing")
        XCTAssertFalse(share.exists, "The receiving composer should not show the sample source.")
        capture("ios-share-review")
        // The period belongs to the address. Review the destination before adding it.
        let address = "https://example.test/" + id + "."
        let chip = app.links[address]
        XCTAssertTrue(chip.waitForExistence(timeout: 5), app.debugDescription)
        chip.tap()
        let dismiss = app.buttons["vapor.markdown.dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts[address].exists, app.debugDescription)
        XCTAssertEqual(prompt.value as? String, "original writing")
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        add.tap()
        XCTAssertTrue(add.waitForNonExistence(timeout: 8))
        let combined = "original writing\n\n" + address
        XCTAssertEqual(prompt.value as? String, combined)
        app.terminate()
        app.launch()
        newSession(in: app, after: "add-link").tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertEqual(prompt.value as? String, combined)
        XCTAssertFalse(add.exists)
        XCTAssertTrue(disclosure.exists)
        XCTAssertEqual(reviewHeight, disclosure.frame.height, accuracy: 0.5,
                       "Reviewing a link must leave room for the full recording disclosure.")
        capture("ios-share-restored")
    }

    // spec[verify files.compose.system-share]
    func testTextShareCanBeCancelledAndThenAddedUsingTheNormalSessionsEntry() {
        let (app, _) = compose()
        let share = app.buttons["vapor.fixture.share-text"]
        let review = app.buttons["Review shared item"]
        let add = app.buttons["vapor.share.add"]
        let prompt = app.textViews["vapor.compose.prompt"]
        let text = "A note from the share sheet."
        XCTAssertTrue(share.waitForExistence(timeout: 5), "The text share action was missing on the empty draft.")
        tapSample(share, in: app)
        chooseVapor(in: app, phase: "Cancel note")
        finishShare(.cancel, in: app, phase: "Cancel note")
        app.terminate()
        app.launch()
        let compose = newSession(in: app, after: "cancel-note")
        XCTAssertFalse(review.exists, "A cancelled share offered a review after relaunch.")
        compose.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 8), "The composer did not reopen after cancellation.")
        XCTAssertEqual(prompt.value as? String ?? "", "", "Cancel changed the empty draft.")
        XCTAssertTrue(share.waitForExistence(timeout: 5), "The text share action was missing after cancellation.")
        XCTAssertFalse(add.exists, "Cancel must leave the draft without a shared item to add.")
        tapSample(share, in: app)
        chooseVapor(in: app, phase: "Save note")
        finishShare(.save, in: app, phase: "Save note")
        // A pending selection survives cancellation of a different share.
        let link = app.buttons["vapor.fixture.share-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        tapSample(link, in: app)
        chooseVapor(in: app, phase: "Cancel link")
        finishShare(.cancel, in: app, phase: "Cancel link")
        app.terminate()
        app.launchEnvironment["VAPOR_IOS_SAMPLE_SHARE"] = "review"
        app.launch()
        XCTAssertTrue(review.waitForExistence(timeout: 8), "Saved selection missing. \(app.debugDescription)")
        review.tap()
        XCTAssertTrue(add.waitForExistence(timeout: 8), "Opening the saved note did not offer Add.")
        XCTAssertFalse(share.exists, "Review must show only the receiving composer.")
        XCTAssertTrue(app.staticTexts[text].exists, "Review did not show the saved note.")
        XCTAssertTrue(prompt.waitForExistence(timeout: 8), "The prompt was missing while reviewing the note.")
        XCTAssertEqual(prompt.value as? String ?? "", "")
        add.tap()
        XCTAssertTrue(add.waitForNonExistence(timeout: 8), "Add was present after adding the note to the draft.")
        XCTAssertEqual(prompt.value as? String, text)
        app.terminate()
        app.launch()
        _ = newSession(in: app, after: "add-note")
        XCTAssertFalse(review.exists, "The cancelled link appeared after accepting the note.")
    }
}
