// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest

@MainActor
func assertTapTarget(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    assertTapSize(element.frame.size, element.identifier, file: file, line: line)
}

/// Keep each destination named and reachable at large text sizes and after rotation.
// spec[verify ui.focus.touch] spec[verify ui.focus.navigation]
@MainActor
func assertCompactTabs(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
    let bounds = app.windows.firstMatch.frame.insetBy(dx: -0.5, dy: -0.5)
    var frames = [CGRect]()
    for (key, name) in [("sessions", "Sessions"), ("pool", "Logins"), ("forum", "Forum"), ("settings", "Settings")] {
        let button = app.buttons["vapor.compact.tab." + key]
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 5), name, file: file, line: line)
        XCTAssertEqual(button.label, name, file: file, line: line)
        let frame = button.frame
        assertTapSize(frame.size, name, file: file, line: line)
        XCTAssertTrue(bounds.contains(frame), name, file: file, line: line)
        XCTAssertFalse(frames.contains { $0.intersection(frame).width > 0.5 }, name, file: file, line: line)
        frames.append(frame)
    }
}

/// XCTest subtracts screen coordinates. A 44-point side can read as 43.99999999999997.
@MainActor
private func assertTapSize(_ size: CGSize, _ name: @autoclosure () -> String, file: StaticString, line: UInt) {
    let shortest = min(size.width, size.height)
    XCTAssertGreaterThanOrEqual(shortest + 1e-9, 44, "\(name()) measured \(size)", file: file, line: line)
}

// On a cold launch XCTest can fail the test inside a live hit query when
// the toolbar still has no activation point. Read its geometry first.
@MainActor
func waitForToolbarButton(_ button: XCUIElement, in app: XCUIApplication, timeout: TimeInterval) -> Bool {
    let now = { ProcessInfo.processInfo.systemUptime }
    var poll = SheetTransitionPoll(deadline: now() + timeout)
    repeat {
        if app.state == .runningForeground, let snapshot = try? button.snapshot(), snapshot.isEnabled {
            let frame = snapshot.frame
            if !frame.isEmpty, !frame.isInfinite, min(frame.width, frame.height) + 1e-9 >= 44,
               app.frame.contains(frame), button.isHittable { return true }
        }
        guard let delay = poll.nextDelay(at: now()) else { break }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: delay))
    } while now() < poll.deadline
    return false
}

// A sheet can already be hittable while its controls are moving.
// Measure the screen target at rest, including the compact sheet's scale.
@MainActor
@discardableResult
func assertSheetTarget(_ button: XCUIElement, _ name: String,
                       file: StaticString = #filePath, line: UInt = #line) -> CGRect? {
    let result = measureSheetTarget(
        now: { ProcessInfo.processInfo.systemUptime },
        pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) },
        read: { button.exists && button.isHittable ? button.frame : nil }
    )
    guard result.stable, let frame = result.frame else {
        XCTFail("\(name) did not settle as a hittable sheet control. Last frame \(String(describing: result.frame)).",
                file: file, line: line)
        return nil
    }
    assertTapSize(frame.size, name, file: file, line: line)
    return frame
}

// A remote sheet or a scroll view can replace an accessibility element between
// discovery and activation. Tap its settled, visible center once through the window.
@MainActor
func tapSheetTarget(_ button: XCUIElement, in app: XCUIApplication, _ name: String, titleBand: Bool = false,
                    briefPress: Bool = false,
                    file: StaticString = #filePath, line: UInt = #line) {
    let window = app.windows.firstMatch
    guard let frame = assertSheetTarget(button, name, file: file, line: line) else { return }
    let bounds = window.frame
    // The middle of a two-part session row can fall in the gap above the
    // activity card. Aim at its title while requiring the entire row.
    let target = titleBand ? frame.divided(atDistance: 44, from: .minYEdge).slice : frame
    guard !bounds.isEmpty, !titleBand || bounds.contains(frame),
          bounds.contains(CGPoint(x: target.midX, y: target.midY)) else {
        XCTFail("\(name) target outside the test window.", file: file, line: line)
        return
    }
    let offset = CGVector(dx: (target.midX - bounds.minX) / bounds.width,
                          dy: (target.midY - bounds.minY) / bounds.height)
    let point = window.coordinate(withNormalizedOffset: offset)
    if briefPress { point.press(forDuration: 0.15) } else { point.tap() }
}

