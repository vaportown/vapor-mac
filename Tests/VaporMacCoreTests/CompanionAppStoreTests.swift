// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class CompanionAppStoreTests: XCTestCase {
    // spec[verify ui.empty.next-action]
    func testEmptyListsWaitForAccessAndAFullSnapshotBeforeOnboarding() {
        var state = PoolState()
        for connection in [ConnectionState.connecting, .connected(hasInitialSnapshot: false),
                           .reconnecting(attempt: 1, nextRetrySecs: 4)] {
            state.connection = connection
            XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .syncing)
        }
        state.connection = .disconnected
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .disconnected)
        state.subscriptionRequired = true
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .accessRequired)
        state.subscriptionRequired = false
        state.connection = .connected(hasInitialSnapshot: true)
        for list in CompanionListPlaceholder.List.allCases {
            XCTAssertEqual(CompanionListPlaceholder(state: state, list: list), .unpaired)
        }
    }

    // spec[verify ui.empty.next-action]
    func testCachedOnlineFlagCannotAuthorizeSendingOrRefreshingQuotas() {
        let online = HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: 1,
                                 projectCount: 0, activeTasks: 0)
        var state = PoolState(hosts: [online])
        for connection in [ConnectionState.disconnected, .connecting, .reconnecting(attempt: 1, nextRetrySecs: 4),
                           .connected(hasInitialSnapshot: false), .connected(hasInitialSnapshot: true), .disconnected] {
            state.connection = connection
            let ready = connection == .connected(hasInitialSnapshot: true)
            XCTAssertEqual(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: online.hostId), ready)
            XCTAssertEqual(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: nil), ready)
        }
    }

    func testEmptySessionsAndPoolReflectTheSelectedMacAndArchivedWork() {
        let offline = HostSummary(hostId: "studio", name: "Studio", online: false, lastSeenSecs: 1,
                                  projectCount: 1, activeTasks: 0)
        let online = HostSummary(hostId: "air", name: "Air", online: true, lastSeenSecs: 2,
                                 projectCount: 0, activeTasks: 0)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [offline])
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .offline(canSwitch: false))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .offline(canSwitch: false))
        state.hosts.append(online)
        state.selectedHostId = offline.hostId
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: offline.hostId))
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: "removed"))
        XCTAssertTrue(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: nil))
        XCTAssertTrue(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: online.hostId))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .offline(canSwitch: true))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .offline(canSwitch: true))
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions, hasArchive: true), .archived)
        state.selectedHostId = "removed"
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .offline(canSwitch: true))
        state.selectedHostId = online.hostId
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions), .emptySessions)
        state.selectedHostId = nil
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .pool), .emptyPool)
        XCTAssertEqual(CompanionListPlaceholder(state: state, list: .sessions, hasArchive: true), .archived)
        state.subscriptionRequired = true
        XCTAssertFalse(CompanionListPlaceholder.hasOnlineMac(state: state, selectedHostId: online.hostId))
    }

    // MARK: Companion copy and update policy

    // spec[verify vapor-pro.ios.us-link-switch] spec[verify vapor-pro.ios.other-storefronts]
    func testPortalNeedsBothPositivePolicyAndUnitedStatesStorefront() throws {
        let decode = { (json: String) in
            try JSONDecoder().decode(CompanionUpdatePolicy.self, from: Data(json.utf8))
        }
        let policy = try decode(#"{"minSupported":"0.15.0","iosPurchaseLinkEnabled":true,"upgrade_url":"https://example.test"}"#)
        XCTAssertEqual(policy.minSupported, "0.15.0")
        XCTAssertEqual(policy.portalURL(storefront: "USA")?.absoluteString, "https://vapor.town/account")
        for storefront: String? in [nil, "", "US", "usa", "USA ", "CAN", "GBR", "PRI", "FRA", "JPN"] {
            XCTAssertNil(policy.portalURL(storefront: storefront))
        }
        for json in ["{}", #"{"minSupported":7}"#, #"{"iosPurchaseLinkEnabled":false}"#,
                     #"{"iosPurchaseLinkEnabled":"true"}"#, #"{"iosPurchaseLinkEnabled":1}"#] {
            XCTAssertNil(try decode(json).portalURL(storefront: "USA"))
        }
        XCTAssertNil(CompanionUpdatePolicy().portalURL(storefront: "USA"))
    }

    // spec[verify vapor-pro.ios.us-link-switch]
    func testVisiblePortalApprovalExpiresAtTheReadDeadline() throws {
        let enabled = try JSONDecoder().decode(CompanionUpdatePolicy.self,
            from: Data(#"{"minSupported":"0.14.0","iosPurchaseLinkEnabled":true}"#.utf8))
        var state = CompanionPolicyState()
        let start = ContinuousClock.now
        let expiry = start + .seconds(300)
        XCTAssertNil(state.portalURL(storefront: "USA", at: start))
        XCTAssertTrue(state.beginCheck(at: start))
        XCTAssertFalse(state.beginCheck(at: start + .seconds(1)), "Scene and Settings share one read")
        XCTAssertEqual(state.finishCheck(enabled, at: start + .seconds(2)), expiry)
        XCTAssertEqual(state.portalURL(storefront: "USA", at: expiry - .seconds(1)), CloudBillingStatus.portalURL)
        XCTAssertNil(state.portalURL(storefront: "CAN", at: expiry - .seconds(1)))
        XCTAssertFalse(state.beginCheck(at: expiry - .seconds(1)))
        XCTAssertNil(state.portalURL(storefront: "USA", at: expiry))
        XCTAssertTrue(state.beginCheck(at: expiry))
        XCTAssertNil(state.portalURL(storefront: "USA", at: expiry + .seconds(1)))
        XCTAssertNotNil(state.finishCheck(CompanionUpdatePolicy(), at: expiry + .seconds(2)))
        XCTAssertNil(state.portalURL(storefront: "USA", at: expiry + .seconds(3)))
    }

    // spec[verify vapor-pro.ios.us-link-switch]
    func testTapRecheckFailsClosedWithoutDroppingMinimumOrRetryingOnEveryAppearance() throws {
        let enabled = try JSONDecoder().decode(CompanionUpdatePolicy.self,
            from: Data(#"{"minSupported":"0.15.0","iosPurchaseLinkEnabled":true}"#.utf8))
        let start = ContinuousClock.now
        var state = CompanionPolicyState()
        XCTAssertTrue(state.beginCheck(at: start))
        XCTAssertNotNil(state.finishCheck(enabled, at: start))
        let tap = start + .seconds(4)
        XCTAssertTrue(state.beginCheck(at: tap, force: true))
        XCTAssertNil(state.portalURL(storefront: "USA", at: tap))
        XCTAssertFalse(state.beginCheck(at: tap, force: true))
        XCTAssertFalse(state.beginCheck(at: tap))
        XCTAssertNil(state.finishCheck(nil, at: tap))
        XCTAssertEqual(state.minSupported, "0.15.0")
        XCTAssertNil(state.portalURL(storefront: "USA", at: tap + .seconds(1)))
        XCTAssertFalse(state.beginCheck(at: tap + .seconds(1)))
        let retry = try XCTUnwrap(state.nextCheck)
        XCTAssertTrue(state.beginCheck(at: retry))
        XCTAssertNotNil(state.finishCheck(enabled, at: retry))
        XCTAssertEqual(state.portalURL(storefront: "USA", at: retry), CloudBillingStatus.portalURL)
    }

    func testAReadThatOutlivesItsApprovalWindowCannotReenableThePortal() throws {
        let enabled = try JSONDecoder().decode(CompanionUpdatePolicy.self,
            from: Data(#"{"iosPurchaseLinkEnabled":true}"#.utf8))
        var state = CompanionPolicyState(minSupported: "0.15.0")
        let start = ContinuousClock.now
        let resume = start + .seconds(301)
        XCTAssertTrue(state.beginCheck(at: start))
        XCTAssertNil(state.finishCheck(enabled, at: resume))
        XCTAssertNil(state.portalURL(storefront: "USA", at: resume))
        XCTAssertEqual(state.minSupported, "0.15.0")
        XCTAssertFalse(state.beginCheck(at: resume))
    }

    func testPlanLinksDoNotCarryAPriceEmailOrDeviceCredentials() {
        XCTAssertEqual(CloudBillingStatus.portalURL.absoluteString, "https://vapor.town/account")
    }

    func testNeutralCopyNamesNoPriceOrPurchase() {
        for text in [CompanionStorePolicy.noAccessMessage, CompanionStorePolicy.signInFooter,
                     VaporClientError.subscriptionRequired(upgradeURL: nil, message: nil).localizedDescription] {
            for banned in ["$", "/mo", "price", "upgrade", "buy", "subscribe", "pricing", "Pro"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(banned), "\(text) contains \(banned)")
            }
        }
    }

    func testDeviceSignInPageAsksVaporTownToHidePricing() throws {
        let url = CompanionStorePolicy.deviceSignInURL(try XCTUnwrap(URL(string: "https://vapor.town/device?code=MMMM-MMMM")))
        XCTAssertEqual(url.absoluteString, "https://vapor.town/device?code=MMMM-MMMM&client=ios")
        let again = CompanionStorePolicy.deviceSignInURL(url)
        XCTAssertEqual(again.absoluteString, url.absoluteString)
        XCTAssertEqual(CompanionStorePolicy.deviceSignInURL(try XCTUnwrap(URL(string: "https://vapor.town/device"))).absoluteString,
                       "https://vapor.town/device?client=ios")
    }

    // MARK: Minimum supported version

    func testMinimumVersionComparison() {
        XCTAssertTrue(CompanionVersion.isBelow("0.14.3", minimum: "0.15.0"))
        XCTAssertTrue(CompanionVersion.isBelow("0.14.3", minimum: "0.14.10"))
        XCTAssertTrue(CompanionVersion.isBelow("0.9", minimum: "0.9.1"))
        XCTAssertTrue(CompanionVersion.isBelow("1.2.3-beta.1", minimum: "v1.2.4"))
        XCTAssertFalse(CompanionVersion.isBelow("0.14.3", minimum: "0.14.3"))
        XCTAssertFalse(CompanionVersion.isBelow("0.14.3", minimum: "0.14"))
        XCTAssertFalse(CompanionVersion.isBelow("0.14.10", minimum: "0.14.9"))
        XCTAssertFalse(CompanionVersion.isBelow("1.0.0", minimum: "0.99.99"))
        for unreadable in ["", "latest", "1..2", "1.x", "-1.0", "1.2.3.4.5"] {
            XCTAssertFalse(CompanionVersion.isBelow("0.1.0", minimum: unreadable), "\(unreadable) never blocks")
            XCTAssertFalse(CompanionVersion.isBelow(unreadable, minimum: "9.0.0"), "\(unreadable) never blocks")
        }
    }

    func testUpdatePolicyRequiresUpdateOnlyBelowMinimum() throws {
        let json = #"{"product":"vapor-ios","channel":"stable","latest":{"version":"0.15.0"},"rolloutPercent":100,"blocked":[],"minSupported":"0.15.0","iosPurchaseLinkEnabled":true}"#
        let policy = try JSONDecoder().decode(CompanionUpdatePolicy.self, from: Data(json.utf8))
        XCTAssertTrue(policy.requiresUpdate(current: "0.14.3"))
        XCTAssertFalse(policy.requiresUpdate(current: "0.15.0"))
        XCTAssertFalse(CompanionUpdatePolicy().requiresUpdate(current: "0.0.1"))
    }

    func testUpdateCheckRequestNamesTheIOSProductWithoutCredentials() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "vpt_secret"))
        let request = try client.buildCompanionUpdateCheckRequest(version: "0.14.3", install: "appstore")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.host, "vapor.town")
        XCTAssertEqual(parts.path, "/api/update/check")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }),
                       ["product": "vapor-ios", "version": "0.14.3", "channel": "stable", "os": "ios",
                        "arch": "aarch64", "install": "appstore"])
    }

    // MARK: Account deletion

    func testDeleteAccountRequestCarriesTheDeviceTokenAndConfirmation() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "vpt_device"))
        let request = try client.buildDeleteCloudAccountRequest(confirmEmail: "fixture@example.test", token: "vpt_device")
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.absoluteString, "https://vapor.town/api/account")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer vpt_device")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(body, ["confirm": "fixture@example.test"])
    }

    func testDeletionRequiresTheAccountEmail() {
        var flow = AccountDeletionFlow()
        XCTAssertNil(flow.submit(), "Nothing sends before the person opens the confirmation")
        flow.begin(accountEmail: "Person@Example.test")
        XCTAssertEqual(flow.phase, .confirming)
        XCTAssertFalse(flow.canSubmit)
        flow.typedEmail = "someone@example.test"
        XCTAssertFalse(flow.canSubmit)
        XCTAssertNil(flow.submit())
        flow.typedEmail = "  person@example.TEST "
        XCTAssertTrue(flow.canSubmit)
        XCTAssertEqual(flow.submit(), "person@example.TEST")
        XCTAssertEqual(flow.phase, .deleting)
        XCTAssertFalse(flow.canSubmit, "One request at a time")
        XCTAssertNil(flow.submit())
        flow.cancel()
        XCTAssertEqual(flow.phase, .deleting, "Cancel waits for the answer")
        flow.finish(error: nil)
        XCTAssertEqual(flow.phase, .deleted)
    }

    func testDeletionFailureAllowsRetryAndExpiredTokenSignsOut() {
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: nil)
        flow.typedEmail = "no-at-sign"
        XCTAssertFalse(flow.canSubmit)
        flow.typedEmail = "person@example.test"
        XCTAssertNotNil(flow.submit())
        flow.finish(error: VaporClientError.httpError(statusCode: 400, message: "Confirmation does not match."))
        XCTAssertEqual(flow.phase, .failed("Confirmation does not match."))
        XCTAssertTrue(flow.canSubmit)
        XCTAssertNotNil(flow.submit())
        flow.finish(error: VaporClientError.unauthorized)
        XCTAssertEqual(flow.phase, .signedOut)
        flow.finish(error: nil)
        XCTAssertEqual(flow.phase, .signedOut, "A late answer changes nothing")
        flow.begin(accountEmail: "a@b.test")
        flow.cancel()
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertEqual(flow.typedEmail, "")
    }

    // MARK: Device token expiry

    func testExpiredDeviceTokenIsTreatedLikeRevocation() {
        let expired = Data(#"{"error":{"code":"DEVICE_TOKEN_EXPIRED","message":"Device token expired."}}"#.utf8)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 401, data: expired), .unauthorized)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 401, data: Data()), .unauthorized)
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: "a@b.test")
        flow.typedEmail = "a@b.test"
        _ = flow.submit()
        flow.finish(error: VaporClient.classifyHTTPError(statusCode: 401, data: expired))
        XCTAssertEqual(flow.phase, .signedOut)
    }

    func testCompanionNeverShowsTheRelayPriceText() throws {
        // The production relay's 402 body, from vaportown apps/web/src/worker.ts.
        let production = Data(#"{"ok":false,"error":{"code":"SUBSCRIPTION_REQUIRED","message":"Vapor Pro ($10/mo) is required for Cloud Relay.","upgradeUrl":"https://vapor.town/pricing"}}"#.utf8)
        guard case .subscriptionRequired(_, let message) = VaporClient.classifyHTTPError(statusCode: 402, data: production) else {
            return XCTFail("402 is a subscription error")
        }
        XCTAssertEqual(message, "Vapor Pro ($10/mo) is required for Cloud Relay.")
        let companion = CompanionStorePolicy.subscriptionRequiredDescription(serverMessage: message, companion: true)
        XCTAssertEqual(companion, CompanionStorePolicy.noAccessMessage)
        XCTAssertFalse(companion.contains("$"))
        XCTAssertEqual(CompanionStorePolicy.subscriptionRequiredDescription(serverMessage: message, companion: false), message,
                       "Vapor for Mac keeps the relay's words")
        XCTAssertEqual(CompanionStorePolicy.subscriptionRequiredDescription(serverMessage: "", companion: false),
                       CompanionStorePolicy.noAccessMessage)
        #if os(iOS)
        XCTAssertEqual(VaporClient.classifyHTTPError(statusCode: 402, data: production).localizedDescription,
                       CompanionStorePolicy.noAccessMessage)
        #else
        XCTAssertFalse(CompanionStorePolicy.isCompanionBuild)
        #endif
    }

    func testAnUnansweredDeleteMakesALaterSignOutSayTheAccountMayBeGone() {
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: "a@b.test")
        flow.typedEmail = "a@b.test"
        _ = flow.submit()
        flow.finish(error: VaporClientError.requestTimedOut(.relay))
        XCTAssertTrue(flow.earlierAttemptUnanswered)
        guard case .failed = flow.phase else { return XCTFail("A timeout can be retried") }
        _ = flow.submit()
        flow.finish(error: VaporClientError.unauthorized)
        XCTAssertEqual(flow.phase, .signedOut)
        XCTAssertEqual(flow.signedOutNotice, AccountDeletionFlow.possiblyDeletedNotice)

        var plain = AccountDeletionFlow()
        plain.begin(accountEmail: "a@b.test")
        plain.typedEmail = "a@b.test"
        _ = plain.submit()
        plain.finish(error: VaporClientError.unauthorized)
        XCTAssertEqual(plain.signedOutNotice, AccountDeletionFlow.signInExpiredNotice)
    }

    func testDeleteFailureTextIsShortAndNeverAPage() {
        var flow = AccountDeletionFlow()
        flow.begin(accountEmail: "a@b.test")
        flow.typedEmail = "a@b.test"
        _ = flow.submit()
        flow.finish(error: VaporClient.classifyHTTPError(statusCode: 502, data: Data("<html><body>Bad gateway</body></html>".utf8)))
        XCTAssertEqual(flow.phase, .failed("vapor.town could not finish the deletion (HTTP 502). Try again later."))
        _ = flow.submit()
        flow.finish(error: VaporClientError.httpError(statusCode: 500, message: String(repeating: "x", count: 500)))
        XCTAssertEqual(flow.phase, .failed("vapor.town could not finish the deletion (HTTP 500). Try again later."))
        XCTAssertFalse(flow.earlierAttemptUnanswered)
    }

    func testRelayPriceTextIsNotTheDefault() {
        let withPrice = Data(#"{"ok":false,"error":{"code":"SUBSCRIPTION_REQUIRED","message":"Vapor Pro ($10/mo) is required for Cloud Relay.","upgradeUrl":"https://vapor.town/pricing"}}"#.utf8)
        guard case .subscriptionRequired(_, let message) = VaporClient.classifyHTTPError(statusCode: 402, data: withPrice) else {
            return XCTFail("402 is a subscription error")
        }
        // The Mac keeps the relay's words; Vapor for iOS replaces them (IOSAccessViews.companionDescription).
        XCTAssertNotNil(message)
        XCTAssertEqual(VaporClientError.subscriptionRequired(upgradeURL: nil, message: nil).localizedDescription,
                       CompanionStorePolicy.noAccessMessage)
    }
}
