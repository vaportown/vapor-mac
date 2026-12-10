// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
@testable import VaporApp

final class DictationHoldTests: XCTestCase {
    func testRightOptionHoldCommitsOnceAndReturnRequestsDispatch() {
        var gesture = DictationKeyHold()
        XCTAssertFalse(gesture.requestSubmit())
        XCTAssertNil(gesture.optionChanged(key: 58, flags: .option))
        XCTAssertNil(gesture.activate())
        XCTAssertNil(gesture.optionChanged(key: 61, flags: .option))
        XCTAssertEqual(gesture.activate(), .began)
        XCTAssertEqual(gesture.optionChanged(key: 61, flags: []), .ended(submit: false))
        XCTAssertNil(gesture.optionChanged(key: 61, flags: .option))
        XCTAssertEqual(gesture.activate(), .began)
        XCTAssertTrue(gesture.requestSubmit())
        // Left Option can remain down when the right key is released.
        XCTAssertEqual(gesture.optionChanged(key: 61, flags: .option), .ended(submit: true))
        XCTAssertNil(gesture.end())
    }

    func testTapsAndModifierChordsNeverStartTheMicrophone() {
        var gesture = DictationKeyHold()
        // Quick tap: released before the delay.
        XCTAssertNil(gesture.optionChanged(key: 61, flags: .option))
        XCTAssertNil(gesture.optionChanged(key: 61, flags: []))
        XCTAssertNil(gesture.activate())
        // ⌥⌫: another key arrives while armed.
        XCTAssertNil(gesture.optionChanged(key: 61, flags: .option))
        XCTAssertNil(gesture.end(cancelSubmission: true))
        XCTAssertNil(gesture.activate())
        // ⌘⌥ chords, in either order.
        XCTAssertNil(gesture.optionChanged(key: 61, flags: [.command, .option]))
        XCTAssertNil(gesture.activate())
        XCTAssertNil(gesture.optionChanged(key: 61, flags: []))
        XCTAssertNil(gesture.optionChanged(key: 61, flags: .option))
        XCTAssertNil(gesture.optionChanged(key: 56, flags: [.shift, .option]))
        XCTAssertNil(gesture.activate())
    }
}
