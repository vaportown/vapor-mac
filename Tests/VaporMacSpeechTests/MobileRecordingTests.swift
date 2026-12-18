// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore

// Linux discovery transfers this case to the permission test on the main actor.
// Every recording, request and simulated system belongs to one invocation.
final class MobileRecordingTests: XCTestCase, @unchecked Sendable {
    // spec[verify ui.settings.current] spec[verify ui.settings.confirm]
    @MainActor
    func testSettingsAndRecorderReadCurrentAccessEvenWhenAnOlderRequestFinishesLast() async {
        final class System {
            var access = MobileRecording.Access.undetermined
            var requests = 0
        }
        for latest in [MobileRecording.Access.denied, .granted] {
            let system = System()
            let permission = MobileRecording.Permission { system.access }
            permission.refresh()
            XCTAssertEqual(permission.label, "Not requested")
            XCTAssertEqual(system.requests, 0)
            let allowed = await permission.requestOnGesture {
                system.requests += 1
                XCTAssertTrue(permission.requesting)
                let duplicate = await permission.requestOnGesture {
                    system.requests += 1
                    return true
                }
                XCTAssertFalse(duplicate)
                system.access = latest
                permission.refresh()
                XCTAssertEqual(permission.access, latest)
                return latest != .granted
            }
            XCTAssertFalse(allowed, "A stale reply cannot start audio, even if access changed to Allowed.")
            XCTAssertFalse(permission.requesting)
            XCTAssertEqual(permission.access, latest)
            XCTAssertEqual(permission.label, latest == .granted ? "Allowed" : "Off")
            let next = await permission.requestOnGesture {
                system.requests += 1
                return false
            }
            XCTAssertEqual(next, latest == .granted)
            XCTAssertEqual(system.requests, 1)
        }
    }

    // spec[verify ui.settings.current] spec[verify app.notes.transcribe]
    func testReturningWithoutAccessStopsAnOpenRecordingAndNeverResumesIt() throws {
        for mode in [MobileRecording.Mode.hold, .handsFree] {
            for revoked in [MobileRecording.Access.denied, .unknown, .undetermined] {
                var state = MobileRecording()
                let id = try XCTUnwrap(state.request(mode, foreground: true))
                state.started(at: Date())
                XCTAssertFalse(state.shouldInterrupt(for: .granted))
                XCTAssertTrue(state.shouldInterrupt(for: revoked))
                state.end()
                XCTAssertFalse(state.shouldInterrupt(for: revoked))
                XCTAssertFalse(state.canOpen(id, foreground: true, granted: true, access: .granted))
            }
        }
    }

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
