// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class RegistryReviewTests: XCTestCase {
    private let permissions: [String: JSONValue] = [
        "storage": false, "facets_read": ["status"], "facets_write": [],
        "ml": [], "network": ["api.example"], "ui_slots": []
    ]
    private let added: [String: JSONValue] = [
        "added_storage": false, "added_facets_read": [], "added_facets_write": [],
        "added_ml": [], "added_network": ["api.example"], "added_ui_slots": []
    ]

    func testPackageChangesPointBackToReview() {
        XCTAssertEqual(RegistryError.mismatchedPackage.errorDescription,
                       "The package changed. Review the latest version.")
    }

    func testUpgradeShowsAddedAndPreviouslyGrantedAccess() throws {
        let preview = RegistryPreview(id: "review", version: "2", publisher: "publisher", sha256: "digest",
                                      requestedPermissions: permissions, addedPermissions: added, approvalToken: "exact")
        let grants = try preview.grants()
        XCTAssertEqual(grants.filter(\.added).map(\.scope), ["api.example"])
        XCTAssertEqual(grants.filter { !$0.added }.map(\.scope), ["status"])
        let changed = RegistryPackage(id: "review", version: "2", publisher: "other", sha256: "digest", bytes: 100)
        XCTAssertFalse(changed.matches(preview))
    }

    func testAnUnknownOrContradictoryCapabilityCannotBeApproved() {
        var unknown = permissions
        unknown["new_capability"] = true
        var invalid = added
        invalid["added_network"] = ["another.example"]
        for (request, diff) in [(unknown, added), (permissions, invalid)] {
            let preview = RegistryPreview(id: "review", version: "2", publisher: "publisher", sha256: "digest",
                                          requestedPermissions: request, addedPermissions: diff, approvalToken: "exact")
            XCTAssertThrowsError(try preview.grants())
        }
    }
}
