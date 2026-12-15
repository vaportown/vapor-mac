// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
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

    func testSnapshotDoesNotConsultTheSystem() {
        let center = PermissionCenter(microphone: { XCTFail("Read a live permission"); return .denied })
        center.freeze([.microphone: .granted])
        center.refresh([.microphone])
        XCTAssertTrue(center.reads.isEmpty)
        XCTAssertFalse(center.waiting(.microphone))
        XCTAssertEqual(center.status(.microphone), .granted)
    }
}
