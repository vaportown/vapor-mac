// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore

final class MobileRecordingTests: XCTestCase {
    func testPermissionCanOnlyOpenTheForegroundGestureThatRequestedIt() throws {
        var state = MobileRecording()
        XCTAssertNil(state.request(.handsFree, foreground: false))
        let old = try XCTUnwrap(state.request(.handsFree, foreground: true))
        XCTAssertFalse(state.mayContinueInBackground)
        XCTAssertFalse(state.canOpen(old, foreground: false))
        state.end()
        let next = try XCTUnwrap(state.request(.hold, foreground: true))
        XCTAssertFalse(state.canOpen(old, foreground: true))
        XCTAssertTrue(state.canOpen(next, foreground: true))
        state.started(at: Date())
        XCTAssertFalse(state.mayContinueInBackground)
        XCTAssertFalse(state.canOpen(next, foreground: true))
        XCTAssertNil(state.request(.handsFree, foreground: true))
    }

    func testOnlyAnOpenHandsFreeRecordingCanSurviveLockingThePhone() throws {
        var state = MobileRecording()
        let request = try XCTUnwrap(state.request(.handsFree, foreground: true))
        state.started(at: Date())
        XCTAssertTrue(state.mayContinueInBackground)
        state.end()
        XCTAssertFalse(state.mayContinueInBackground)
        XCTAssertFalse(state.canOpen(request, foreground: true))
    }
}
