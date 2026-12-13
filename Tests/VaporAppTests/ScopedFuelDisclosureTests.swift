// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporApp
@testable import VaporMacCore
@testable import VaporUI

actor FuelDisclosureFixture {
    var operations: [String] = []
    var requests: [String] = []
    private let expiresAt: UInt64
    private var replies: [String]
    init(expiresAt: UInt64 = 2_000_000_000, replies: [String] = []) {
        self.expiresAt = expiresAt
        self.replies = replies
    }
    var replaceRecipient = false
    func replace() { replaceRecipient = true }
    func operate(_ host: String, _ op: ScopedFuelDisclosure.Operation, _ data: Data) throws -> Data {
        operations.append(op.rawValue)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(host, "studio")
        let id = try XCTUnwrap(body["request_id"] as? String)
        requests.append(id)
        let object: [String: Any]
        switch op {
        case .prepare:
            XCTAssertEqual(body["project"] as? String, "sample")
            XCTAssertEqual((body["source"] as? [String: String])?["kind"], "reviewed_fuel_mark")
            XCTAssertEqual((body["recipient"] as? [String: String])?["session_id"], "existing")
            XCTAssertNil(body["line"])
            object = ["request_id":id,"receipt":"p-" + String(repeating:"1", count:32),"expires_at":expiresAt,
                      "destination":["task_id": replaceRecipient ? "other" : "existing", "provider":"codex", "model":"synthetic", "payer":"fixture"],
                      "line":"Vapor: UTC [1800000000,1800000100) 455000 microfuel (1 priced, 0 unpriced)"]
        case .confirm:
            XCTAssertEqual(body["operation"] as? String, "disclose_to_existing_model")
            XCTAssertEqual(Set(body.keys), ["host_id", "request_id", "receipt", "operation"])
            throw URLError(.networkConnectionLost)
        case .status:
            XCTAssertEqual(Set(body.keys), ["host_id", "request_id"])
            let reply = replies.isEmpty ? "delivered" : replies.removeFirst()
            object = ["request_id": reply == "substituted" ? "another" : id,
                      "phase": reply == "substituted" ? "delivered" : reply]
        case .cancel: object = ["request_id":id,"phase":"refused"]
        }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

@MainActor
final class ScopedFuelDisclosureTests: XCTestCase {
    // spec[verify ui.selection.exact-source]
    func testDisclosureChecksTheLocalPersonAndMatchingHostBeforeSuggestingAnUpdate() async {
        let feature = "selection-fuel-mark-disclosure-v1"
        let cases: [(DaemonFeatures?, ScopedFuelDisclosure.Availability)] = [
            (nil, .unavailable),
            (.init(version: nil, features: [feature]), .unavailable),
            (.init(version: nil, features: [feature], host: "other"), .unavailable),
            (.init(version: "0.7.25", features: [], host: "studio-\u{212a}"), .unavailable),
            (.init(version: "0.7.25", features: [], host: "studio-K"), .update),
            (.init(version: nil, features: [feature], host: "studio-K"), .available)
        ]
        for (features, expected) in cases {
            let result = await ScopedSessionsWindowContent.modelAvailability(
                on: "studio-K", requirePerson: {}, fetch: { features })
            XCTAssertEqual(result, expected)
        }
        for marker in ["VAPOR_TASK_ID", "VAPOR_SESSION_ID", "VAPOR_ACCOUNT_ID", "VAPOR_SESSION_TOKEN"] {
            let result = await ScopedSessionsWindowContent.modelAvailability(
                on: "studio-K", requirePerson: { try CloudHostLinker.requirePerson { $0 == marker } },
                fetch: { XCTFail("A managed session cannot open the form"); return nil })
            XCTAssertEqual(result, .unavailable)
        }
        let failed = await ScopedSessionsWindowContent.modelAvailability(
            on: "studio-K", requirePerson: {}, fetch: { throw ScopedSessionsReaderError.unavailable })
        XCTAssertEqual(failed, .unavailable)
    }

    func testMatchedRecipientAndLineSeparatePreparationFromConfirmationAndReceipt() async throws {
        let hex = String(repeating: "a", count: 32)
        let source = try ScopedFuelSource(host: "studio", grant: "f-" + hex)
        let wire: [String: Any] = ["window":["start_secs":1800000000, "buckets":1,"bucket_secs":100], "marks":[["id":"m-"+hex,"revision":"v-"+hex,
            "start_secs":1800000000,"measured_microfuel":"455000","measured_passes":1,"unpriced_passes":0]]]
        let point = try XCTUnwrap(ScopedFuelSeries(canonical: JSONSerialization.data(withJSONObject: wire)).marks.first)
        let request = try XCTUnwrap(ScopedFuelDisclosure.Request(source: source, mark: point, project:"sample",session:"existing"))
        let owner = FuelDisclosureFixture()
        let actor = ScopedFuelDisclosure { try await owner.operate($0,$1,$2) }
        let preview = try await actor.prepare(request)
        XCTAssertTrue(preview.line.contains("455000 microfuel"))
        var calls = await owner.operations
        XCTAssertEqual(calls, ["prepare"])
        let expired = await actor.confirm(request, preview: preview, now: Date(timeIntervalSince1970: 2_000_000_000))
        XCTAssertEqual(expired, .expired)
        calls = await owner.operations
        XCTAssertEqual(calls, ["prepare"])
        let dropped = await actor.confirm(request, preview: preview, now: Date(timeIntervalSince1970: 1_900_000_000))
        XCTAssertEqual(dropped, .unconfirmed)
        let phase = try await actor.status(request)
        XCTAssertEqual(phase, .delivered)
        calls = await owner.operations
        XCTAssertEqual(calls, ["prepare", "confirm", "status"])
        await owner.replace()
        do { _ = try await actor.prepare(request); XCTFail("Substituted recipient") } catch {}
    }

    func testAnUnconfirmedSendSurvivesAChangedPointAndWithdrawalWithoutReplay() async throws {
        let owner = FuelDisclosureFixture(expiresAt: 4_000_000_000, replies: ["substituted", "queued"])
        let access = ScopedFuelDisclosure { try await owner.operate($0, $1, $2) }
        let source = try ScopedFuelSource(host: "studio", grant: "f-" + String(repeating: "a", count: 32))
        let marks = [0, 1].map { i -> [String: Any] in
            let key = String(repeating: String(i), count: 32)
            return ["id": "m-" + key, "revision": "v-" + key, "start_secs": 1_800_000_000 + 100 * i,
                    "measured_microfuel": "455000", "measured_passes": 1, "unpriced_passes": 0]
        }
        let bytes = try JSONSerialization.data(withJSONObject: [
            "window": ["start_secs": 1_800_000_000, "buckets": 2, "bucket_secs": 100], "marks": marks])
        let chart = ScopedFuelDisplay()
        await chart.read(ScopedFuelReader(source: source) { bytes })
        let point = try XCTUnwrap(chart.series?.marks.first)
        let other = try XCTUnwrap(chart.series?.marks.last)
        chart.select(point)
        let request = try XCTUnwrap(ScopedFuelDisclosure.Request(source: source, mark: point, project: "sample", session: "existing"))
        let preview = try await access.prepare(request)

        let changed = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "455000", with: "456000").utf8)
        await chart.read(ScopedFuelReader(source: source) { changed })
        XCTAssertNil(chart.submit(.send(preview), request: request, through: access))
        await chart.read(ScopedFuelReader(source: source) { bytes })
        chart.select(other)
        XCTAssertNil(chart.submit(.send(preview), request: request, through: access))
        chart.select(point)
        let submission = try XCTUnwrap(chart.submit(.send(preview), request: request, through: access))
        XCTAssertNil(chart.submit(.send(preview), request: request, through: access))
        chart.select(other)
        await submission.value
        let receipt = try XCTUnwrap(chart.delivery?.receipt)
        XCTAssertEqual(receipt.id, request.id)
        XCTAssertEqual(chart.delivery?.outcome, .unconfirmed)
        XCTAssertEqual(chart.selectedPoint, other)
        chart.select(point)
        XCTAssertNil(chart.submit(.send(preview), request: request, through: access))

        await chart.read(ScopedFuelReader(source: source) { throw ScopedSessionsReaderError.unavailable })
        XCTAssertNil(chart.selectedPoint)
        XCTAssertNil(chart.series)
        let replacement = ScopedFuelDisclosure { _, _, _ in
            XCTFail("A different capability cannot read the receipt")
            throw ScopedSessionsReaderError.unavailable
        }
        XCTAssertNil(chart.check(receipt, through: replacement))
        let lookup = try XCTUnwrap(chart.check(receipt, through: access))
        XCTAssertNil(chart.check(receipt, through: access))
        chart.dismiss(receipt)
        await lookup.value
        XCTAssertEqual(chart.delivery?.outcome, .unconfirmed)
        let next = try XCTUnwrap(chart.check(receipt, through: access))
        await next.value
        XCTAssertEqual(chart.delivery?.outcome, .received(.queued))
        chart.stop()
        let final = try XCTUnwrap(chart.check(receipt, through: access))
        await final.value
        XCTAssertEqual(chart.delivery?.outcome, .received(.delivered))
        chart.dismiss(receipt)
        XCTAssertNil(chart.delivery)
        XCTAssertNil(chart.check(receipt, through: access))
        let operations = await owner.operations
        let requests = await owner.requests
        XCTAssertEqual(operations, ["prepare", "confirm", "status", "status", "status"])
        XCTAssertEqual(requests, Array(repeating: request.id, count: 5))
    }
}
