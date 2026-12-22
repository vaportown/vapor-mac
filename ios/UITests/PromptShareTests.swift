// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
final class PromptShareTests: XCTestCase {
    // The remote activity service can stall both accessibility and XCUIScreen.
    // Emit the phase before querying either so the original failure survives.
    private func diagnoseShare(_ failure: String, in app: XCUIApplication) {
        FileHandle.standardError.write(Data((failure + "\n").utf8))
        // The activity sheet follows the entire composer in the hierarchy.
        // Keep both ends of one snapshot if the screenshot service is stuck.
        let hierarchy = app.debugDescription
        let excerpt = hierarchy.count <= 16384 ? hierarchy
            : String(hierarchy.prefix(8192)) + "\n…\n" + String(hierarchy.suffix(8192))
        FileHandle.standardError.write(Data((excerpt + "\n").utf8))
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                  uniformTypeIdentifier: "public.png")
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    // An idle application can still have no controls in its accessibility
    // tree after relaunch. Resolve the new window before the single tap.
    private func newSession(in app: XCUIApplication, after phase: String) -> XCUIElement {
        let button = app.buttons["New session"]
        if !waitForToolbarButton(button, in: app, timeout: 12) {
            let failure = "New session was unavailable after \(phase)."
            diagnoseShare(failure, in: app)
            if app.state == .runningForeground { capture("failed-share-" + phase) }
            XCTFail(failure)
        }
        return button
    }

    // XCTest can stall between checking a window coordinate and sending
    // the gesture after relaunch. Keep the toolbar button as the target.
    private func openComposer(in app: XCUIApplication, after phase: String, noReview: String? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
        let button = newSession(in: app, after: phase)
        if let noReview {
            XCTAssertFalse(app.buttons["Review shared item"].exists, noReview, file: file, line: line)
        }
        XCTAssertEqual(app.state, .runningForeground, file: file, line: line)
        guard pressConfirmedButton(button, in: app, "New session", duration: 0.25, current: {
            !app.textViews["vapor.compose.prompt"].exists
        }, file: file, line: line) else { return }
    }

    private func compose() -> (XCUIApplication, String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        let id = UUID().uuidString
        app.launchEnvironment["VAPOR_IOS_PREVIEW_SCENARIO"] = "session-row-actions"
        app.launchEnvironment["VAPOR_IOS_DRAFT_TEST_ID"] = id
        app.launchEnvironment["VAPOR_IOS_SAMPLE_SHARE"] = "1"
        app.launch()
        openComposer(in: app, after: "first-launch",
                     noReview: "The simulator had a pending share before this test started.")
        return (app, id)
    }

    private typealias ActivityReading = (window: CGRect, ready: CGRect?)

    // A cold main-window read can take 72 seconds after keyboard dismissal.
    // Only a complete first source frame may earn one confirmation outside
    // the ordinary deadline. The smaller remote row budgets do not change.
    private func settledActivity(
        timeout: TimeInterval, source: Bool, now: () -> TimeInterval,
        pause: () -> Void, read: () -> ActivityReading?
    ) -> (CGRect, CGRect)? {
        let start = now()
        let deadline = start + timeout
        let limit = start + 90
        var previous: ActivityReading?
        var confirming = false
        repeat {
            guard let sample = read() else { return nil }
            let (window, ready) = sample
            let observed = now()
            guard !source || observed <= limit else { return nil }
            if let frame = ready, let previous, let prior = previous.ready,
               window == previous.window, abs(frame.midX - prior.midX) < 1, abs(frame.midY - prior.midY) < 1,
               !source || frame.size == prior.size {
                return (window, frame)
            }
            guard !confirming else { return nil }
            let first = previous == nil
            confirming = source && first && ready != nil && observed >= deadline && observed < limit
            guard observed < deadline || confirming else { return nil }
            previous = sample
            pause()
        } while now() < (confirming ? limit : deadline)
        return nil
    }

