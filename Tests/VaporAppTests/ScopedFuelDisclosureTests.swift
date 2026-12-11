// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

private actor ModelFixture {
    var operations: [String] = []
    var replaceRecipient = false
    func replace() { replaceRecipient = true }
    func operate(_ host: String, _ op: ScopedFuelDisclosure.Operation, _ data: Data) throws -> Data {
        operations.append(op.rawValue)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(host, "studio")
        let id = try XCTUnwrap(body["request_id"] as? String)
        let object: [String: Any]
        switch op {
        case .prepare:
            XCTAssertEqual(body["project"] as? String, "sample")
            XCTAssertEqual((body["source"] as? [String: String])?["kind"], "reviewed_fuel_mark")
            XCTAssertEqual((body["recipient"] as? [String: String])?["session_id"], "existing")
            XCTAssertNil(body["line"])
            object = ["request_id":id,"receipt":"p-" + String(repeating:"1", count:32),"expires_at":2_000_000_000,
                      "destination":["task_id": replaceRecipient ? "other" : "existing", "provider":"codex", "model":"synthetic", "payer":"fixture"],
                      "line":"Vapor: UTC [1800000000,1800000100) 455000 microfuel (1 priced, 0 unpriced)"]
        case .confirm:
            XCTAssertEqual(body["operation"] as? String, "disclose_to_existing_model")
            XCTAssertEqual(Set(body.keys), ["host_id", "request_id", "receipt", "operation"])
            throw URLError(.networkConnectionLost)
        case .status: object = ["request_id":id,"phase":"delivered"]
        case .cancel: object = ["request_id":id,"phase":"refused"]
        }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

@MainActor
final class ScopedFuelDisclosureTests: XCTestCase {
    func testMatchedRecipientAndLineSeparatePreparationFromConfirmationAndReceipt() async throws {
        let hex = String(repeating: "a", count: 32)
        let source = try ScopedFuelSource(host: "studio", grant: "f-" + hex)
        let wire: [String: Any] = ["window":["start_secs":1800000000, "buckets":1,"bucket_secs":100], "marks":[["id":"m-"+hex,"revision":"v-"+hex,
            "start_secs":1800000000,"measured_microfuel":"455000","measured_passes":1,"unpriced_passes":0]]]
        let point = try XCTUnwrap(ScopedFuelSeries(canonical: JSONSerialization.data(withJSONObject: wire)).marks.first)
        let request = try XCTUnwrap(ScopedFuelDisclosure.Request(source: source, mark: point, project:"sample",session:"existing"))
        let owner = ModelFixture()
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
}
