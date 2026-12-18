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

    private let pngHash = "cc4a48b076ba0975fefccf6f824c712201767eb6051fa38a7bf4f0b794ac0b93"

    private func image(file: String? = nil, hash: String? = nil, size: Int = 69, alt: String = "Cove") throws -> ForumImage {
        let fields: [String: Any] = ["file": file ?? self.file, "sha256": hash ?? pngHash,
                                     "mime": "image/png", "bytes": size, "alt": alt]
        return try XCTUnwrap(ForumImage.read(String(decoding: JSONSerialization.data(withJSONObject: fields), as: UTF8.self)))
    }

    @MainActor func testReviewedFileNameIsOnlyALabelAndCannotRequestDataOrGrantAnotherImage() async throws {
        let png = try XCTUnwrap(NearbyFilePreview.Selection(file: file, mime: "image/png", bytes: 69, sha256: pngHash))
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        let links = NearbyReading.Reader()
        host.attach(visit, subject: subject) { _, index in
            XCTAssertNil(index, "A name must never initiate a file read.")
            return Data()
        }
        let grant = try await host.approve(png, subject: subject, visit: visit, reviewedName: "Café.png")
        let data = try JSONEncoder().encode(grant)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(file))
        let offer = try JSONDecoder().decode(NearbyFilePreview.Offer.self, from: data)
        XCTAssertEqual(offer.name, "Café.png")
        phone.update(offer)
        let tab = try XCTUnwrap(PhonePanelOffer(links: links, files: phone, subject: subject, current: { true }))
        XCTAssertEqual(tab.title, "Café.png")
        XCTAssertTrue(tab.detail.hasPrefix("Shared PNG"))
        XCTAssertTrue(try tab.permits(image(), in: subject))
        XCTAssertFalse(try tab.open(image(file: "f_" + String(repeating: "b", count: 26)), in: subject))
        XCTAssertFalse(tab.open(in: FieldSubject(kind: .session, id: "other", host: "mac", project: "project")))
        XCTAssertNil(phone.pending)
        XCTAssertTrue(tab.open(in: subject))
        XCTAssertNotNil(phone.pending)
        let next = try await host.approve(png, subject: subject, visit: visit, reviewedName: "Another.png")
        phone.update(next)
        XCTAssertNil(phone.pending)
        XCTAssertFalse(tab.open(in: subject))
        host.withdraw(next)
        phone.update(await host.confirmed(visit: visit))
        XCTAssertFalse(phone.available)
    }

    @MainActor func testUnsafeNamesCannotBeSentOrReceivedAndTurnGrantsNeverCarryNames() async throws {
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        host.attach(visit, subject: subject) { _, _ in Data() }
        let original = try await host.approve(selection, subject: subject, visit: visit)
        let data = try JSONEncoder().encode(original)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["name"])
        for unsafe in ["", " ", ".private", "../tool", "one..two", "a/b", #"C:\note"#, "x:y",
                       "name\nline", "chart\u{202e}gnp", "result-\(file).txt", String(repeating: "q", count: 256)] {
            XCTAssertNil(NearbyFilePreview.Offer.reviewedName(unsafe))
            do {
                _ = try await host.approve(selection, subject: subject, visit: visit, reviewedName: unsafe)
                XCTFail("An unsafe name cannot be attached to the grant.")
            } catch is CancellationError {}
            XCTAssertEqual(host.offer, original)
            fields["name"] = unsafe
            let altered = try JSONSerialization.data(withJSONObject: fields)
            phone.update(try JSONDecoder().decode(NearbyFilePreview.Offer.self, from: altered))
            XCTAssertFalse(phone.available)
            XCTAssertNil(phone.pending)
        }
        let turn = try NearbyFilePreview.Offer.turn(format: .markdown, bytes: text.count, sha256: digest)
        let turnBytes = try JSONEncoder().encode(turn)
        var turnFields = try XCTUnwrap(JSONSerialization.jsonObject(with: turnBytes) as? [String: Any])
        turnFields["name"] = "meeting.md"
        let alteredTurn = try JSONSerialization.data(withJSONObject: turnFields)
        XCTAssertNil(try JSONDecoder().decode(NearbyFilePreview.Offer.self, from: alteredTurn).turnRequest)
    }

    // spec[verify files.preview.from-paired-host] spec[verify forum.page.rich]
    @MainActor func testForumMatchesOneApprovedPNGWithoutSendingItsIdentifierOrReadingOnDisplay() async throws {
        @MainActor final class Visit { var current = true; var reads = 0 }
        let access = Visit()
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4zyAIAAMSARFS3YtOAAAAAElFTkSuQmCC"))
        let selection = try XCTUnwrap(NearbyFilePreview.Selection(file: file, mime: "image/png", bytes: png.count, sha256: pngHash))
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        let links = NearbyReading.Reader()
        host.attach(visit, subject: subject) { _, index in
            guard index != nil else { return Data() }
            access.reads += 1
            return png
        }
        let grant = try await host.approve(selection, subject: subject, visit: visit)
        let envelope = try JSONEncoder().encode(grant)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: envelope) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["format", "bytes", "sha256", "first", "imageBinding"])
        XCTAssertFalse(String(decoding: envelope, as: UTF8.self).contains(file))
        XCTAssertEqual(grant.imageBinding, "fc59c64229ce397e569ceb8c15abde7aeafef885cfc7b09b75789885cb2b84fe")
        XCTAssertNil(grant.turnRequest)
        let reference = try image()
        phone.update(try JSONDecoder().decode(NearbyFilePreview.Offer.self, from: envelope))
        let tab = try XCTUnwrap(PhonePanelOffer(links: links, files: phone, subject: subject, current: { access.current }))
        XCTAssertTrue(tab.permits(reference, in: subject))
        XCTAssertTrue(try tab.permits(image(alt: "Open another file"), in: subject))
        for mismatch in try [image(file: "f_" + String(repeating: "b", count: 26)), image(size: 70), image(hash: digest)] {
            XCTAssertFalse(tab.open(mismatch, in: subject))
        }
        for changed in [FieldSubject(kind: .session, id: "row", host: "other", project: "project"),
                        FieldSubject(kind: .session, id: "row", host: "mac", project: "other"),
                        FieldSubject(kind: .session, id: "other", host: "mac", project: "project"),
                        FieldSubject(kind: .mission, id: "row", host: "mac", project: "project")] {
            XCTAssertFalse(grant.matches(reference, in: changed))
            XCTAssertFalse(tab.open(reference, in: changed))
        }
        access.current = false
        XCTAssertFalse(tab.open(reference, in: subject))
        XCTAssertNil(phone.pending)
        XCTAssertEqual(access.reads, 0)
        access.current = true
        XCTAssertTrue(tab.open(reference, in: subject))
        let request = try XCTUnwrap(phone.pending)
        try phone.receive(await host.frame(request.index, visit: visit), for: request)
        XCTAssertEqual(phone.content, png)
        XCTAssertEqual(access.reads, 1)
        host.withdraw(grant)
        phone.update(await host.confirmed(visit: visit))
        XCTAssertNil(phone.content)
        phone.update(grant)
        XCTAssertFalse(tab.open(reference, in: subject))
        XCTAssertNil(phone.pending)
    }

    // spec[verify session.live.revocation]
    @MainActor func testPNGOutsideAProjectStaysInFilesWithoutAForumBinding() async throws {
        let reference = try image()
        let selection = try XCTUnwrap(NearbyFilePreview.Selection(file: file, mime: "image/png",
                                                                  bytes: reference.bytes, sha256: reference.sha256))
        for project in ["", "  \n", "*"] {
            let scope = FieldSubject(kind: .session, id: "row", host: "mac", project: project)
            let host = NearbyFilePreview.Publisher()
            host.attach(visit, subject: scope) { _, index in
                XCTAssertNil(index)
                return Data()
            }
            let offer = try await host.approve(selection, subject: scope, visit: visit)
            XCTAssertNil(offer.imageBinding)
            XCTAssertFalse(offer.matches(reference, in: scope))
            let phone = NearbyFilePreview.Reader()
            let links = NearbyReading.Reader()
            phone.update(offer)
            let tab = try XCTUnwrap(PhonePanelOffer(links: links, files: phone, subject: scope, current: { true }))
            XCTAssertFalse(tab.open(reference, in: scope))
            XCTAssertNil(phone.pending)
            XCTAssertTrue(tab.open(in: scope))
            XCTAssertEqual(phone.pending?.index, offer.first)
        }
    }

    // spec[verify session.live.revocation]
    @MainActor func testMissingOrUnrelatedImageProofKeepsOnlyTheOrdinaryFilesAction() async throws {
        let phone = NearbyFilePreview.Reader()
        let links = NearbyReading.Reader()
        for proof in [nil, "", String(repeating: "0", count: 64)] as [String?] {
            var record: [String: Any] = ["format": "image/png", "bytes": 69, "first": 3 << 30, "sha256": pngHash]
            record["imageBinding"] = proof
            let envelope = try JSONSerialization.data(withJSONObject: record)
            phone.update(try JSONDecoder().decode(NearbyFilePreview.Offer.self, from: envelope))
            let tab = try XCTUnwrap(PhonePanelOffer(links: links, files: phone, subject: subject, current: { true }))
            XCTAssertFalse(try tab.open(image(), in: subject))
            XCTAssertNil(phone.pending)
            XCTAssertTrue(tab.open(in: subject))
            XCTAssertEqual(phone.pending?.index, 3 << 30)
        }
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
