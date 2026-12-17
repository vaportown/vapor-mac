// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

@MainActor
func assertTapTarget(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    assertTapSize(element.frame.size, element.identifier, file: file, line: line)
}

/// XCTest subtracts screen coordinates. A 44-point side can read as 43.99999999999997.
@MainActor
private func assertTapSize(_ size: CGSize, _ name: @autoclosure () -> String, file: StaticString, line: UInt) {
    let shortest = min(size.width, size.height)
    XCTAssertGreaterThanOrEqual(shortest + 1e-9, 44, "\(name()) measured \(size)", file: file, line: line)
}

// A sheet can already be hittable while its controls are moving.
// Measure the screen target at rest, including the compact sheet's scale.
@MainActor
func assertSheetTarget(_ button: XCUIElement, _ name: String,
                       file: StaticString = #filePath, line: UInt = #line) {
    let result = measureSheetTarget(
        now: { ProcessInfo.processInfo.systemUptime },
        pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) },
        read: { button.exists && button.isHittable ? button.frame : nil }
    )
    guard result.stable, let frame = result.frame else {
        XCTFail("\(name) did not settle as a hittable sheet control. Last frame \(String(describing: result.frame)).",
                file: file, line: line)
        return
    }
    assertTapSize(frame.size, name, file: file, line: line)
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
