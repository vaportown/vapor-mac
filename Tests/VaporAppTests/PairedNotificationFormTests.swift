// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore
@testable import VaporUI

private let stamp = "2026-12-11T00:00:00.000Z"
private let requestID = "ntf_fixture2"

private func locator(device: String = "fixture-iphone") throws -> PairedNotificationLocator {
    let json: [String: Any] = [
        "version": 1, "issuer": "https://vapor.town", "audience": "vapor.notifications.answer.paired.v1",
        "host_id": "fixture-host", "device_id": device, "grant_id": "n-" + String(repeating: "a", count: 32),
        "notification_id": requestID, "seen_updated": stamp
    ]
    return try PairedNotificationLocator.read(JSONSerialization.data(withJSONObject: json))
}

private actor DeviceFixture {
    var formID = requestID
    var disposition = "not_applied"
    var loseReply = true
    private(set) var sent: [String] = []
    private(set) var reads = 0

    func show() throws -> Data {
        reads += 1
        let form: [String: Any] = [
            "id": formID, "title": "Choose a synthetic target", "session_id": "existing-fixture",
            "mission_id": "fixture-mission", "updated": stamp, "state": "open",
            "request": ["answer_path": "mailbox", "actions": [["id":"choose", "label":"Choose", "surfaces":["ios"]]],
                        "answer": ["kind":"choice", "options":["Storage","Renderer"]]]
        ]
        return try JSONSerialization.data(withJSONObject: form, options: [.sortedKeys])
    }
    func reply(_ bytes: Data) throws -> Data {
        let input = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        let id = try XCTUnwrap(input?["request_id"] as? String)
        sent.append(id)
        if loseReply { throw URLError(.networkConnectionLost) }
        disposition = "applied"
        return try status(id)
    }
    func status(_ id: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["request_id": id, "disposition": disposition])
    }
    func setResult(_ result: String, lose: Bool = false) {
        disposition = result
        loseReply = lose
    }
    func replaceSource() { formID = "ntf_another" }
}

@MainActor
private final class StoredReceipt {
    var id: String?
    func access(_ host: DeviceFixture, principal: String = "device-signin") throws -> PairedNotificationAccess {
        try PairedNotificationAccess(locator: locator(), principalWitness: principal, receiptKey: { bytes in
            // This fixture needs two deterministic, distinct valid receipt IDs.
            let input = String(decoding: bytes, as: UTF8.self)
            return String(repeating: input.contains("Renderer") ? "e" : "d", count: 32)
        }, readForm: { try await host.show() }, sendAnswer: { try await host.reply($0) },
           readStatus: { try await host.status($0) }, remembered: { self.id }, remember: { self.id = $0 })
    }
}

@MainActor
final class PairedNotificationFormTests: XCTestCase {
    func testReconnectOnlyChecksDispositionAndRequiresOriginalReenteredAnswer() async throws {
        let host = DeviceFixture()
        let store = StoredReceipt()
        let access = try store.access(host)
        let screen = PairedNotificationDisplay()
        await screen.open(access)
        let first = try XCTUnwrap(NotificationFormSubmission(record: XCTUnwrap(screen.form), subject: access.subject,
                                                            action: "choose", value: .single("Storage")))
        let before = await host.sent
        XCTAssertTrue(before.isEmpty)
        await screen.submit(first, access: access)
        XCTAssertEqual(screen.phase, .receipt(.outcomeUnknown))
        XCTAssertNil(screen.form)
        XCTAssertEqual(store.id, first.request_id)

        let relaunched = PairedNotificationDisplay()
        await relaunched.open(access)
        XCTAssertEqual(relaunched.phase, .receipt(.notApplied))
        XCTAssertNil(relaunched.form)
        await relaunched.reviewAgain(access)
        let newForm = try XCTUnwrap(relaunched.form)
        let other = try XCTUnwrap(NotificationFormSubmission(record: newForm, subject: access.subject,
                                                            action: "choose", value: .single("Renderer")))
        await relaunched.submit(other, access: access)
        XCTAssertTrue(relaunched.differentAnswer)
        let afterReview = await host.sent
        XCTAssertEqual(afterReview, [first.request_id])

        await host.setResult("not_applied")
        await relaunched.submit(first, access: access)
        XCTAssertEqual(relaunched.phase, .receipt(.applied))
        XCTAssertNil(relaunched.form)
        let settled = await host.sent
        XCTAssertEqual(settled, [first.request_id, first.request_id])
    }

    func testAnotherAnswerAndScopeWithdrawalOnlyReturnAContentFreeDisposition() async throws {
        let host = DeviceFixture()
        let store = StoredReceipt()
        let access = try store.access(host)
        store.id = String(repeating: "d", count: 32)
        await host.setResult("already_resolved_elsewhere")
        let screen = PairedNotificationDisplay()
        await screen.open(access)
        XCTAssertEqual(screen.phase, .receipt(.alreadyResolvedElsewhere))
        XCTAssertNil(screen.form)
        await screen.reviewAgain(access)
        let reads = await host.reads
        XCTAssertEqual(reads, 0)
        await host.setResult("unavailable")
        await screen.open(access)
        XCTAssertNil(screen.receiptID)
        XCTAssertNil(screen.shown)
        store.id = nil
        await host.replaceSource()
        await screen.open(access)
        XCTAssertEqual(screen.phase, .unavailable)
        XCTAssertNil(screen.shown)
        let sent = await host.sent
        XCTAssertTrue(sent.isEmpty)
        XCTAssertThrowsError(try locator(device: "phone/other"))
        XCTAssertNotEqual(access.subject.mountID, try store.access(host, principal: "different-signin").subject.mountID)
    }
}
