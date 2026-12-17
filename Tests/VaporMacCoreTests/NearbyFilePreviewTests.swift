// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class NearbyFilePreviewTests: XCTestCase, @unchecked Sendable {
    let file = "f_" + String(repeating: "a", count: 26)
    let subject = FieldSubject(kind: .session, id: "row", host: "mac", project: "project")
    let visit = UUID()
    let text = Data("hello".utf8)
    let digest = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"

    private var selection: NearbyFilePreview.Selection {
        NearbyFilePreview.Selection(file: file, mime: "text/plain", bytes: text.count, sha256: digest)!
    }

    func testPersonCommandBindsTheExactSessionAndLibraryRecordWithoutOtherContent() throws {
        let row = TaskRecord(id: "row", prompt: "private", title: "", provider: .codex,
                             cwd: "", project: "project", rexSession: "", sessionId: "wrapper", state: .working,
                             headline: "", createdAtSecs: 5, updatedAtSecs: 6, hostId: "mac")
        let bytes = try selection.command(for: row, index: nil)
        let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(request.keys), ["host", "task", "session", "provider", "created_at_secs", "file", "sha256", "mime", "bytes"])
        XCTAssertEqual(request["task"] as? String, "row")
        XCTAssertEqual(request["host"] as? String, "mac")
        XCTAssertEqual(request["file"] as? String, file)
        XCTAssertEqual(request["session"] as? String, "wrapper")
        XCTAssertEqual(request["mime"] as? String, "text/plain")
        XCTAssertEqual(request["sha256"] as? String, digest)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private"))
        let data = try selection.command(for: row, index: 0)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["index"] as? Int, 0)
        XCTAssertThrowsError(try selection.command(for: row, index: 1))
        XCTAssertThrowsError(try selection.command(for: row, index: -1))
        XCTAssertNil(NearbyFilePreview.Selection(file: "/tmp/a", mime: "text/plain", bytes: 1, sha256: digest))
        XCTAssertNil(NearbyFilePreview.Selection(file: file, mime: "text/html", bytes: 1, sha256: digest))
        XCTAssertNil(NearbyFilePreview.Selection(file: file, mime: "image/png", bytes: 4_194_305, sha256: digest))
    }

    @MainActor func testOnlyOneFileAndRecheckAccessEvenAfterTheLastBlock() async throws {
        @MainActor final class Calls {
            var queries: [Int?] = []
            var denied = false
        }
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        let calls = Calls()
        host.attach(visit, subject: subject) { _, index in
            calls.queries.append(index)
            if calls.denied { throw CancellationError() }
            return index == nil ? Data() : self.text
        }
        XCTAssertNil(host.offer)
        XCTAssertTrue(calls.queries.isEmpty)
        let other = FieldSubject(kind: .session, id: "row", host: "other", project: "project")
        do {
            _ = try await host.approve(selection, subject: other, visit: visit)
            XCTFail("A different host was authorized.")
        } catch {}
        XCTAssertTrue(calls.queries.isEmpty)
        let consent = try await host.approve(selection, subject: subject, visit: visit)
        let envelope = try JSONEncoder().encode(consent)
        XCTAssertFalse(String(decoding: envelope, as: UTF8.self).contains(file))
        phone.update(try JSONDecoder().decode(NearbyFilePreview.Offer.self, from: envelope))
        XCTAssertNil(phone.request)
        XCTAssertNil(phone.content)
        phone.open()
        let request = try XCTUnwrap(phone.request)
        XCTAssertFalse(NearbyReading.Offer.isArticle(request))
        let wrong = await host.frame(request, visit: UUID())
        let extra = await host.frame(request + 1, visit: visit)
        XCTAssertTrue(wrong.isEmpty && extra.isEmpty)
        let bytes = await host.frame(request, visit: visit)
        try phone.receive(bytes, for: request)
        XCTAssertEqual(phone.content, text)
        XCTAssertNil(phone.request)
        calls.denied = true
        phone.update(await host.confirmed(visit: visit))
        XCTAssertEqual(calls.queries, [nil, 0, nil])
        XCTAssertNil(phone.content)
        XCTAssertNil(phone.offer)
        XCTAssertNil(host.offer)
        try phone.receive(bytes, for: request)
        XCTAssertNil(phone.content)
    }

    @MainActor func testRevocationBeforeTheResponseAndWrongDigestDiscardAllBytes() async throws {
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        for revoke in [true, false] {
            host.attach(visit, subject: subject) { _, index in
                guard index != nil else { return Data() }
                if revoke { host.detach(self.visit) }
                return Data("other".utf8)
            }
            phone.update(try await host.approve(selection, subject: subject, visit: visit))
            phone.open()
            let request = try XCTUnwrap(phone.request)
            let block = await host.frame(request, visit: visit)
            if revoke {
                XCTAssertTrue(block.isEmpty)
                try phone.receive(block, for: request)
            } else {
                XCTAssertThrowsError(try phone.receive(block, for: request))
            }
            XCTAssertNil(phone.content)
            XCTAssertFalse(phone.expanded)
            host.detach(visit)
        }
    }

    @MainActor func testMultipleBlocksNeverPublishAPartialPreviewOrTurnIntoAnotherRead() async throws {
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        // Check the reader against an independent SHA-256 of 262,153 ASCII A bytes.
        let data = Data(repeating: 65, count: 262_153)
        XCTAssertEqual(data.count, NearbyFilePreview.blockSize + 9)
        let hash = "6f17b9a0f5a4888dcb4435c6867957ef292eefa17e5657664ad11cb846802263"
        let record = try XCTUnwrap(NearbyFilePreview.Selection(file: file, mime: "text/plain", bytes: data.count, sha256: hash))
        host.attach(visit, subject: subject) { _, index in
            guard let index else { return Data() }
            return index == 0 ? data.prefix(NearbyFilePreview.blockSize) : data.suffix(9)
        }
        let consent = try await host.approve(record, subject: subject, visit: visit)
        phone.update(consent)
        phone.open()
        let first = try XCTUnwrap(phone.request)
        try phone.receive(await host.frame(first, visit: visit), for: first)
        XCTAssertNil(phone.content)
        let second = try XCTUnwrap(phone.request)
        let tail = await host.frame(second, visit: visit)
        try phone.receive(tail, for: second)
        XCTAssertEqual(phone.content, data)
        phone.collapse()
        XCTAssertNil(phone.content)
        let next = try await host.approve(record, subject: subject, visit: visit)
        phone.update(next)
        host.withdraw(consent)
        XCTAssertEqual(host.offer, next)
        try phone.receive(tail, for: second)
        XCTAssertFalse(phone.expanded)
        XCTAssertNil(phone.content)
        let stale = await host.frame(first, visit: visit)
        XCTAssertTrue(stale.isEmpty)
    }
}
