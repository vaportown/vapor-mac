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

    // spec[verify ui.settings.current]
    func testReturningFromSettingsReadsAccessWithoutRestarting() throws {
        var state = MobileRecording()
        let request = try XCTUnwrap(state.request(.handsFree, foreground: true))
        XCTAssertFalse(state.canOpen(request, foreground: true, granted: true, access: .denied))
        state.end()
        var access = MobileRecording.Access.denied
        XCTAssertFalse(access.mayStart)
        XCTAssertTrue(access.hint.contains("Settings"))
        XCTAssertTrue(access.hint.contains("meetings"))
        access = .granted
        XCTAssertTrue(access.mayStart)
        XCTAssertFalse(access.hint.contains("Settings"))
        XCTAssertFalse(state.canOpen(request, foreground: true, granted: true, access: access))
        XCTAssertNil(state.id)
        XCTAssertFalse(MobileRecording.Access.unknown.mayStart)
    }

    // spec[verify ui.settings.confirm]
    func testOnlyCurrentGrantCompletesTheActiveRequest() throws {
        var state = MobileRecording()
        let request = try XCTUnwrap(state.request(.hold, foreground: true))
        XCTAssertNil(state.request(.handsFree, foreground: true))
        XCTAssertFalse(state.canOpen(request, foreground: true, granted: false, access: .granted))
        XCTAssertFalse(state.canOpen(request, foreground: true, granted: true, access: .undetermined))
        XCTAssertFalse(state.canOpen(request, foreground: false, granted: true, access: .granted))
        XCTAssertTrue(state.canOpen(request, foreground: true, granted: true, access: .granted))
        state.end()
        let next = try XCTUnwrap(state.request(.handsFree, foreground: true))
        XCTAssertFalse(state.canOpen(request, foreground: true, granted: true, access: .granted))
        XCTAssertTrue(state.canOpen(next, foreground: true, granted: true, access: .granted))
    }

    func testListeningEndsAtTheLastSampleEvenWhileFinishing() throws {
        for mode in [MobileRecording.Mode.hold, .handsFree] {
            var state = MobileRecording()
            _ = try XCTUnwrap(state.request(mode, foreground: true))
            XCTAssertEqual(state.phase(capturing: false, finishing: false), .preparing)
            state.started(at: Date())
            XCTAssertEqual(state.phase(capturing: true, finishing: false), .listening)
            XCTAssertEqual(state.phase(capturing: false, finishing: false), .finishing)
            state.end()
            XCTAssertEqual(state.phase(capturing: false, finishing: true), .finishing)
            XCTAssertEqual(state.phase(capturing: true, finishing: true), .finishing)
            XCTAssertEqual(state.phase(capturing: false, finishing: false), .idle)
        }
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