// spec[verify ui.focus.touch]
/// A single-line field can expose only its text as the accessibility frame.
/// Tap within the painted field, below the text, then leave it without saving.
@MainActor
func checkFormFocus(_ field: XCUIElement, text: String, in app: XCUIApplication,
                    file: StaticString = #filePath, line: UInt = #line) {
    let hide = app.buttons["vapor.form.hide-keyboard"]
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6), file: file, line: line)
    XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 8), file: file, line: line)
    XCTAssertEqual(field.value as? String, text, file: file, line: line)
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: 17)).tap()
    let intro = app.otherElements["UIContinuousPathIntroductionView"]
    if intro.waitForExistence(timeout: 2) { intro.buttons["Continue"].tap() }
    XCTAssertTrue(keyboard.waitForExistence(timeout: 8), file: file, line: line)
    XCTAssertTrue(hide.wait(for: \.isHittable, toEqual: true, timeout: 8), file: file, line: line)
    XCTAssertLessThanOrEqual(hide.frame.maxY, keyboard.frame.minY + 1, file: file, line: line)
    tapSheetTarget(hide, in: app, "Hide keyboard", file: file, line: line)
    XCTAssertTrue(keyboard.waitForNonExistence(timeout: 8), file: file, line: line)
    XCTAssertFalse(hide.exists, file: file, line: line)
    XCTAssertEqual(field.value as? String, text, file: file, line: line)
}

// After a screenshot the simulator has accepted a Window press while
// the named control stayed unchanged. Keep the element through activation.
@MainActor
func pressConfirmedButton(_ control: XCUIElement, in app: XCUIApplication, _ name: String,
                          duration: TimeInterval = 0.15, current: () -> Bool,
                          file: StaticString = #filePath, line: UInt = #line) -> Bool {
    pressSheetCenter(control, in: app, name, duration: duration, current: current, file: file, line: line) {
        guard let row = try? control.snapshot(), row.elementType == .button, row.isEnabled else { return nil }
        let frame = row.frame
        guard !frame.isEmpty, !frame.isInfinite, min(frame.width, frame.height) + 1e-9 >= 44,
              app.frame.contains(frame), control.isHittable else { return nil }
        return frame
    }
}

// VaporToggleStyle draws one full-row button but exposes a switch to VoiceOver.
// Avoid a live hit query on the separate accessibility representation.
@MainActor
func pressSheetSwitchOn(_ control: XCUIElement, in app: XCUIApplication, _ name: String,
                        file: StaticString = #filePath, line: UInt = #line) -> Bool {
    // A cold simulator reported a completed 150 ms press but left the
    // switch off. Hold the same center for a quarter second, once.
    pressSheetCenter(control, in: app, name, duration: 0.25, current: { true }, file: file, line: line) {
        guard let row = try? control.snapshot(), row.elementType == .switch,
              row.isEnabled, row.value as? String == "0" else { return nil }
        return row.frame
    }
}

@MainActor
private func pressSheetCenter(_ control: XCUIElement, in app: XCUIApplication, _ name: String,
                              duration: TimeInterval, current: () -> Bool, file: StaticString,
                              line: UInt, read: () -> CGRect?) -> Bool {
    let window = app.windows.firstMatch
    func readyFrame() -> CGRect? {
        guard app.state == .runningForeground else { return nil }
        return read()
    }
    let result = measureSheetTarget(
        now: { ProcessInfo.processInfo.systemUptime },
        pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) },
        read: readyFrame
    )
    guard result.stable, let frame = result.frame, current(),
          let point = sheetControlCenter(frame, in: window.frame, confirming: readyFrame()) else {
        XCTFail("\(name) needs a stable, enabled, visible 44-point control. Last frame \(String(describing: result.frame)).",
                file: file, line: line)
        return false
    }
    control.coordinate(withNormalizedOffset: point).press(forDuration: duration)
    return true
}

func sheetControlCenter(_ frame: CGRect, in bounds: CGRect, confirming current: CGRect?) -> CGVector? {
    guard current == frame, !frame.isEmpty, !frame.isInfinite, !bounds.isEmpty, !bounds.isInfinite,
          bounds.contains(frame), min(frame.width, frame.height) + 1e-9 >= 44 else { return nil }
    return CGVector(dx: 0.5, dy: 0.5)
}

