// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Foundation
import ServiceManagement
import VaporMacCore
import XCTest
@testable import VaporApp

/// Hold one service reply while the main actor continues to handle events.
private final class PermissionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private let results: [PermissionStatus]
    private let block: Int
    private var count = 0

    init(_ results: [PermissionStatus], block: Int = 0) {
        self.results = results
        self.block = block
    }

    var calls: Int { lock.withLock { count } }

    func read() -> PermissionStatus {
        XCTAssertFalse(Thread.isMainThread)
        let n = lock.withLock { count += 1; return count }
        if n == block, !Thread.isMainThread {
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        return results[min(results.count, n) - 1]
    }

    func resume() { release.signal() }
}

@MainActor
final class PermissionRefreshTests: XCTestCase {
    private func waitFor(_ condition: () -> Bool, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition(), line: line)
    }

    // spec[verify ui.button.effect]
    func testStalledMicrophoneCannotHoldTheWindowOrDelayOtherPermissions() async {
        let microphone = PermissionProbe([.denied], block: 1)
        let login = PermissionProbe([.granted])
        let center = PermissionCenter(microphone: { microphone.read() }, loginItem: { login.read() },
                                      changeLogin: { _ in XCTFail("Registering on a read") })
        center.refresh([.microphone, .loginItem])
        await waitFor { microphone.calls == 1 && center.status(.loginItem) == .granted }
        XCTAssertTrue(center.waiting(.microphone))
        for _ in 0..<100 { center.refresh([.microphone]) }
        microphone.resume()
        await waitFor { center.status(.microphone) == .denied }
        XCTAssertFalse(center.waiting(.microphone))
        XCTAssertEqual(microphone.calls, 1)
        XCTAssertEqual(login.calls, 1)
    }

    func testMicrophoneAccessDistinguishesRestrictionFromDenial() {
        XCTAssertEqual(PermissionCenter.microphonePermission(.authorized), .granted)
        XCTAssertEqual(PermissionCenter.microphonePermission(.notDetermined), .notDetermined)
        XCTAssertEqual(PermissionCenter.microphonePermission(.denied), .denied)
        let restricted = PermissionCenter.microphonePermission(.restricted)
        guard case .unavailable = restricted else { return XCTFail("Restrictions cannot be changed by this user.") }
        XCTAssertNil(restricted.actionLabel)
        XCTAssertFalse(restricted.opensSettings)
    }

    // spec[verify ui.settings.current]
    func testReturningFromPrivacyRechecksOneStaleReadAndHandlesRevocation() async throws {
        let microphone = PermissionProbe([.denied, .granted, .denied], block: 1)
        let center = PermissionCenter(microphone: { microphone.read() })
        center.refresh([.microphone])
        await waitFor { microphone.calls == 1 }
        let old = try XCTUnwrap(center.reads[.microphone])
        for _ in 0..<100 { center.refreshAfterActivation([.microphone]) }
        XCTAssertEqual(microphone.calls, 1)
        microphone.resume()
        await old.value
        await waitFor { center.reads.isEmpty && center.status(.microphone) == .granted }
        XCTAssertEqual(microphone.calls, 2)
        center.refreshAfterActivation([.microphone])
        await waitFor { center.reads.isEmpty && center.status(.microphone) == .denied }
        XCTAssertEqual(microphone.calls, 3)
    }

    func testActivationWhileChangingAPermissionWaitsForTheWrite() async {
        let login = PermissionProbe([.notDetermined, .needsApproval, .granted])
        let write = PermissionProbe([.granted], block: 1)
        let center = PermissionCenter(loginItem: { login.read() }, changeLogin: { _ in _ = write.read() })
        center.refresh([.loginItem])
        await waitFor { !center.waiting(.loginItem) }
        center.setLaunchAtLogin(true) { XCTAssertNil($0) }
        await waitFor { write.calls == 1 }
        center.refreshAfterActivation([.loginItem])
        center.refreshAfterActivation([.loginItem])
        XCTAssertEqual(login.calls, 1)
        write.resume()
        await waitFor { center.requesting.isEmpty && center.reads.isEmpty && center.status(.loginItem) == .granted }
        XCTAssertEqual(login.calls, 3)
        XCTAssertEqual(write.calls, 1)
    }

    func testAReadCannotRegisterLoginOrUndoANewerChange() async throws {
        let login = PermissionProbe([.notDetermined, .notDetermined, .granted], block: 2)
        let writes = PermissionProbe([.granted])
        let center = PermissionCenter(loginItem: { login.read() }, changeLogin: { enabled in
            _ = writes.read()
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertTrue(enabled)
        })
        center.refresh([.loginItem])
        await waitFor { !center.waiting(.loginItem) }
        center.refresh([.loginItem])
        await waitFor { login.calls == 2 }
        let earlier = try XCTUnwrap(center.reads[.loginItem])
        XCTAssertEqual(writes.calls, 0)
        var completions = 0
        center.setLaunchAtLogin(true) { error in
            XCTAssertNil(error)
            completions += 1
        }
        center.setLaunchAtLogin(true) { _ in XCTFail("Repeated the pending change") }
        center.refresh([.loginItem])
        await waitFor { center.status(.loginItem) == .granted }
        XCTAssertFalse(center.requesting.contains(.loginItem))
        login.resume()
        await earlier.value
        XCTAssertEqual(center.status(.loginItem), .granted)
        XCTAssertEqual(login.calls, 3)
        XCTAssertEqual(writes.calls, 1)
        XCTAssertEqual(completions, 1)
    }

    // spec[verify ui.settings.confirm]
    func testLoginSwitchDoesNotBounceDuringDelayedConfirmation() async {
        for enabled in [true, false] {
            let before: PermissionStatus = enabled ? .notDetermined : .granted
            let after: PermissionStatus = enabled ? .granted : .notDetermined
            let login = PermissionProbe([before, before, before, after], block: 3)
            let writes = PermissionProbe([after])
            let center = PermissionCenter(loginItem: { login.read() }, changeLogin: { target in
                XCTAssertEqual(target, enabled)
                _ = writes.read()
            })
            center.loginDelays = [.zero, .zero]
            center.refresh([.loginItem])
            await waitFor { !center.waiting(.loginItem) }
            center.setLaunchAtLogin(enabled) { XCTAssertNil($0) }
            XCTAssertEqual(center.loginSwitchOn, enabled)
            await waitFor { login.calls >= 3 }
            XCTAssertEqual(center.loginSwitchOn, enabled)
            XCTAssertEqual(center.status(.loginItem), before)
            center.setLaunchAtLogin(enabled) { _ in XCTFail("Repeated registration") }
            login.resume()
            await waitFor { center.loginTarget == nil }
            XCTAssertEqual(center.status(.loginItem), after)
            XCTAssertEqual(center.loginSwitchOn, enabled)
            XCTAssertEqual(writes.calls, 1)
            XCTAssertEqual(login.calls, 4)
        }
    }

    func testUnconfirmedLoginChangeExplainsFailureThenFollowsSystemSettings() async {
        for throwsError in [true, false] {
            let login = PermissionProbe([.notDetermined, .notDetermined, .notDetermined, .granted])
            let center = PermissionCenter(loginItem: { login.read() }, changeLogin: { _ in
                if throwsError { throw CocoaError(.fileNoSuchFile) }
            })
            center.loginDelays = [.zero]
            center.refresh([.loginItem])
            await waitFor { !center.waiting(.loginItem) }
            center.setLaunchAtLogin(true) { XCTAssertNotNil($0) }
            await waitFor { center.loginTarget == nil }
            XCTAssertFalse(center.loginSwitchOn)
            let welcome = PermissionRow(kind: .loginItem, permissions: center)
            XCTAssertNotNil(center.loginIssue)
            XCTAssertEqual(welcome.detail, center.loginIssue)
            XCTAssertEqual(center.status(.loginItem).actionLabel, "Allow")
            center.refreshAfterActivation([.loginItem])
            await waitFor { center.status(.loginItem) == .granted }
            XCTAssertTrue(center.loginSwitchOn)
            XCTAssertNil(center.loginIssue)
            XCTAssertEqual(welcome.detail, PermissionKind.loginItem.reason)
            XCTAssertEqual(login.calls, 4)
        }
    }

    func testUnavailableLoginServiceDoesNotOfferRegistration() async {
        let center = PermissionCenter(loginItem: { .unavailable("Missing") },
                                      changeLogin: { _ in XCTFail("Changed unavailable service") })
        center.refresh([.loginItem])
        await waitFor { !center.waiting(.loginItem) }
        XCTAssertFalse(center.canChangeLogin)
        center.setLaunchAtLogin(true) { _ in XCTFail("Attempted registration") }
        XCTAssertNil(center.loginTarget)
    }

    func testLoginApprovalAndMissingInstallationAreDifferentFromOff() {
        XCTAssertEqual(PermissionCenter.loginStatus(.enabled), .granted)
        XCTAssertEqual(PermissionCenter.loginStatus(.notRegistered), .notDetermined)
        XCTAssertEqual(PermissionCenter.loginStatus(.requiresApproval), .needsApproval)
        guard case .unavailable = PermissionCenter.loginStatus(.notFound) else {
            return XCTFail("Cannot find the service")
        }
    }

    func testSnapshotDoesNotConsultTheSystem() {
        let center = PermissionCenter(microphone: { XCTFail("Read a live permission"); return .denied })
        center.freeze([.microphone: .granted])
        center.refresh([.microphone])
        center.refreshAfterActivation([.microphone])
        XCTAssertTrue(center.reads.isEmpty)
        XCTAssertFalse(center.waiting(.microphone))
        XCTAssertEqual(center.status(.microphone), .granted)
    }
}
