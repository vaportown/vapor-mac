// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionPhoneTests: XCTestCase {
    private typealias Service = SessionPhoneAccess
    @MainActor
    private final class Fixture {
        let subject = SessionApprovalSubject(hostID: "studio", taskID: "one", createdAtSecs: 123, sessionID: "shell")
        let view = "g-" + String(repeating: "1", count: 32)
        let row = "r-" + String(repeating: "2", count: 32)
        let expiry = Int(Date().timeIntervalSince1970) + 290
        let grant = "i-" + String(repeating: "3", count: 32)
        var shared = true
        var pending = false
        var active = false
        var online = true
        var here = true
        var lost = false
        var rows = 1
        var swapped = false
        var calls = [String]()
        var phonesRead = 0
        var retireOnLastRemoval = false
        var lostCreation = false

        func phone() throws -> QuestionPhone {
            let list = Data(#"{"ok":true,"devices":[{"id":"mac","name":"Studio","hostId":"studio","kind":"mac"},{"id":"phone","name":"Test phone","kind":"ios"}]}"#.utf8)
            return try XCTUnwrap(QuestionPhone.candidates(list, host: "studio").first)
        }

        func service() -> Service {
            Service(subject: subject, project: "books", title: "Build index", current: { self.here },
                    phones: {
                self.phonesRead += 1
                if !self.online { throw URLError(.notConnectedToInternet) }
                return [try self.phone()]
            }, run: { try self.run($0, $1) }, retireOnLastRemoval: { self.retireOnLastRemoval })
        }

        func run(_ op: Service.Command, _ raw: Data) throws -> Data {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            calls.append(op.args[2...3].joined(separator: " "))
            let locator: [String: Any] = [
                "issuer": "https://vapor.town", "audience": "vapor.sessions.input.v1", "version": 1,
                "host_id": "studio", "device_id": "phone", "grant_id": grant,
                "view_id": view, "row_id": swapped ? "r-" + String(repeating: "5", count: 32) : row,
            ]
            let access: [String: Any] = ["locator": locator, "actions": ["queue"], "expires_at": expiry]
            var reply: [String: Any] = ["applied": true]
            switch op {
            case .selection:
                let selected = body["device_id"] as? String == "phone" && shared
                let links: [[String: Any]] = (0..<(shared ? rows : 0)).map { index in
                    let hex = String(format: "%032x", index)
                    return ["view_id": index == 0 ? view : "g-" + hex, "row_id": index == 0 ? row : "r-" + hex,
                            "device_id": index == 0 ? "phone" : "phone\(index)", "has_other_rows": true]
                }
                reply = ["views": links, "actions": selected ? ["reply", "queue", "steer"] : []]
                if selected { reply["view_id"] = view; reply["row_id"] = row }
                if pending || active { reply["current"] = access.merging(["approved": active]) { _, b in b } }
            case .create:
                let payload: [String: String]
                if retireOnLastRemoval {
                    XCTAssertEqual(Set(body.keys), ["while_shared"])
                    payload = try XCTUnwrap(body["while_shared"] as? [String: String])
                } else {
                    payload = try XCTUnwrap(body as? [String: String])
                }
                XCTAssertEqual(payload, ["device_id": "phone", "host_id": "studio",
                                         "project": "books", "instance_id": "sessions"])
                if lostCreation { throw URLError(.timedOut) }
                reply = ["host_id": "studio", "issuer": "https://vapor.town", "audience": "vapor.sessions.paired.v1",
                         "version": 1, "grant_id": view]
            case .preview:
                XCTAssertNil(body["project_label"])
                reply = ["receipt": "p-" + String(repeating: "4", count: 32),
                         "row": ["id": row, "name": "Build index", "status": "working", "mode": "live"]]
            case .admit:
                XCTAssertEqual(body["grant_id"] as? String, view)
                shared = true
            case .prepare:
                XCTAssertEqual(body["actions"] as? [String], ["queue"])
                pending = true
                reply = access
            case .approve:
                XCTAssertTrue(pending)
                XCTAssertEqual(body["grant_id"] as? String, grant)
                pending = false
                active = true
                if lost { throw URLError(.timedOut) }
            case .revoke:
                active = false
                pending = false
            case .forget:
                XCTAssertFalse(active)
                XCTAssertEqual(body["row_id"] as? String, row)
                XCTAssertEqual(body["grant_id"] as? String, view)
                shared = false
            case .discard:
                XCTAssertFalse(shared)
            }
            return try JSONSerialization.data(withJSONObject: reply)
        }
    }

    func testReadingAndSendingRequireSeparateReviews() async throws {
        let f = Fixture()
        f.shared = false
        let service = f.service()
        let phone = try f.phone()
        let preview = try await service.preview(phone)
        XCTAssertEqual(preview.name, "Build index")
        XCTAssertFalse(f.shared)
        XCTAssertFalse(f.pending)
        try await service.admit(preview)
        XCTAssertTrue(f.shared)
        XCTAssertFalse(f.pending)
        let options = try await service.selection(phone.id)
        let draft = try await service.prepare(phone, link: XCTUnwrap(options.selected), actions: [.queue])
        XCTAssertFalse(f.active)
        let approved = try await service.approve(draft, phone: phone)
        XCTAssertEqual(approved.actions, [.queue])
        let code = try PairedInputLocator.code(for: approved.locator.json)
        XCTAssertEqual(try PairedInputLocator(code: code), draft.locator)
        for text in ["Build index", "books", "shell", "queue", "Test phone"] { XCTAssertFalse(code.contains(text)) }
        try await service.revoke(approved)
        XCTAssertTrue(f.shared)
        XCTAssertFalse(f.active)
    }

    func testLostApprovalUsesSelectionAndNeverApprovesAgain() async throws {
        let f = Fixture()
        f.lost = true
        let service = f.service()
        let phone = try f.phone()
        let options = try await service.selection(phone.id)
        let draft = try await service.prepare(phone, link: XCTUnwrap(options.selected), actions: [.queue])
        do { _ = try await service.approve(draft, phone: phone); XCTFail() } catch URLError.timedOut {}
        let restored = try await service.selection()
        XCTAssertEqual(restored.current?.approved, true)
        XCTAssertEqual(f.calls.filter { $0 == "paired approve" }.count, 1)
    }

    func testOnlyNewViewsUseTheCurrentHostLifetimeAndStaySeparateFromInput() async throws {
        let f = Fixture()
        f.shared = false
        let service = f.service()
        let phone = try f.phone()
        f.retireOnLastRemoval = true
        let preview = try await service.preview(phone)
        XCTAssertFalse(f.shared)
        XCTAssertFalse(f.pending)
        try await service.discard(preview)
        XCTAssertEqual(f.calls.suffix(3), ["view create-paired", "view prepare", "view revoke"])
        // Recheck support at creation time. Legacy views still forget just the selected row.
        f.retireOnLastRemoval = false
        let legacy = try await service.preview(phone)
        try await service.admit(legacy)
        f.retireOnLastRemoval = true
        let views = try await service.selection()
        try await service.forget(XCTUnwrap(views.views.first))
        XCTAssertEqual(f.calls.suffix(2), ["paired selection", "view forget"])
        XCTAssertEqual(f.calls.filter { $0 == "view revoke" }.count, 1)
    }

    func testLostDedicatedCreationReplyNeverRetriesAsAReusableView() async throws {
        let f = Fixture()
        f.shared = false
        f.retireOnLastRemoval = true
        f.lostCreation = true
        do {
            _ = try await f.service().preview(f.phone())
            XCTFail("Unexpected preview after losing the creation reply.")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(f.calls, ["paired selection", "view create-paired"])
    }

    func testChangedSessionOrRowBlocksApproval() async throws {
        for replacement in [true, false] {
            let f = Fixture()
            let service = f.service()
            let phone = try f.phone()
            let options = try await service.selection(phone.id)
            let draft = try await service.prepare(phone, link: XCTUnwrap(options.selected), actions: [.queue])
            f.swapped = replacement
            f.here = replacement
            do { _ = try await service.approve(draft, phone: phone); XCTFail() } catch Service.Problem.changed {}
            XCTAssertFalse(f.calls.contains("paired approve"))
        }
    }

    func testOfflineWithdrawalKeepsOtherRowsWithLargeLocalList() async throws {
        let f = Fixture()
        f.rows = 1024
        f.active = true
        f.online = false
        let service = f.service()
        let json = try f.run(.selection, Data("{}".utf8))
        XCTAssertGreaterThan(json.count, 8192)
        XCTAssertFalse(PortableViewJSON.accepts(json))
        XCTAssertTrue(PortableViewJSON.acceptsLocalSessionSelection(json))
        XCTAssertFalse(PortableViewJSON.acceptsLocalSessionSelection(Data(#"{"views":[],"views":[]}"#.utf8)))
        let access = try await service.selection()
        XCTAssertEqual(access.views.count, 1024)
        try await service.forget(XCTUnwrap(access.views.first))
        XCTAssertEqual(f.calls.suffix(2), ["paired revoke", "view forget"])
        XCTAssertEqual(f.phonesRead, 0)
        XCTAssertFalse(f.calls.contains("view revoke"))
    }
}