// Every frame or value query can copy the simulator's accessibility tree.
// Check quick transitions promptly, then allow up to a second between reads.
struct SheetTransitionPoll {
    let deadline: TimeInterval
    private var interval: TimeInterval = 0.1

    init(deadline: TimeInterval) { self.deadline = deadline }

    mutating func nextDelay(at time: TimeInterval) -> TimeInterval? {
        guard time < deadline else { return nil }
        defer { interval = min(1, interval * 2) }
        return min(interval, deadline - time)
    }
}

// On a cold launch the main button can become hittable while the rest of
// the row is still settling. Require two complete reads in the same window.
struct SettledSessionRow: Equatable {
    let window: CGRect
    let row: CGRect
    private let actions: CGRect

    // Use the middle of the 44-point title band even on a tall activity card.
    var titleOffset: CGVector { CGVector(dx: 0.5, dy: 22 / row.height) }

    typealias Sample = (window: CGRect, row: CGRect, actions: CGRect)

    // One window snapshot keeps both button frames and enabled states on
    // the same layout. Each separate property read can cost a second on CI.
    // Hittability is a live XCTest query and is checked separately.
    @MainActor
    static func sample(in window: XCUIElement, rowID: String, actionsID: String) -> Sample? {
        guard let snapshot = try? window.snapshot(), snapshot.elementType == .window else { return nil }
        var pending = snapshot.children
        var frames: [String: CGRect] = [:]
        while let element = pending.popLast() {
            pending.append(contentsOf: element.children)
            guard element.elementType == .button else { continue }
            let id = element.identifier
            guard id == rowID || id == actionsID else { continue }
            guard element.isEnabled, frames[id] == nil else { return nil }
            frames[id] = element.frame
        }
        guard let row = frames[rowID], let actions = frames[actionsID] else { return nil }
        return (snapshot.frame, row, actions)
    }

    private init?(_ sample: Sample) {
        let (window, row, actions) = sample
        guard !window.isEmpty, !window.isInfinite, window.contains(row), window.contains(actions),
              min(row.width, row.height, actions.width, actions.height) + 1e-9 >= 44,
              abs(row.minY - actions.minY) < 0.5, abs(row.maxX - actions.minX) < 0.5 else { return nil }
        self.window = window
        self.row = row
        self.actions = actions
    }

    static func measure(now: () -> TimeInterval, pause: (TimeInterval) -> Void, read: () -> Sample?) -> Self? {
        var poll = SheetTransitionPoll(deadline: now() + 60)
        var first = true
        var previous: Self?
        repeat {
            let current = read().flatMap(Self.init)
            let observed = now()
            guard observed < poll.deadline else {
                // The first cold window snapshot took 81s. Only a complete
                // first sample can earn one confirmation by 90s from start.
                let limit = poll.deadline + 30
                guard first, let current, observed < limit else { return nil }
                pause(min(0.1, limit - observed))
                guard now() < limit else { return nil }
                let confirmed = read().flatMap(Self.init)
                return confirmed == current && now() < limit ? current : nil
            }
            first = false
            if let current, current == previous { return current }
            previous = current
            guard let delay = poll.nextDelay(at: now()) else { return nil }
            pause(delay)
        } while now() < poll.deadline
        return nil
    }
}

// A single snapshot can take longer than the deadline. Inspect it before
// deciding whether to request another. Never repeat the touch.
func waitForSheetValue(_ expected: String, timeout: TimeInterval = 12,
                       now: () -> TimeInterval, pause: (TimeInterval) -> Void,
                       read: () -> String?) -> Bool {
    var poll = SheetTransitionPoll(deadline: now() + timeout)
    repeat {
        if read() == expected { return true }
        guard let delay = poll.nextDelay(at: now()) else { return false }
        pause(delay)
    } while now() < poll.deadline
    return false
}

