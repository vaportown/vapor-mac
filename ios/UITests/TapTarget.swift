// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

/// XCTest subtracts screen coordinates. A 44-point side can read as 43.99999999999997.
@MainActor
func assertTapTarget(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    let size = element.frame.size
    let shortest = min(size.width, size.height)
    XCTAssertGreaterThanOrEqual(shortest + 1e-9, 44, "\(element.identifier) measured \(size)", file: file, line: line)
}

// A sheet can already be hittable while its controls are moving.
// Measure the screen target at rest, including the compact sheet's scale.
@MainActor
func assertSheetTarget(_ button: XCUIElement, _ name: String,
                       file: StaticString = #filePath, line: UInt = #line) {
    let until = ProcessInfo.processInfo.systemUptime + 5
    var last: CGRect?
    repeat {
        if button.exists && button.isHittable {
            let frame = button.frame
            if let last, !frame.isEmpty, abs(last.midX - frame.midX) < 0.5, abs(last.midY - frame.midY) < 0.5,
               abs(last.height - frame.height) < 0.5, abs(last.width - frame.width) < 0.5 {
                assertTapTarget(button, file: file, line: line)
                return
            }
            last = frame
        } else {
            last = nil
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    } while ProcessInfo.processInfo.systemUptime < until
    XCTFail("\(name) did not settle as a hittable sheet control. Last frame \(String(describing: last)).", file: file, line: line)
}
