// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// Stands in for `UNUserNotificationCenter`: answers with a fixed status and records each
/// request. Nothing here reaches macOS or opens a window.
@MainActor
private final class FakeNotificationCenter: NotificationAuthorizing {
    var status: NotificationAuthorization
    var grants: Bool
    private(set) var requests = 0

    init(status: NotificationAuthorization, grants: Bool = true) {
        self.status = status
        self.grants = grants
    }

    func authorization() async -> NotificationAuthorization { status }

    func requestAuthorization() async -> Bool {
        requests += 1
        status = grants ? .allowed : .denied
        return grants
    }
}

@MainActor
final class NotificationLaunchTests: XCTestCase {
    /// A throwaway defaults domain, removed when the test ends.
    private func makeDefaults() -> UserDefaults {
        let suiteName = "vapor.tests.notifications.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        return defaults
    }

    // MARK: - The saved switch

    func testAnUpgradedInstallWithoutTheKeyIsOn() {
        let defaults = makeDefaults()
        defaults.set("http://127.0.0.1:7845", forKey: "vapor.daemonURL")
        XCTAssertTrue(NotificationPreference.load(from: defaults))
        // Reading never writes: the person still has not chosen.
        XCTAssertNil(defaults.object(forKey: NotificationPreference.key))
    }

    func testOffInSettingsIsSavedAsFalseAndRead() {
        let defaults = makeDefaults()
        NotificationPreference.save(false, to: defaults)
        XCTAssertEqual(defaults.object(forKey: NotificationPreference.key) as? Bool, false)
        XCTAssertFalse(NotificationPreference.load(from: defaults))
    }

    func testOnInSettingsIsSavedAsTrue() {
        let defaults = makeDefaults()
        NotificationPreference.save(true, to: defaults)
        XCTAssertEqual(defaults.object(forKey: NotificationPreference.key) as? Bool, true)
        XCTAssertTrue(NotificationPreference.load(from: defaults))
    }

    func testTheStoreReadsAndWritesTheSwitch() {
        let defaults = makeDefaults()
        let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null", "VAPOR_DAEMON_URL": "http://127.0.0.1:7845"], allowConnections: false,
                              notificationDefaults: defaults)
        XCTAssertTrue(store.notificationsEnabled)
        store.notificationsEnabled = false
        XCTAssertEqual(defaults.object(forKey: NotificationPreference.key) as? Bool, false)

        let relaunched = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null", "VAPOR_DAEMON_URL": "http://127.0.0.1:7845"], allowConnections: false,
                                   notificationDefaults: defaults)
        XCTAssertFalse(relaunched.notificationsEnabled)
    }

    // MARK: - Asking macOS at launch

    func testLaunchAsksOnceWhenMacOSNeverAsked() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        let result = await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: center)
        XCTAssertEqual(center.requests, 1)
        XCTAssertEqual(result, .allowed)

        // The next launch finds macOS's answer and does not ask again.
        let again = await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: center)
        XCTAssertEqual(center.requests, 1)
        XCTAssertEqual(again, .allowed)
    }

    func testReturningTheSwitchToOffCancelsAnUnsentRequest() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        let check = Task { @MainActor in
            await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: center)
        }
        check.cancel()
        let result = await check.value
        XCTAssertEqual(result, .notDetermined)
        XCTAssertEqual(center.requests, 0)
    }

    func testLaunchReportsARefusalAtThePrompt() async {
        let center = FakeNotificationCenter(status: .notDetermined, grants: false)
        let result = await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: center)
        XCTAssertEqual(center.requests, 1)
        XCTAssertEqual(result, .denied)
    }

    func testLaunchDoesNotAskAfterADenial() async {
        let center = FakeNotificationCenter(status: .denied)
        let result = await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: center)
        XCTAssertEqual(center.requests, 0)
        XCTAssertEqual(result, .denied)
    }

    func testLaunchDoesNotAskWhenAlreadyAllowed() async {
        let center = FakeNotificationCenter(status: .allowed)
        _ = await NotificationLaunch.prepare(enabled: true, welcomeShown: false, center: center)
        XCTAssertEqual(center.requests, 0)
    }

    func testLaunchDoesNotAskWhenThePersonTurnedThemOff() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        _ = await NotificationLaunch.prepare(enabled: false, welcomeShown: false, center: center)
        XCTAssertEqual(center.requests, 0)
    }

    func testLaunchLeavesTheAskToTheWelcomeWindow() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        _ = await NotificationLaunch.prepare(enabled: true, welcomeShown: true, center: center)
        XCTAssertEqual(center.requests, 0)
    }
}
