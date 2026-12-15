// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
@testable import VaporMacCore
@testable import VaporUI
import XCTest

final class RegistryListingTests: XCTestCase {
    private let first = RegistryPackage(id: "sample", version: "1", publisher: String(repeating: "b", count: 64),
                                        sha256: String(repeating: "c", count: 64), bytes: 38)
    private let second = RegistryPackage(id: "sample", version: "1", publisher: String(repeating: "b", count: 64),
                                         sha256: String(repeating: "d", count: 64), bytes: 39)

    func testOnlyBrowseStartsListingAndItPausesOutsideTheList() throws {
        var list = RegistryListing()
        XCTAssertNil(list.request(active: true, connected: true, reviewing: false))
        list.browse()
        let opened = try XCTUnwrap(list.request(active: true, connected: true, reviewing: false))
        XCTAssertNil(list.request(active: false, connected: true, reviewing: false))
        XCTAssertNil(list.request(active: true, connected: false, reviewing: false))
        XCTAssertNil(list.request(active: true, connected: true, reviewing: true))
        list.receive([first], for: opened)
        XCTAssertEqual(list.packages, [first])
        list.receive([second], for: opened)
        XCTAssertEqual(list.packages, [second])
    }

    func testAReadCannotReplaceThePackageDuringReviewOrAfterRetry() throws {
        var list = RegistryListing()
        list.browse()
        let opened = try XCTUnwrap(list.request(active: true, connected: true, reviewing: false))
        list.receive([first], for: opened)
        XCTAssertFalse(list.beginReview(second))
        XCTAssertTrue(list.beginReview(first))
        list.receive([second], for: opened)
        XCTAssertEqual(list.packages, [first])
        let returned = try XCTUnwrap(list.request(active: true, connected: true, reviewing: false))
        XCTAssertNotEqual(opened, returned)
        list.receive(nil, problem: "Offline", for: returned)
        XCTAssertEqual(list.packages, [first])
        XCTAssertEqual(list.problem, "Offline")
        list.browse()
        let retry = try XCTUnwrap(list.request(active: true, connected: true, reviewing: false))
        list.receive([second], for: retry)
        list.receive([], problem: "Late", for: returned)
        XCTAssertNil(list.problem)
        XCTAssertEqual(list.packages, [second])
    }

    func testLocallyAvailablePackagesSurviveAnUnavailableRemoteCatalog() throws {
        var list = RegistryListing()
        list.browse()
        let key = try XCTUnwrap(list.request(active: true, connected: true, reviewing: false))
        list.receive([first], problem: "Offline", for: key)
        XCTAssertEqual(list.packages, [first])
        XCTAssertNotNil(list.problem)
        list.receive([first, second], for: key)
        XCTAssertEqual(list.packages, [first, second])
        XCTAssertNil(list.problem)
    }
}
