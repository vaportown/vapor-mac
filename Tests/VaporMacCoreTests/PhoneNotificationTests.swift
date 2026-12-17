// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore

final class PhoneNotificationTests: XCTestCase {
    private let allowed = PhoneNotifications.Access.authorized(alerts: true)

    // spec[verify ui.settings.current]
    func testReturningWithAccessOffRejectsThePreviousGrantAndRegistration() throws {
        var state = PhoneNotifications()
        let launch = try XCTUnwrap(state.begin(.connect))
        guard case .requestToken(let apple) = state.checked(launch, access: allowed),
              case .register(let relay, "first") = state.receivedToken("first") else { return XCTFail() }
        let earlier = try XCTUnwrap(state.begin(.inspect))
        let latest = try XCTUnwrap(state.begin(.inspect))
        XCTAssertNil(state.receivedToken("rotation"))
        XCTAssertNil(state.checked(latest, access: .denied))
        XCTAssertNil(state.checked(earlier, access: allowed))
        XCTAssertFalse(state.finish(.relay(relay)))
        XCTAssertFalse(state.finish(.apple(apple), error: "late failure"))
        XCTAssertNil(state.receivedToken("late"))
        XCTAssertEqual(state.access, .denied)
        XCTAssertNil(state.issue)
        XCTAssertFalse(state.busy)
        XCTAssertNil(state.begin(.allow))
        XCTAssertNil(state.begin(.retry))
        let stale = try XCTUnwrap(state.begin(.inspect))
        let restored = try XCTUnwrap(state.begin(.inspect))
        XCTAssertNil(state.checked(restored, access: allowed))
        XCTAssertNil(state.checked(stale, access: .denied))
        XCTAssertEqual(state.access, allowed)
        XCTAssertFalse(state.busy)
    }

    // spec[verify ui.settings.confirm]
    func testOnlyAnExplicitRequestCanAskAndItAlwaysRequiresConfirmation() throws {
        var state = PhoneNotifications()
        let launch = try XCTUnwrap(state.begin(.connect))
        XCTAssertNil(state.checked(launch, access: .notDetermined))
        XCTAssertFalse(state.requesting)
        let ask = try XCTUnwrap(state.begin(.allow))
        XCTAssertTrue(state.ownsPrompt(ask))
        XCTAssertTrue(state.busy)
        XCTAssertNil(state.begin(.allow))
        XCTAssertNil(state.begin(.inspect))
        XCTAssertNil(state.begin(.connect))
        XCTAssertFalse(state.answered(launch))
        XCTAssertNil(state.checked(ask, access: allowed))
        XCTAssertTrue(state.answered(ask))
        XCTAssertFalse(state.requesting)
        XCTAssertTrue(state.checking)
        XCTAssertNil(state.checked(ask, access: .notDetermined))
        XCTAssertNotNil(state.issue)
        let retry = try XCTUnwrap(state.begin(.allow))
        XCTAssertTrue(state.answered(retry))
        let active = try XCTUnwrap(state.begin(.inspect))
        XCTAssertNil(state.checked(retry, access: .denied))
        guard case .requestToken(let token) = state.checked(active, access: allowed) else { return XCTFail() }
        XCTAssertNil(state.issue)
        XCTAssertNil(state.begin(.retry))
        XCTAssertTrue(state.finish(.apple(token), error: "Timeout"))
        XCTAssertEqual(state.issue, "Timeout")
        XCTAssertFalse(state.busy)
        XCTAssertNotNil(state.begin(.retry))
    }

    func testTokenRotationWaitsForTheReadAndOnlyTheLatestReplyCanFinish() throws {
        var state = PhoneNotifications()
        let launch = try XCTUnwrap(state.begin(.connect))
        guard case .requestToken(let token) = state.checked(launch, access: allowed) else { return XCTFail() }
        let openingSettings = try XCTUnwrap(state.begin(.inspect))
        XCTAssertNil(state.receivedToken("first"))
        XCTAssertNil(state.receivedToken("second"))
        guard case .register(let second, "second") = state.checked(openingSettings, access: allowed),
              case .register(let third, "third") = state.receivedToken("third") else { return XCTFail() }
        XCTAssertFalse(state.finish(.apple(token), error: "old"))
        XCTAssertFalse(state.finish(.relay(second), error: "old"))
        XCTAssertTrue(state.finish(.relay(third)))
        XCTAssertNil(state.issue)
        XCTAssertFalse(state.busy)
    }

    // spec[verify ui.settings.confirm]
    func testBillingRefreshDuringRegistrationOffersRetryAndKeepsTheReplacement() throws {
        var state = PhoneNotifications()
        var billing = CompanionAccessCheck()
        let read = try XCTUnwrap(state.begin(.inspect))
        XCTAssertNil(state.checked(read, access: allowed))
        guard case .register(let relay, _) = state.receivedToken("token") else { return XCTFail() }
        let registration = billing.beginPushRegistration()
        let refresh = try XCTUnwrap(billing.begin())
        let pro = CloudBillingStatus(plan: "pro", active: true)
        XCTAssertEqual(billing.finish(refresh, status: pro, blocked: false), .keepConnection)
        let connect = try XCTUnwrap(state.begin(.connect))
        XCTAssertNil(state.checked(connect, access: allowed))
        XCTAssertFalse(billing.finishPushRegistration(registration))
        state.unconfirmed(relay)
        XCTAssertNotNil(state.issue)
        XCTAssertFalse(state.busy)
        let retry = try XCTUnwrap(state.begin(.retry))
        guard case .requestToken = state.checked(retry, access: allowed),
              case .register(let next, _) = state.receivedToken("new") else { return XCTFail() }
        state.unconfirmed(relay)
        XCTAssertNil(state.issue)
        XCTAssertTrue(state.finish(.relay(next)))
    }

    func testAccountReplacementDropsAnOutstandingPromptAndRegistration() throws {
        var state = PhoneNotifications()
        let initial = try XCTUnwrap(state.begin(.inspect))
        XCTAssertNil(state.checked(initial, access: .notDetermined))
        let prompt = try XCTUnwrap(state.begin(.allow))
        state = PhoneNotifications()
        XCTAssertFalse(state.ownsPrompt(prompt))
        XCTAssertFalse(state.answered(prompt))
        XCTAssertNil(state.checked(prompt, access: allowed))
        XCTAssertNil(state.receivedToken("old"))
        XCTAssertNil(state.access)
        XCTAssertFalse(state.busy)
    }

    func testQuietDeliveryAndDisabledAlertsNeverReadAsFullAccess() throws {
        let options: [PhoneNotifications.Access] = [.authorized(alerts: false), .provisional, .ephemeral]
        for access in options {
            var state = PhoneNotifications()
            let active = try XCTUnwrap(state.begin(.connect))
            XCTAssertNotNil(state.checked(active, access: access))
            XCTAssertNotEqual(state.systemLabel, allowed.label)
            XCTAssertFalse(state.requesting)
        }
        var state = PhoneNotifications()
        let unknown = try XCTUnwrap(state.begin(.connect))
        XCTAssertNil(state.checked(unknown, access: .unknown))
        XCTAssertNil(state.begin(.allow))
        XCTAssertFalse(state.busy)
    }
}
