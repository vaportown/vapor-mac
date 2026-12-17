// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class NearbyReadingTests: XCTestCase, @unchecked Sendable {
    let subject = FieldSubject(kind: .session, id: "session", host: "host", project: "project")
    let visit = UUID()

    @MainActor func testAHighNumberedChapterCannotAlsoBeAnArticleRequest() async throws {
        let json = Data(#"{"chapters":[{"first":2147483648,"last":2147483649}],"pending":false}"#.utf8)
        var history = try SharedChapterHistory.read(json, expand: nil)
        XCTAssertTrue(history.permits(1 << 31))
        XCTAssertFalse(history.acceptsTabs)
        let publisher = NearbyReading.Publisher()
        publisher.attach(visit, subject: subject)
        history.reading = try publisher.share(visit: visit, subject: subject, title: "Old", site: "example.org",
                                              pdf: false, summary: "", markdown: "Private")
        XCTAssertThrowsError(try history.encode())
        let bytes = try JSONEncoder().encode(history)
        XCTAssertThrowsError(try SharedChapterHistory.read(bytes, expand: nil))
    }

    @MainActor func testOnlyAReviewedOfferCanDeliverTextAndEveryFrameIsBound() async throws {
        let publisher = NearbyReading.Publisher()
        let reader = NearbyReading.Reader()
        // Fill in 4 KiB blocks. Keep the page break and final word in the fourth frame.
        let block = String(repeating: "🍎", count: 1024)
        var text = String(repeating: block, count: 256)
        text.removeLast(2)
        text += "\u{c}end"
        XCTAssertEqual(text.utf8.count, 1_048_572)
        publisher.attach(visit, subject: subject)
        XCTAssertNil(publisher.offer)
        let offered = try publisher.share(visit: visit, subject: subject, title: "Rainfall", site: "example.org",
                                          pdf: true, summary: "Two sites", markdown: text)
        let encoded = try JSONEncoder().encode(offered)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("Two sites"))
        reader.update(try JSONDecoder().decode(NearbyReading.Offer.self, from: encoded))
        XCTAssertNil(reader.request)
        XCTAssertNil(reader.article)
        reader.open()
        for _ in 0..<4 {
            let request = try XCTUnwrap(reader.request)
            XCTAssertTrue(NearbyReading.Offer.isArticle(request))
            XCTAssertTrue(publisher.frame(request, visit: UUID()).isEmpty)
            let bytes = publisher.frame(request, visit: visit)
            XCTAssertLessThan(bytes.count, 524_288 - 24)
            try reader.receive(bytes, for: request)
        }
        XCTAssertNil(reader.request)
        XCTAssertEqual(reader.article?.summary, "Two sites")
        XCTAssertEqual(reader.article?.markdown, text)
        reader.collapse()
        XCTAssertNil(reader.article)
        XCTAssertFalse(reader.expanded)
        XCTAssertNotNil(reader.offer)
        reader.open()
        let request = try XCTUnwrap(reader.request)
        publisher.withdraw(offered)
        try reader.receive(publisher.frame(request, visit: visit), for: request)
        XCTAssertNil(reader.article)
        XCTAssertNil(reader.offer)
    }

    @MainActor func testBothEndsEnforceThePageLimitInTheBodyOnly() async throws {
        let publisher = NearbyReading.Publisher()
        let reader = NearbyReading.Reader()
        publisher.attach(visit, subject: subject)
        let pages = String(repeating: "\u{c}", count: 1023) + "x"
        func share(_ body: String, pdf: Bool) throws -> NearbyReading.Offer {
            try publisher.share(visit: visit, subject: subject, title: "Rainfall", site: "example.org",
                                pdf: pdf, summary: "🍎\u{c}", markdown: body)
        }

        for (pdf, body) in [(true, pages), (false, "x")] {
            let offer = try share(body, pdf: pdf)
            XCTAssertThrowsError(try share(body + "\u{c}", pdf: pdf))
            XCTAssertEqual(publisher.offer, offer)
            reader.update(offer)
            reader.open()
            let request = try XCTUnwrap(reader.request)
            var data = publisher.frame(request, visit: visit)
            try reader.receive(data, for: request)
            XCTAssertEqual(reader.article?.markdown, body)
            reader.collapse()
            reader.open()
            data[data.endIndex - 1] = 12
            XCTAssertThrowsError(try reader.receive(data, for: request))
            XCTAssertNil(reader.offer)
            XCTAssertNil(reader.article)
        }
    }

    @MainActor func testReplacingTheOfferOrTheConnectionRetiresAnInFlightRead() async throws {
        let publisher = NearbyReading.Publisher()
        let reader = NearbyReading.Reader()
        publisher.attach(visit, subject: subject)
        let first = try publisher.share(visit: visit, subject: subject, title: "Old", site: "example.org",
                                        pdf: false, summary: "", markdown: "Private")
        reader.update(first)
        reader.open()
        let request = try XCTUnwrap(reader.request)
        let late = publisher.frame(request, visit: visit)
        let second = try publisher.share(visit: visit, subject: subject, title: "New", site: "example.org",
                                         pdf: false, summary: "", markdown: "Another")
        publisher.withdraw(first)
        XCTAssertEqual(publisher.offer, second)
        XCTAssertTrue(publisher.frame(request, visit: visit).isEmpty)
        reader.update(second)
        try reader.receive(late, for: request)
        XCTAssertFalse(reader.expanded)
        reader.open()
        try reader.receive(late, for: request)
        XCTAssertNil(reader.article)
        let next = try XCTUnwrap(reader.request)
        let current = publisher.frame(next, visit: visit)
        try reader.receive(current, for: next)
        XCTAssertEqual(reader.article?.markdown, "Another")
        reader.collapse()
        let replacement = try publisher.share(visit: visit, subject: subject, title: "Next", site: "example.org",
                                              pdf: false, summary: "", markdown: "New words")
        reader.update(replacement)
        try reader.receive(current, for: next)
        XCTAssertFalse(reader.expanded)
        XCTAssertNil(reader.request)
        XCTAssertNil(reader.article)
        publisher.detach(visit)
        reader.update(nil)
        try reader.receive(current, for: next)
        XCTAssertNil(reader.offer)
        XCTAssertNil(reader.article)
        XCTAssertTrue(publisher.frame(next, visit: visit).isEmpty)
        XCTAssertNil(publisher.connection(for: subject))
    }

    @MainActor func testMismatchedOrMalformedOffersAndTruncatedReadsAreDenied() async throws {
        let publisher = NearbyReading.Publisher()
        let reader = NearbyReading.Reader()
        publisher.attach(visit, subject: subject)
        let other = FieldSubject(kind: .session, id: "session", host: "other", project: "project")
        let oversized = String(decoding: Data(repeating: 0x61, count: 1_048_577), as: UTF8.self)
        for (visit, target, site, text) in [
            (UUID(), subject, "example.org", "Text"), (visit, other, "example.org", "Text"),
            (visit, subject, "example.org/private", "Text"), (visit, subject, "example.org", "One\u{c}Two"),
            (visit, subject, "example.org", oversized)
        ] {
            XCTAssertThrowsError(try publisher.share(visit: visit, subject: target, title: "Title", site: site,
                                                     pdf: false, summary: "", markdown: text))
        }
        XCTAssertNil(publisher.offer)
        let valid = try publisher.share(visit: visit, subject: subject, title: "Title", site: "example.org",
                                        pdf: false, summary: "", markdown: "hello")
        reader.update(valid)
        reader.open()
        let request = try XCTUnwrap(reader.request)
        XCTAssertThrowsError(try reader.receive(Data([1]), for: request))
        XCTAssertNil(reader.offer)
        XCTAssertFalse(reader.expanded)
        XCTAssertNil(reader.article)
    }
}
