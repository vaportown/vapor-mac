// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

/// Needs-you notifications are on unless the person turned them off.
final class NotificationPreferenceTests: XCTestCase {
    func testNeverChosenIsOn() {
        XCTAssertTrue(NotificationPreference.isEnabled(stored: nil))
    }

    func testExplicitOffStaysOff() {
        XCTAssertFalse(NotificationPreference.isEnabled(stored: false))
    }

    func testExplicitOnIsOn() {
        XCTAssertTrue(NotificationPreference.isEnabled(stored: true))
    }

    func testKeyMatchesTheSavedSetting() {
        XCTAssertEqual(NotificationPreference.key, "vapor.notificationsEnabled")
    }

    func testLaunchAsksOnlyWhenOnAndMacOSNeverAsked() {
        XCTAssertTrue(NotificationLaunchPolicy.asksAtLaunch(enabled: true, authorization: .notDetermined, welcomeShown: false))
        XCTAssertFalse(NotificationLaunchPolicy.asksAtLaunch(enabled: false, authorization: .notDetermined, welcomeShown: false))
        XCTAssertFalse(NotificationLaunchPolicy.asksAtLaunch(enabled: true, authorization: .denied, welcomeShown: false))
        XCTAssertFalse(NotificationLaunchPolicy.asksAtLaunch(enabled: true, authorization: .allowed, welcomeShown: false))
        // The welcome window asks on its own page.
        XCTAssertFalse(NotificationLaunchPolicy.asksAtLaunch(enabled: true, authorization: .notDetermined, welcomeShown: true))
    }
}