// XCTest can finish a tap on a visible key without entering anything.
// Press the settled key once. The caller checks the resulting edit.
@MainActor
private func settledKey(_ name: String, on keyboard: XCUIElement) -> (XCUIElement, CGRect)? {
    let key = keyboard.keys[name]
    let target = measureSheetTarget(
        now: { ProcessInfo.processInfo.systemUptime },
        pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) },
        read: {
            guard let snapshot = try? key.snapshot(), snapshot.isEnabled,
                  !snapshot.frame.isEmpty, !snapshot.frame.isInfinite, key.isHittable else { return nil }
            return snapshot.frame
        }
    )
    guard target.stable, let frame = target.frame else {
        XCTFail("Expected the \(name) key to settle on the visible keyboard.")
        return nil
    }
    return (key, frame)
}

@MainActor
func tapLetter(_ letter: String, on keyboard: XCUIElement) {
    guard let (key, _) = settledKey(letter, on: keyboard) else { return }
    key.press(forDuration: 0.2)
}

// A tap on Delete or a letter can complete without changing the text.
// Press its center relative to the keyboard after confirming the key stayed put.
@MainActor
func pressKeyboardKey(_ name: String, on keyboard: XCUIElement, in app: XCUIApplication) {
    guard let (key, frame) = settledKey(name, on: keyboard) else { return }
    guard app.state == .runningForeground, app.frame.contains(frame),
          let snapshot = try? key.snapshot(), snapshot.isEnabled, key.isHittable,
          let center = keyboardKeyCenter(frame, in: keyboard.frame, confirming: snapshot.frame) else {
        return XCTFail("The \(name) key moved or became unavailable.")
    }
    keyboard.coordinate(withNormalizedOffset: center).press(forDuration: 0.2)
}

func keyboardKeyCenter(_ frame: CGRect, in keyboard: CGRect, confirming current: CGRect) -> CGVector? {
    guard current == frame, !frame.isEmpty, !frame.isInfinite, !keyboard.isEmpty,
          !keyboard.isInfinite, keyboard.contains(frame) else { return nil }
    return CGVector(dx: (frame.midX - keyboard.minX) / keyboard.width,
                    dy: (frame.midY - keyboard.minY) / keyboard.height)
}

// The tab editor can publish the last key while XCTest captures the failure
// image. Only a previously confirmed, unchanged prefix permits one fresh read.
func confirmLateTabLetter(_ expected: String, previous: String?, observed: String?, used: inout Bool,
                          editing: () -> Bool, capture: () -> Void, read: () -> String?) -> Bool {
    guard !used, let previous, !previous.isEmpty, observed == previous,
          expected.dropLast() == previous, editing() else { return false }
    used = true
    capture()
    return editing() && read() == expected
}

// Never retry a key, append a missing suffix or refocus after an interruption.
@MainActor
func enterPromptKeys(_ text: String, type: (String) -> Void, received: (String) -> Bool) -> Bool {
    var prefix = ""
    for key in text {
        prefix.append(key)
        type(String(key))
        guard received(prefix) else { return false }
    }
    return true
}

@MainActor
func waitForPromptValue(_ expected: String, in prompt: XCUIElement) -> Bool {
    waitForSheetValue(expected, timeout: 5,
                      now: { ProcessInfo.processInfo.systemUptime },
                      pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) },
                      read: { prompt.value as? String })
}

// A slow simulator can finish the first touch while saving the setup
// image. Check the switch once more in that case. Never tap it again.
func confirmSheetSwitchOn(now: () -> TimeInterval, pause: (TimeInterval) -> Void,
                          checkpoint: () -> Void, read: () -> String?) -> Bool {
    let observed = waitForSheetValue("1", now: now, pause: pause, read: read)
    checkpoint()
    return observed || read() == "1"
}

func measureSheetTarget(now: () -> TimeInterval, pause: () -> Void, read: () -> CGRect?) -> (stable: Bool, frame: CGRect?) {
    let deadline = now() + 5
    var previous: CGRect?
    while true {
        let frame = read().flatMap { $0.isEmpty ? nil : $0 }
        if let frame, let previous, abs(previous.midX - frame.midX) < 0.5, abs(previous.midY - frame.midY) < 0.5,
           abs(previous.height - frame.height) < 0.5, abs(previous.width - frame.width) < 0.5 {
            return (true, frame)
        }
        // One accessibility read can take the whole window. Give the first
        // hittable frame one comparison even then. Movement cannot extend it.
        let needsComparison = previous == nil && frame != nil
        previous = frame
        pause()
        if now() >= deadline && !needsComparison { return (false, frame) }
    }
}
