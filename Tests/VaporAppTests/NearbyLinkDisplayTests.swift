// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
@testable import VaporTabLink
@testable import VaporUI
import XCTest

@MainActor final class NearbyLinkDisplayTests: XCTestCase {
    /// Only the local CLI response is synthetic. Verify the Mac chooses the
    /// exact saved ID without accepting a path, search or library request.
    @MainActor private final class Record {
        let subject = FieldSubject(kind: .session, id: "row", host: "studio", project: "demo")
        let item = PanelLibrary.Item(id: String(repeating: "a", count: 32), revision: 2, title: "Café",
            url: "https://example.org/private.pdf", format: "pdf", markdown: "Reviewed text",
            summary: "Reviewed summary", kept: true, proposal_for: nil, proposal_revision: nil)
        var reply: Data?
        var reads = 0

        func source(_ publisher: NearbyReading.Publisher) -> PanelLibrary {
            PanelLibrary(links: true, reading: publisher) { [self] selected, action, file, command in
                XCTAssertEqual(action, .confirmLink)
                XCTAssertNil(file)
                XCTAssertEqual(selected, subject)
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: command) as? [String: Any])
                XCTAssertEqual(Set(request.keys), ["subject", "id"])
                XCTAssertEqual(request["id"] as? String, item.id)
                reads += 1
                guard let reply else { throw CocoaError(.fileNoSuchFile) }
                return reply
            }
        }
    }

    // spec[verify library.reader.chip] spec[verify session.live.revocation]
    func testCheckedLinkWithdrawsOnAnySavedChangeWithoutEndingTheSession() async throws {
        let publisher = NearbyReading.Publisher()
        let visit = UUID()
        let record = Record()
        let source = record.source(publisher)
        let saved = try JSONEncoder().encode(record.item)
        publisher.attach(visit, subject: record.subject)
        let changes: [(String, Any)] = [
            ("id", String(repeating: "b", count: 32)), ("revision", 3), ("kept", false),
            ("title", "Cafe\u{301}"), ("url", "https://example.org/changed.pdf"), ("format", "article"),
            ("summary", "New summary"), ("markdown", "New text")
        ]
        for (field, value) in changes {
            record.reply = saved
            _ = try await source.share(record.subject, reviewed: record.item, visit: visit)
            var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
            changed[field] = value
            record.reply = try JSONSerialization.data(withJSONObject: changed)
            let current = await publisher.confirmed(visit: visit)
            XCTAssertNil(current, field)
            XCTAssertNil(publisher.offer, field)
            XCTAssertEqual(publisher.connection(for: record.subject), visit)
            record.reply = saved
            let restored = await publisher.confirmed(visit: visit)
            XCTAssertNil(restored)
        }
        XCTAssertEqual(record.reads, changes.count * 2)
    }

    // spec[verify library.reader.open] spec[verify session.live.revocation]
    func testLinkWithdrawalClearsTheEncryptedPreviewAndReapprovalNeedsAnotherTap() async throws {
        let publisher = NearbyReading.Publisher()
        let phone = NearbyReading.Reader()
        let record = Record()
        let source = record.source(publisher)
        let visit = UUID()
        let key = random32()
        let summary = Data(#"{"chapters":[{"first":1,"last":1,"summary":"Build"}],"latest":"Ready","pending":false}"#.utf8)
        let host = try NearbyHistoryHost(binding: key, loopback: true) { request in
            if let request {
                guard NearbyReading.Offer.isArticle(request) else { throw CancellationError() }
                return await publisher.frame(request, visit: visit)
            }
            var page = try SharedChapterHistory.read(summary, expand: nil)
            page.reading = await publisher.confirmed(visit: visit)
            return try page.encode()
        }
        host.onClose = { publisher.detach(visit) }
        defer { host.close() }
        let until = ContinuousClock.now + .seconds(4)
        while host.port == nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        let viewer = try NearbyHistoryViewer(binding: key, code: XCTUnwrap(host.code), loopback: XCTUnwrap(host.port))
        viewer.onClose = { phone.update(nil) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            viewer.close()
            XCTFail("The shared article did not finish.")
        }
        defer { timeout.cancel(); viewer.close() }

        func refresh() async throws {
            let bytes = try await viewer.update(expand: nil)
            let page = try SharedChapterHistory.read(bytes, expand: nil)
            XCTAssertEqual(page.latest, "Ready")
            let metadata = String(decoding: bytes, as: UTF8.self)
            for hidden in [record.item.id, "private.pdf", record.item.summary, record.item.markdown] {
                XCTAssertFalse(metadata.contains(hidden))
            }
            phone.update(page.reading)
        }
        func offerAndOpen() async throws {
            record.reply = try JSONEncoder().encode(record.item)
            _ = try await source.share(record.subject, reviewed: record.item, visit: visit)
            try await refresh()
            XCTAssertEqual(phone.offer?.title, record.item.title)
            XCTAssertNil(phone.pending)
            XCTAssertNil(phone.article)
            phone.open()
            let pending = try XCTUnwrap(phone.pending)
            let bytes = try await viewer.update(expand: pending.index)
            try phone.receive(bytes, for: pending)
            XCTAssertEqual(phone.article?.markdown, record.item.markdown)
        }
        publisher.attach(visit, subject: record.subject)
        try await offerAndOpen()
        record.reply = nil
        try await refresh()
        XCTAssertNil(phone.article)
        XCTAssertNil(phone.offer)
        XCTAssertFalse(phone.expanded)
        XCTAssertEqual(record.reads, 4)
        try await offerAndOpen()
        host.close()
        let deadline = ContinuousClock.now + .seconds(3)
        while phone.offer != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(phone.article)
        XCTAssertNil(phone.offer)
        XCTAssertNil(publisher.offer)
    }
}
