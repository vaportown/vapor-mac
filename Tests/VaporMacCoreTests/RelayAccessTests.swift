// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class RelayAccessTests: XCTestCase {
    private func status(_ json: String) throws -> CloudBillingStatus {
        try JSONDecoder().decode(CloudBillingStatus.self, from: Data(json.utf8))
    }

    // spec[verify identity.hosted.free]
    func testBothServerGenerationsAllowConfirmedAccess() throws {
        XCTAssertTrue(try status(#"{"plan":"pro","active":true}"#).hasRelayAccess)
        XCTAssertTrue(try status(#"{"free":true,"active":true,"subscription_required":false}"#).hasRelayAccess)
        XCTAssertTrue(try status(#"{"plan":"pro","free":true,"active":true,"subscription_required":false}"#).hasRelayAccess)
    }

    func testFreeDoesNotOverrideAnIncompleteOrDeniedReply() throws {
        for json in [
            "{}", #"{"free":true}"#, #"{"free":true,"subscription_required":false}"#,
            #"{"free":true,"plan":"pro","active":true,"subscription_required":true}"#,
            #"{"free":true,"active":false,"subscription_required":false}"#,
            #"{"plan":"other","active":true,"subscription_required":false}"#
        ] {
            XCTAssertFalse(try status(json).hasRelayAccess, json)
        }
        XCTAssertThrowsError(try status(#"{"free":"true","active":true,"subscription_required":false}"#))
    }

    // spec[verify identity.free.no-sales]
    func testLegacyPricingAndUpgradeLinksAreIgnored() throws {
        let legacy = try status(#"{"plan":"pro","active":true,"trialEligible":true,"upgrade_url":"https://example.test","plans":[{"id":"monthly","amountCents":1000}]}"#)
        XCTAssertEqual(legacy, CloudBillingStatus(plan: "pro", active: true))
    }

    // spec[verify identity.hosted.free] spec[verify identity.free.no-sales]
    func testSharedWorkerFixtureConfirmsFreeAccessWithoutATrialOrPrice() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cloud-contract-v1", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let payload = try XCTUnwrap(fixture["billingStatus"] as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: payload)
        let status = try JSONDecoder().decode(CloudBillingStatus.self, from: data)
        XCTAssertTrue(status.hasRelayAccess)
        XCTAssertTrue(status.free)
        XCTAssertFalse(try XCTUnwrap(payload["trialEligible"] as? Bool))
        XCTAssertTrue(try XCTUnwrap(payload["plans"] as? [Any]).isEmpty)
        XCTAssertNil(payload["upgrade_url"])
    }
}
