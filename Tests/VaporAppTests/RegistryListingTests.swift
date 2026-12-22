// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Combine
import Foundation
import Observation
import os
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

// The fixture never sends an install to a running daemon.
private final class RegistryInstallFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, request.httpMethod == "POST", url.path == "/v1/registry/install",
              let response = HTTPURLResponse(url: url, statusCode: url.query == "host_id=denied" ? 403 : 200,
                                             httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.receipt.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static let receipt = #"""
    {"id":"sample/card","version":"2","publisher":"sample","sha256":"updated","approval_token":"reviewed",
     "requested_permissions":{"storage":false,"facets_read":[],"facets_write":[],"network":[],"ml":[],"ui_slots":[]},
     "added_permissions":{"added_storage":false,"added_facets_read":[],"added_facets_write":[],"added_network":[],"added_ml":[],"added_ui_slots":[]}}
    """#
}

extension RegistryListingTests {
    // spec[verify plugin.region.compose-data]
    @MainActor func testOnlyVerifiedLocalInstallRetiresAnOpenCardAndItsPendingRead() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RegistryInstallFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let mode = RelayConnectionMode.local(.defaultLocal)
        let local = VaporClient(mode: mode, session: session)
        let other = RelayConnectionMode.local(try XCTUnwrap(DaemonEndpoint.parse("http://localhost:8855")))
        let relay = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://fixture.invalid")!, token: "fixture")
        let record = VaporTask(id: "proof", prompt: "Review", title: "Check", provider: .codex, cwd: "/fixture",
                               project: "studio", rexSession: "test", state: .idle, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
        let slot = VaporSlotId.sessionDetailBodyCards
        let old = await VaporSessionSlotProjection.resolve(tasks: [record], hostId: nil, remote: false,
                                                           runtime: VaporAppCoreBridge()) { _, _, _ in
            ["proof": [slot.rawValue: ["kind": "action_button", "id": "session.open", "label": "View proof"]]]
        }
        let input = SessionSlotLoader.Input(records: [record], mode: mode, host: nil)
        let publication = SessionSlotLoader.Publication()
        let request = publication.currentRequest(input)
        let ticket = try XCTUnwrap(publication.startCurrent(request)).ticket
        let live = publication.presented(request)
        publication.publish(old, ticket: ticket)
        let shown = live.node(slot, task: record)
        XCTAssertNotEqual(shown, .defaultSlot)
        let revision = live.actionRevision(slot, task: record)
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            let current = publication.currentRequest(input)
            _ = publication.presented(current).node(slot, task: record)
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let notices = NotificationCenter()
        let subscription = SessionSlotLoader.grantChanges(for: mode, notifications: notices).sink {
            publication.grantsChanged(for: input)
        }
        defer { subscription.cancel() }
        func review(_ digest: String) throws -> RegistryPreview {
            let bytes = RegistryInstallFixture.receipt.replacingOccurrences(of: "updated", with: digest)
            return try JSONDecoder().decode(RegistryPreview.self, from: Data(bytes.utf8))
        }
        let reviewed = try review("updated")
        do {
            try await HostExtensionInstall.install(reviewed, client: local, hostId: "denied")
            XCTFail("Denied approval succeeded")
        } catch VaporClientError.httpError(let status, _) { XCTAssertEqual(status, 403) }
        do {
            try await HostExtensionInstall.install(review("stale"), client: local, hostId: nil)
            XCTFail("Changed package succeeded")
        } catch RegistryError.mismatchedPackage {}
        for remote in [other, relay] {
            try await HostExtensionInstall.install(reviewed, client: VaporClient(mode: remote, session: session), hostId: "studio")
        }
        XCTAssertEqual(publication.currentRequest(input), request)
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        XCTAssertEqual(live.actionRevision(slot, task: record), revision)
        XCTAssertEqual(live.node(slot, task: record), shown)

        // A queued action and a reply can both arrive before the next SwiftUI task starts.
        try await HostExtensionInstall.install(reviewed, client: local, hostId: nil)
        XCTAssertNotEqual(live.actionRevision(slot, task: record), revision)
        XCTAssertEqual(invalidations.withLock { $0 }, 1)
        publication.publish(old, ticket: ticket)
        XCTAssertEqual(live.node(slot, task: record), .defaultSlot)
        let replacement = publication.currentRequest(input)
        XCTAssertEqual(replacement.grants, request.grants + 1)
        let next = try XCTUnwrap(publication.startCurrent(replacement)).ticket
        let card = publication.presented(replacement)
        XCTAssertNil(publication.startCurrent(request))
        publication.publish(old, ticket: ticket)
        XCTAssertEqual(card.node(slot, task: record), .defaultSlot)
        publication.publish(old, ticket: next)
        XCTAssertEqual(card.node(slot, task: record), shown)
        XCTAssertEqual(live.node(slot, task: record), .defaultSlot)

        notices.post(name: .vaporDeviceExtensionsChanged, object: nil)
        XCTAssertEqual(publication.currentRequest(input).grants, replacement.grants + 1)
        XCTAssertNil(publication.startCurrent(replacement))
        publication.publish(old, ticket: next)
        XCTAssertEqual(card.node(slot, task: record), .defaultSlot)
    }
}