    // The system can expose a stationary shareCell before it accepts taps.
    // Count only consecutive observations of a unique, hittable target.
    // Tap through the window so the remote cell need not supply an activation point.
    private func activityPoint(_ elements: XCUIElementQuery, in container: XCUIElement,
                               window: XCUIElement, timeout: TimeInterval, minimumSide: CGFloat? = nil) -> XCUICoordinate? {
        let result = settledActivity(
            timeout: timeout, source: minimumSide != nil,
            now: { ProcessInfo.processInfo.systemUptime }, pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
        ) {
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
                if let minimumSide {
                    ready = visible.contains(frame) && min(frame.width, frame.height) + 1e-9 >= minimumSide
                        && element.isEnabled ? frame : nil
                } else {
                    ready = frame
                }
            } else {
                ready = nil
            }
            return (screen, ready)
        }
        guard let (screen, frame) = result else { return nil }
        let offset = CGVector(dx: (frame.midX - screen.minX) / screen.width,
                              dy: (frame.midY - screen.minY) / screen.height)
        return window.coordinate(withNormalizedOffset: offset)
    }

    // A cold activity service can leave the remote container blank past
    // 40 seconds. Spend the remaining time only on that same sheet.
    // An empty activityCollectionView can stay on screen for another
    // 35 seconds. Share the old More lookup budget with the row itself.
    private func waitForActivityChoices(
        now: () -> TimeInterval, waitForChoices: (TimeInterval) -> Bool, sameRemoteSheet: () -> Bool
    ) -> Bool {
        let deadline = now() + 100
        if waitForChoices(40) { return now() <= deadline }
        guard now() < deadline, sameRemoteSheet() else { return false }
        let remaining = deadline - now()
        guard remaining > 0, waitForChoices(remaining), now() <= deadline else { return false }
        return sameRemoteSheet() && now() <= deadline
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

    // The remote sheet can still list Vapor under a blank extension.
    // Reuse only the unspent sheet time and never select the row again.
    private func waitForColdShare(
        until deadline: TimeInterval, now: () -> TimeInterval,
        sameSheet: () -> Bool, waitForSave: (TimeInterval) -> Bool
    ) -> Bool {
        guard now() < deadline, sameSheet() else { return false }
        let remaining = deadline - now()
        return remaining > 0 && waitForSave(remaining) && now() <= deadline
    }

    // spec[verify files.compose.system-share]
    func testOnlyAnUnchangedActivityRowGetsOneMoreSelection() {
        func choices(on attempt: Int?, sheet: [Bool] = [true, true], read: TimeInterval = 0,
                     budgets: [TimeInterval], expected: Bool = false, line: UInt = #line) {
            var time: TimeInterval = 0
            var waits: [TimeInterval] = []
            var states = sheet.makeIterator()
            let found = waitForActivityChoices(
                now: { time },
                waitForChoices: { seconds in
                    waits.append(seconds)
                    let ready = waits.count == attempt
                    time += ready ? min(5, seconds) : seconds
                    return ready
                },
                sameRemoteSheet: { time += read; return states.next() ?? false }
            )
            XCTAssertEqual(found, expected, line: line)
            XCTAssertEqual(waits, budgets, line: line)
        }
        choices(on: 1, sheet: [], budgets: [40], expected: true)
        choices(on: 2, read: 3, budgets: [40, 57], expected: true)
        choices(on: nil, budgets: [40, 60])
        choices(on: 2, sheet: [false], budgets: [40])
        choices(on: 2, sheet: [true, false], budgets: [40, 60])
        choices(on: 2, read: 60, budgets: [40])
        choices(on: 2, read: 30, budgets: [40, 30])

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
        checkColdShare()
        checkShareTiming()
    }

    private func checkColdShare() {
        func cold(_ elapsed: TimeInterval, same: Bool = true, read: TimeInterval = 1,
                  opensAfter: TimeInterval = 21, budget: TimeInterval? = nil, line: UInt = #line) -> Bool {
            var time = elapsed
            var waits: [TimeInterval] = []
            let found = waitForColdShare(until: 140, now: { time }, sameSheet: {
                time += read
                return same
            }, waitForSave: { remaining in
                waits.append(remaining)
                time += opensAfter
                return true
            })
            XCTAssertEqual(waits, budget.map { [$0] } ?? [], line: line)
            return found
        }
        // The sheet used nine seconds. The extension was still blank
        // after both row observations and the ordinary forty seconds.
        XCTAssertTrue(cold(49, budget: 90))
        XCTAssertTrue(cold(118, budget: 21))
        XCTAssertFalse(cold(119, budget: 20))
        XCTAssertFalse(cold(49, same: false))
        XCTAssertFalse(cold(138, read: 3))
        XCTAssertFalse(cold(140))
    }

    private enum Sample: String {
        case link = "vapor.fixture.share-link"
        case text = "vapor.fixture.share-text"
    }

    // Resolve each source in the current composer. The system sheet and
    // extension each get one cold launch without replaying the share.
    @discardableResult
    private func chooseVapor(_ sample: Sample, in app: XCUIApplication, phase: String) -> XCUIElement {
        let launchTimeout: TimeInterval = 40
        let window = app.windows.firstMatch
        let choices = app.collectionViews["activityCollectionView"]
        let destinations = choices.cells.matching(NSPredicate(format: "label IN %@", ["Vapor", "More"]))
        let remote = window.otherElements["ShareSheet.RemoteContainerView"]
        let save = app.buttons["vapor.share.save"]
        let cancel = app.buttons["vapor.share.cancel"]
        let source = app.buttons.matching(identifier: sample.rawValue)
        guard app.state == .runningForeground,
              // Two stable readings are required. One reading took five seconds on a hosted simulator.
              let sourcePoint = activityPoint(source, in: window, window: window, timeout: 15, minimumSide: 44),
              app.state == .runningForeground, !choices.exists, !remote.exists, !save.exists, !cancel.exists else {
            let failure = "\(phase) sample was unavailable or covered."
            diagnoseShare(failure, in: app)
            if app.state == .runningForeground { capture("failed-share-source-" + phase) }
            XCTFail(failure)
            return save
        }
        let bounds = window.frame
        sourcePoint.tap()
        let deadline = ProcessInfo.processInfo.systemUptime + 100 + launchTimeout
        let loaded = waitForActivityChoices(
            now: { ProcessInfo.processInfo.systemUptime },
            waitForChoices: { destinations.firstMatch.waitForExistence(timeout: $0) },
            sameRemoteSheet: {
                app.state == .runningForeground && window.exists && window.frame == bounds
                    && remote.exists && !app.alerts.firstMatch.exists && !save.exists && !cancel.exists
            }
        )
        guard loaded, app.state == .runningForeground, choices.exists else {
            let reason = remote.exists ? "system share sheet opened without Vapor or More" : "system share sheet missing"
            let failure = "\(phase) \(reason)."
            diagnoseShare(failure, in: app)
            if app.state == .runningForeground { capture("failed-share-sheet-" + phase) }
            XCTFail(failure)
            return save
        }
        let vapor = choices.cells.matching(NSPredicate(format: "label == %@", "Vapor"))
        let route: String
        let original: CGPoint?
        if let point = activityPoint(vapor, in: choices, window: window, timeout: 6) {
            original = point.screenPoint
            route = "the activity row at \(point.screenPoint)"
            point.tap()
        } else {
            let more = choices.cells.matching(NSPredicate(format: "label == %@", "More"))
            if let late = activityPoint(vapor, in: choices, window: window, timeout: 1) {
                original = late.screenPoint
                route = "the activity row at \(late.screenPoint) on the second lookup"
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
        ) || waitForColdShare(
            until: deadline, now: { ProcessInfo.processInfo.systemUptime },
            sameSheet: {
                app.state == .runningForeground && window.exists && window.frame == bounds &&
                    !app.alerts.firstMatch.exists && (remote.exists || save.exists)
            },
            waitForSave: { save.waitForExistence(timeout: $0) }
        )
        guard found else {
            let failure = "\(phase) extension did not open from \(route)."
            diagnoseShare(failure, in: app)
            if app.state == .runningForeground { capture("failed-share-extension") }
            XCTFail(failure)
            return save
        }
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 10),
                      "\(phase) extension did not load its selection. \(app.debugDescription)")
        return save
    }

    private func checkShareTiming() {
        let screen = CGRect(x: 0, y: 0, width: 393, height: 852)
        let rect = CGRect(x: 24, y: 302, width: 159, height: 48)
        func reads(_ delay: TimeInterval, second: TimeInterval = 1, source: Bool = true,
                   valid: Bool = true, moved: Bool = false) -> (Bool, Int) {
            var time: TimeInterval = 0, count = 0
            let result = settledActivity(timeout: 15, source: source, now: { time }, pause: { time += 0.1 }) {
                count += 1
                time += count == 1 ? delay : second
                let frame = moved && count == 2 ? rect.offsetBy(dx: 4, dy: 0) : rect
                return (screen, valid ? frame : nil)
            }
            return (result != nil, count)
        }
        XCTAssertTrue(reads(0).0)
        XCTAssertTrue(reads(72).0)
        XCTAssertEqual(reads(72, source: false).1, 1)
        XCTAssertEqual(reads(72, valid: false).1, 1)
        XCTAssertFalse(reads(72, moved: true).0)
        XCTAssertFalse(reads(72, second: 19).0)
        XCTAssertEqual(reads(90).1, 1)

        func verify(_ after: [TimeInterval], staged: Bool = false, read: TimeInterval = 0,
                    action: ShareAction = .save, gone: Bool = true, editor: TimeInterval = 1,
                    delay: TimeInterval = 0, immediate: Bool? = nil, probe: TimeInterval = 0,
                    budgets: [TimeInterval], result: ShareReturn, line: UInt = #line) {
            var time: TimeInterval = 0
            var samples = after.makeIterator(), waits: [TimeInterval] = []
            var probes = 0
            func observe(_ duration: TimeInterval, _ budget: TimeInterval) -> Bool {
                time += duration
                waits.append(budget)
                return duration <= budget
            }
            let actual = waitForShareReturn(
                action, now: { time },
                waitForDismissal: { seconds in
                    guard observe(samples.next() ?? 100, seconds) else { return false }
                    time += delay
                    return true
                },
                staged: { time += read; return staged }, bothGone: { gone },
                editorReady: { probes += 1; time += probe; return immediate == true },
                waitForEditor: { seconds in observe(editor, seconds) }
            )
            XCTAssertEqual(actual, result, line: line)
            XCTAssertEqual(waits, budgets, line: line)
            XCTAssertEqual(probes, immediate == nil ? 0 : 1, line: line)
        }
        verify([5], budgets: [40, 35], result: .ready)
        verify([41], budgets: [40], result: .extensionOpen)
        verify([41, 20], staged: true, read: 2, budgets: [40, 57, 37], result: .ready)
        verify([41, 58], staged: true, budgets: [40, 59, 1], result: .ready)
        verify([41, 58], staged: true, editor: 2, budgets: [40, 59, 1], result: .editorBlocked)
        verify([41, 60], staged: true, budgets: [40, 59], result: .extensionOpen)
        verify([41], staged: true, read: 59, budgets: [40], result: .extensionOpen)
        verify([5], gone: false, budgets: [40], result: .extensionOpen)
        verify([21], staged: true, action: .cancel, budgets: [20], result: .extensionOpen)
        verify([2], action: .cancel, budgets: [20], result: .ready)

        // The last accessibility read started in budget and returned success
        // five seconds late. Only an editor that is already live can pass.
        verify([41, 58], staged: true, delay: 6, immediate: true, budgets: [40, 59], result: .ready)
        verify([41, 58], staged: true, delay: 6, immediate: false, budgets: [40, 59], result: .editorBlocked)
        verify([41, 58], staged: true, delay: 6, immediate: true, probe: 4, budgets: [40, 59], result: .editorBlocked)
        verify([41, 58], staged: true, gone: false, delay: 6, budgets: [40, 59], result: .extensionOpen)
        verify([41, 58], staged: true, delay: 10, budgets: [40, 59], result: .extensionOpen)
        verify([101], staged: true, budgets: [40], result: .extensionOpen)
        verify([39], delay: 4, budgets: [40], result: .extensionOpen)
        verify([19], action: .cancel, delay: 4, budgets: [20], result: .extensionOpen)
    }

    private enum ShareAction { case save, cancel }
    private enum ShareReturn { case ready, extensionOpen, editorBlocked }

    // The initial 40 seconds cover both the extension and the editor. Save
    // disables only after staging succeeds when the preview is still visible.
    // Allow the remote service to finish that same handoff without another tap.
    private func waitForShareReturn(
        _ action: ShareAction, now: () -> TimeInterval, waitForDismissal: (TimeInterval) -> Bool,
        staged: () -> Bool, bothGone: () -> Bool, editorReady: () -> Bool, waitForEditor: (TimeInterval) -> Bool
    ) -> ShareReturn {
        let start = now()
        let timeout: TimeInterval = action == .save ? 40 : 20
        let limit = start + 100
        let deadline: TimeInterval
        if waitForDismissal(timeout) {
            deadline = start + timeout
        } else {
            guard action == .save, now() < limit, staged() else { return .extensionOpen }
            let remaining = limit - now()
            guard remaining > 0, waitForDismissal(remaining) else { return .extensionOpen }
            deadline = limit
        }
        // XCTest can return a positive final observation after its timeout.
        // Only a staged Save can use the editor's eight seconds to confirm
        // that result. Never start another wait after the dismissal limit.
        let cutoff = deadline == limit ? limit + 8 : deadline
        guard now() <= cutoff else { return .extensionOpen }
        guard bothGone() else { return .extensionOpen }
        let observed = now()
        guard observed <= cutoff else { return .extensionOpen }
        // Cancel can leave the system share sheet open to choose another app.
        guard action == .save else { return .ready }
        if deadline == limit, observed >= limit {
            guard editorReady(), now() <= cutoff else { return .editorBlocked }
            return .ready
        }
        let remaining = deadline - observed
        guard remaining > 0, waitForEditor(remaining), now() <= deadline else { return .editorBlocked }
        return .ready
    }

    private enum SelectionState { case ready, staged }

    // A different sheet can appear in the same place. Check the selection and
    // both controls in a single snapshot before acting or extending the wait.
    private func shareSelection(_ excerpt: String, in app: XCUIApplication, state: SelectionState) -> Bool {
        guard app.state == .runningForeground, let snapshot = try? app.snapshot() else { return false }
        var pending = snapshot.children
        var matches = 0, saved = 0, cancel = 0
        while let element = pending.popLast() {
            pending.append(contentsOf: element.children)
            if element.elementType == .alert { return false }
            if element.elementType == .staticText, element.label == excerpt { matches += 1 }
            if element.elementType == .button, element.identifier == "vapor.share.save" {
                guard element.isEnabled == (state == .ready) else { return false }
                saved += 1
            }
            if element.elementType == .button, element.identifier == "vapor.share.cancel" {
                guard element.isEnabled else { return false }
                cancel += 1
            }
        }
        let accepted = matches == 1 && saved == 1 && cancel == 1 && app.state == .runningForeground
        if accepted && state == .staged { print("The extension staged the selection. Waiting for the system to dismiss it.") }
        return accepted
    }

    private func finishShare(_ action: ShareAction, in app: XCUIApplication, phase: String, excerpt: String) -> Bool {
        let save = app.buttons["vapor.share.save"]
        let cancel = app.buttons["vapor.share.cancel"]
        let button = action == .save ? save : cancel
        let prompt = app.textViews["vapor.compose.prompt"]
        guard button.wait(for: \.isHittable, toEqual: true, timeout: 8),
              prompt.wait(for: \.isHittable, toEqual: false, timeout: 8) else {
            let failure = "\(phase) needs a visible action covering the editor."
            diagnoseShare(failure, in: app)
            XCTFail(failure)
            return false
        }
        guard pressConfirmedButton(button, in: app, phase, current: {
            shareSelection(excerpt, in: app, state: .ready)
        }) else { return false }
        let result = waitForShareReturn(
            action, now: { ProcessInfo.processInfo.systemUptime },
            waitForDismissal: { button.waitForNonExistence(timeout: $0) },
            staged: { shareSelection(excerpt, in: app, state: .staged) },
            bothGone: { !save.exists && !cancel.exists },
            editorReady: { app.state == .runningForeground && prompt.exists && prompt.isHittable },
            waitForEditor: { prompt.wait(for: \.isHittable, toEqual: true, timeout: $0) }
        )
        guard result != .ready else { return true }
        let failure = result == .extensionOpen ? "\(phase) extension did not close." : "\(phase) did not return to the editor."
        diagnoseShare(failure, in: app)
        // The last successful checkpoint and hierarchy identify the blocked
        // screen even when the remote screenshot service is also unresponsive.
        XCTFail(failure)
        return false
    }

    func testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce() {
        let (app, id) = compose()
        let prompt = app.textViews["vapor.compose.prompt"]
        guard prompt.waitForExistence(timeout: 10) else {
            capture("failed-share-first-editor")
            return XCTFail("The first New session press did not open the prompt for Share.")
        }
        prompt.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"]
        if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
        prompt.typeText("original writing")
        app.buttons["Hide keyboard"].tap()
        let save = chooseVapor(.link, in: app, phase: "Save link")
        capture("ios-share-extension")
        assertTapTarget(save)
        XCTAssertGreaterThan(save.frame.midY, app.frame.midY, "Save \(save.frame), screen \(app.frame)")
        let address = "https://example.test/" + id + "."
        guard finishShare(.save, in: app, phase: "Save link", excerpt: address) else { return }
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertEqual(prompt.value as? String, "original writing")
        app.terminate()
        app.launchEnvironment["VAPOR_IOS_SAMPLE_SHARE"] = "review"
        app.launch()
        openComposer(in: app, after: "save-link")
        let add = app.buttons["vapor.share.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), app.debugDescription)
        let disclosure = app.staticTexts["Record keeps the mic on when you switch apps or lock the screen."]
        XCTAssertTrue(disclosure.exists)
        let reviewHeight = disclosure.frame.height
        XCTAssertEqual(prompt.value as? String, "original writing")
        XCTAssertFalse(app.buttons[Sample.link.rawValue].exists, "The receiving composer should not show the sample source.")
        capture("ios-share-review")
        // The period belongs to the address. Review the destination before adding it.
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
        openComposer(in: app, after: "add-link")
        guard prompt.waitForExistence(timeout: 8) else {
            let failure = "New session did not reopen the prompt after adding the shared link."
            diagnoseShare(failure, in: app)
            if app.state == .runningForeground { capture("failed-share-add-link-editor") }
            return XCTFail(failure)
        }
        XCTAssertEqual(prompt.value as? String, combined)
        XCTAssertFalse(add.exists)
        XCTAssertTrue(disclosure.exists)
        XCTAssertEqual(reviewHeight, disclosure.frame.height, accuracy: 0.5,
                       "Reviewing a link must leave room for the full recording disclosure.")
        capture("ios-share-restored")
    }

    // spec[verify files.compose.system-share]
    func testTextShareCanBeCancelledAndThenAddedUsingTheNormalSessionsEntry() {
        let (app, id) = compose()
        let review = app.buttons["Review shared item"]
        let add = app.buttons["vapor.share.add"]
        let prompt = app.textViews["vapor.compose.prompt"]
        let text = "A note from the share sheet."
        let address = "https://example.test/" + id + "."
        chooseVapor(.text, in: app, phase: "Cancel note")
        guard finishShare(.cancel, in: app, phase: "Cancel note", excerpt: text) else { return }
        app.terminate()
        app.launch()
        openComposer(in: app, after: "cancel-note",
                     noReview: "A cancelled share offered a review after relaunch.")
        XCTAssertTrue(prompt.waitForExistence(timeout: 8), "The composer did not reopen after cancellation.")
        XCTAssertEqual(prompt.value as? String ?? "", "", "Cancel changed the empty draft.")
        XCTAssertFalse(add.exists, "Cancel must leave the draft without a shared item to add.")
        chooseVapor(.text, in: app, phase: "Save note")
        guard finishShare(.save, in: app, phase: "Save note", excerpt: text) else { return }
        // A pending selection survives cancellation of a different share.
        chooseVapor(.link, in: app, phase: "Cancel link")
        guard finishShare(.cancel, in: app, phase: "Cancel link", excerpt: address) else { return }
        app.terminate()
        app.launchEnvironment["VAPOR_IOS_SAMPLE_SHARE"] = "review"
        app.launch()
        XCTAssertTrue(review.waitForExistence(timeout: 8), "Saved selection missing. \(app.debugDescription)")
        review.tap()
        XCTAssertTrue(add.waitForExistence(timeout: 8), "Opening the saved note did not offer Add.")
        XCTAssertFalse(app.buttons[Sample.text.rawValue].exists, "Review must show only the receiving composer.")
        XCTAssertTrue(app.staticTexts[text].exists, "Review did not show the saved note.")
        XCTAssertTrue(prompt.waitForExistence(timeout: 8), "The prompt was missing while reviewing the note.")
        XCTAssertEqual(prompt.value as? String ?? "", "")
        add.tap()
        XCTAssertTrue(add.waitForNonExistence(timeout: 8), "Add was present after adding the note to the draft.")
        XCTAssertEqual(prompt.value as? String, text)
        capture("ios-share-note")
        app.terminate()
        app.launch()
        _ = newSession(in: app, after: "add-note")
        XCTAssertFalse(review.exists, "The cancelled link appeared after accepting the note.")
    }
}
