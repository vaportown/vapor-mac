// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import os
import VaporMacCore
@testable import VaporApp

@MainActor
final class ShareQuestionTests: XCTestCase {
    private static let devices = #"{"ok":true,"devices":[{"kind":"mac","hostId":"studio","id":"mac","name":"Studio"},{"id":"phone","kind":"ios","name":"Test phone"}]}"#
    private let id = "n-" + String(repeating: "a", count: 32)
    private let stamp = "2026-12-17T13:00:00.000Z"

    private func service(
        permission: Data? = nil,
        update: @escaping @Sendable (Data) -> Data = { $0 },
        live: @escaping @Sendable () -> Bool = { true },
        onPhones: @escaping () async throws -> Void = {},
        run: @escaping (String, Data) async throws -> Data
    ) throws -> QuestionSharing {
        let row = Data(#"{"id":"ntf_a","title":"Which time?","session_id":"build","updated":"\#(stamp)"}"#.utf8)
        let item = try JSONDecoder().decode(NotificationFormList.Item.self, from: row)
        let local = permission ?? Data(#"{"id":"ntf_a","session_id":"build","title":"Which time?","state":"open","updated":"\#(stamp)","request":{"answer_path":"mailbox","answer":{"kind":"text"},"actions":[{"id":"reply","label":"Reply"},{"id":"dismiss","label":"Dismiss"},{"id":"open","label":"Open"}]}}"#.utf8)
        let access = NotificationFormAccess(host: "studio", mountID: "local", surface: "mac", receiptKey: { _ in "" },
            show: { _ in
                guard live() else { throw CancellationError() }
                return try JSONDecoder().decode(NotificationFormRecord.self, from: update(local))
            },
            answer: { _, _ in throw CocoaError(.userCancelled) })
        return QuestionSharing(item: item, access: access, phones: { decision, selected in
            if let selected { XCTAssertEqual(selected, "phone") }
            XCTAssertEqual(decision, permission != nil)
            try await onPhones()
            return try QuestionPhone.candidates(Data(Self.devices.utf8), host: "studio")
        }, run: run)
    }

    private func prepared(session: String = "build", phone: String = "phone") -> Data {
        Data(#"""
        {"locator":{"version":1,"issuer":"https://vapor.town","audience":"vapor.notifications.answer.paired.v1",
        "host_id":"studio","device_id":"\#(phone)","grant_id":"\#(id)","notification_id":"ntf_a","seen_updated":"\#(stamp)"},
        "form":{"id":"ntf_a","session_id":"\#(session)","title":"Which time?","state":"open","updated":"\#(stamp)",
        "request":{"answer_path":"mailbox","answer":{"kind":"text"},"actions":[{"id":"reply","label":"Reply","surfaces":["ios"]}]}}}
        """#.utf8)
    }

    func testOnePhoneReviewsTheExactPermissionBeforeAnyApproval() async throws {
        let form = #"""
        {"id":"ntf_a","session_id":"build","title":"Read the build log?","state":"open","updated":"\#(stamp)",
         "request":{"answer_path":"mailbox","answer":{"kind":"approval"},"actions":[
          {"id":"allow_once","label":"Allow once","surfaces":["ios"]},
          {"id":"reject_once","label":"Reject once","surfaces":["ios"]}]}}
        """#
        let prepared = try XCTUnwrap(JSONSerialization.jsonObject(with: prepared()) as? [String: Any])
        for changed in ["unchanged", "prepare", "approve"] {
            let received = OSAllocatedUnfairLock(initialState: false)
            var calls: [String] = []
            let sharing = try service(permission: Data(form.utf8), update: { bytes in
                if changed == "approve", received.withLock({ $0 }) {
                    return Data(form.replacingOccurrences(of: "build log", with: "entire directory").utf8)
                }
                return bytes
            }) { op, data in
                calls.append(op)
                if op == "approve" {
                    received.withLock { $0 = true }
                    return Data(#"{"applied":true}"#.utf8)
                }
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(body["actions"] as? [String], ["allow_once", "reject_once"])
                let sent = changed == "prepare" ? form.replacingOccurrences(of: "build log", with: "entire directory") : form
                return try JSONSerialization.data(withJSONObject: [
                    "locator": try XCTUnwrap(prepared["locator"]),
                    "form": try JSONSerialization.jsonObject(with: Data(sent.utf8)),
                ])
            }
            let phones = try await sharing.candidates()
            let phone = try XCTUnwrap(phones.first)
            if changed == "prepare" {
                do { _ = try await sharing.prepare(phone); XCTFail("Changed permission") } catch {}
                XCTAssertEqual(calls, ["prepare"])
            } else {
                let review = try await sharing.prepare(phone)
                XCTAssertEqual(calls, ["prepare"])
                if changed == "approve" {
                    do { _ = try await sharing.approve(review); XCTFail("Stale permission code") } catch {}
                    XCTAssertEqual(calls, ["prepare", "approve"])
                    continue
                }
                let code = try await sharing.approve(review)
                XCTAssertFalse(code.contains("build log"))
                XCTAssertEqual(calls, ["prepare", "approve"])
            }
        }
    }

    func testOnlyOneApprovedQuestionIsInTheCode() async throws {
        var calls: [String] = []
        let response = prepared()
        let service = try service { op, data in
            calls.append(op)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            if op == "prepare" {
                XCTAssertEqual(body["actions"] as? [String], ["reply"])
                return response
            }
            XCTAssertEqual(body["grant_id"] as? String, self.id)
            return Data(#"{"applied":true}"#.utf8)
        }
        let phones = try await service.candidates()
        let review = try await service.prepare(XCTUnwrap(phones.first))
        XCTAssertEqual(calls, ["prepare"])
        let code = try await service.approve(review)
        XCTAssertFalse(code.contains("Which time?"))
        XCTAssertFalse(code.contains("Reply"))
        XCTAssertEqual(try PairedQuestionLocator(code: code, host: "studio").grant_id, id)
        XCTAssertNotNil(questionCodeImage(code))
        try await service.revoke(id)
        XCTAssertEqual(calls, ["prepare", "approve", "revoke"])
    }

    func testUnfinishedReviewCanBeDiscardedWithNoPhoneConnection() async throws {
        var calls: [String] = []
        let sharing = try service(onPhones: { XCTFail("Offline recovery should not require a connected phone.") }) { op, _ in
            calls.append(op)
            if op == "revoke" { return Data(#"{"applied":true}"#.utf8) }
            return Data(#"""
            {"host_id":"studio","grants":[
             {"grant_id":"\#(self.id)","notification_id":"ntf_a","state":"pending","device_id":"phone"},
             {"grant_id":"n_hidden","notification_id":"ntf_elsewhere","state":"pending","device_id":"other"},
             {"grant_id":"n_expired","notification_id":"ntf_a","state":"revoked","device_id":"old"}]}
            """#.utf8)
        }
        let options = try await sharing.discover()
        XCTAssertTrue(options.phones.isEmpty)
        XCTAssertEqual(options.grants.map(\.id), [id])
        try await sharing.revoke(id)
        XCTAssertEqual(calls, ["grants", "revoke"])
    }

    func testWrongSessionAndWrongDeviceCannotEnterReview() async throws {
        XCTAssertTrue(try QuestionPhone.candidates(Data(Self.devices.utf8), host: "other").isEmpty)
        for response in [prepared(session: "other"), prepared(phone: "another")] {
            let service = try service { op, _ in
                XCTAssertEqual(op, "prepare")
                return response
            }
            let phones = try await service.candidates()
            let phone = try XCTUnwrap(phones.first)
            do {
                _ = try await service.prepare(phone)
                XCTFail("Only the selected request and recipient may be shown.")
            } catch QuestionSharing.Problem.stale {}
        }
    }

    func testLostApprovalResponseChecksGrantsWithoutRepeatingApproval() async throws {
        var calls: [String] = []
        let service = try service { op, _ in
            calls.append(op)
            if op == "prepare" { return self.prepared() }
            if op == "approve" { throw URLError(.timedOut) }
            return Data(#"{"host_id":"studio","grants":[{"grant_id":"\#(self.id)","notification_id":"ntf_a","state":"active","device_id":"phone"}]}"#.utf8)
        }
        let phones = try await service.candidates()
        let review = try await service.prepare(XCTUnwrap(phones.first))
        do { _ = try await service.approve(review); XCTFail("A lost receipt must not show a code.") }
        catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        let grants = try await service.openGrants()
        XCTAssertEqual(grants.map(\.id), [id])
        XCTAssertEqual(calls, ["prepare", "approve", "grants"])
    }

    func testLocalRevocationDoesNotRequireThePhoneOrService() async throws {
        var calls: [String] = []
        let service = try service(onPhones: {
            XCTFail("An approved grant must be revocable offline.")
            throw URLError(.notConnectedToInternet)
        }) { op, _ in
            calls.append(op)
            if op == "revoke" { return Data(#"{"applied":true}"#.utf8) }
            return Data(#"{"host_id":"studio","grants":[{"grant_id":"\#(self.id)","notification_id":"ntf_a","state":"active","device_id":"phone"}]}"#.utf8)
        }
        let options = try await service.discover()
        XCTAssertTrue(options.phones.isEmpty)
        try await service.revoke(XCTUnwrap(options.grants.first).id)
        XCTAssertEqual(calls, ["grants", "revoke"])
    }

    func testChangingTheSessionDuringTheDeviceCheckOrApprovalSuppressesStaleAccess() async throws {
        for duringCheck in [true, false] {
            let current = OSAllocatedUnfairLock(initialState: true)
            var calls: [String] = []
            let service = try service(live: { current.withLock { $0 } }, onPhones: {
                await Task.yield()
                if duringCheck { current.withLock { $0 = false } }
            }) { op, _ in
                calls.append(op)
                if op == "prepare" { return self.prepared() }
                current.withLock { $0 = false }
                return Data(#"{"applied":true}"#.utf8)
            }
            let phone = try XCTUnwrap(QuestionPhone.candidates(Data(Self.devices.utf8), host: "studio").first)
            let review = try await service.prepare(phone)
            do { _ = try await service.approve(review); XCTFail("A different session cannot show this code.") }
            catch is CancellationError {}
            XCTAssertEqual(calls, duringCheck ? ["prepare"] : ["prepare", "approve"])
        }
    }
}
