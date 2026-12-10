// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

/// The Mac upgrade copy takes every amount from `GET /api/billing/status` and names none without it.
final class BillingPriceTests: XCTestCase {
    private func status(_ json: String) throws -> CloudBillingStatus {
        try JSONDecoder().decode(CloudBillingStatus.self, from: Data(json.utf8))
    }

    private let bothPlans = """
    [{"id":"monthly","interval":"month","amountCents":1000,"currency":"usd"},
     {"id":"annual","interval":"year","amountCents":10000,"currency":"usd"}]
    """

    func testNoStatusNamesNoAmountOrTrial() {
        let title = CloudBillingStatus.upgradeTitle(for: nil)
        let message = CloudBillingStatus.upgradeMessage(for: nil)
        XCTAssertEqual(title, "Upgrade to Vapor Pro")
        for text in [title, message] {
            XCTAssertFalse(text.contains("$"), text)
            XCTAssertFalse(text.contains("trial"), text)
            XCTAssertFalse(text.contains("30"), text)
        }
    }

    func testStatusWithoutPlansNamesNoAmount() throws {
        let billing = try status(#"{"plan":"free","active":false,"priceMonthlyUsd":null}"#)
        XCTAssertNil(billing.priceSummary)
        XCTAssertEqual(CloudBillingStatus.upgradeTitle(for: billing), "Upgrade to Vapor Pro")
        XCTAssertEqual(CloudBillingStatus.upgradeMessage(for: billing), CloudBillingStatus.upgradePitch)
    }

    func testLegacyPriceMonthlyUsdIsIgnored() throws {
        // Only Stripe-backed `plans` carry prices; the legacy field never becomes copy.
        let billing = try status(#"{"plan":"free","active":false,"priceMonthlyUsd":10}"#)
        XCTAssertFalse(CloudBillingStatus.upgradeTitle(for: billing).contains("$"))
    }

    func testMonthlyAndAnnualPricesComeFromStatus() throws {
        let billing = try status(#"{"plan":"free","active":false,"trialEligible":false,"plans":\#(bothPlans)}"#)
        XCTAssertEqual(billing.priceSummary, "$10/mo or $100/yr")
        XCTAssertEqual(billing.upgradeTitle, "Upgrade for $10/mo")
        XCTAssertEqual(CloudBillingStatus.upgradeMessage(for: billing),
                       "Vapor Pro unlocks Cloud Relay & iOS push alerts. $10/mo or $100/yr.")
    }

    func testChangedStripePricesFlowThrough() throws {
        let plans = """
        [{"id":"annual","interval":"year","amountCents":12000,"currency":"usd"},
         {"id":"monthly","interval":"month","amountCents":1250,"currency":"usd"}]
        """
        let billing = try status(#"{"plan":"free","active":false,"plans":\#(plans)}"#)
        XCTAssertEqual(billing.priceSummary, "$12.50/mo or $120/yr")
        XCTAssertEqual(billing.upgradeTitle, "Upgrade for $12.50/mo")
    }

    func testAnnualOnly() throws {
        let plans = #"[{"id":"annual","interval":"year","amountCents":10000,"currency":"usd"}]"#
        let billing = try status(#"{"plan":"free","active":false,"plans":\#(plans)}"#)
        XCTAssertEqual(billing.upgradeTitle, "Upgrade for $100/yr")
    }

    func testTrialOnlyWhenEligible() throws {
        let eligible = try status(#"{"plan":"free","active":false,"trialEligible":true,"plans":\#(bothPlans)}"#)
        XCTAssertEqual(eligible.upgradeTitle, "Start 30-day free trial")
        XCTAssertEqual(CloudBillingStatus.upgradeMessage(for: eligible),
                       "Vapor Pro unlocks Cloud Relay & iOS push alerts. Free for 30 days, then $10/mo or $100/yr.")

        let eligibleNoPrices = try status(#"{"plan":"free","active":false,"trialEligible":true}"#)
        XCTAssertEqual(CloudBillingStatus.upgradeMessage(for: eligibleNoPrices),
                       "Vapor Pro unlocks Cloud Relay & iOS push alerts. Free for 30 days.")

        let ineligible = try status(#"{"plan":"free","active":false,"trialEligible":false,"plans":\#(bothPlans)}"#)
        for text in [ineligible.upgradeTitle, CloudBillingStatus.upgradeMessage(for: ineligible)] {
            XCTAssertFalse(text.lowercased().contains("trial"), text)
            XCTAssertFalse(text.contains("30 days"), text)
        }
    }

    func testSharedContractFixtureCarriesStripePlans() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cloud-contract-v1", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(fixture["billingStatus"]))
        let billing = try JSONDecoder().decode(CloudBillingStatus.self, from: data)
        XCTAssertTrue(billing.trialEligible)
        XCTAssertEqual(billing.plans.first?.formatted, "$10/mo")
    }
}
