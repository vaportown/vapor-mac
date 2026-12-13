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
