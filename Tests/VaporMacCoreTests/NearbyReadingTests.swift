// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class NearbyReadingTests: XCTestCase, @unchecked Sendable {
    let subject = FieldSubject(kind: .session, id: "session", host: "host", project: "project")
    let visit = UUID()

    // spec[verify library.reader.search] spec[verify library.reader.markdown]
    func testSearchFindsReviewedPassagesAndBlankPagesWithoutSearchingTheSummary() throws {
        let long = String(repeating: "An earlier paragraph. ", count: 200) + "Café release."
        let article = NearbyReading(summary: "Secret", markdown: "Introduction\u{c} \n\u{c}" + long)
        var query = NearbyReading.Query()
        func find() throws -> NearbyReading.Matches {
            try article.matches(query) { _, _ in XCTFail("Unexpected model request"); return nil }
        }
        XCTAssertEqual(try find().hits.map(\.id), [0, 1, 2])
        query.filter = .blank
        XCTAssertEqual(try find().hits.map(\.id), [1])
        query.filter = .text
        XCTAssertEqual(try find().hits.map(\.id), [0, 2])
        query.text = "  CAFE release "
        let result = try find()
        XCTAssertEqual(result.mode, .text)
        XCTAssertEqual(result.hits.map(\.id), [2])
        XCTAssertTrue(try XCTUnwrap(result.hits.first).excerpt.hasSuffix("Café release."))
        query.text = "Secret"
        XCTAssertTrue(try find().hits.isEmpty)
        query.text = "Introduction"
        query.meaning = true
        let padding = String(decoding: Data(repeating: UInt8(ascii: "x"), count: 32 * 1024), as: UTF8.self)
        let oversized = NearbyReading(summary: "", markdown: "Introduction " + padding)
        let matches = try oversized.matches(query) { _, _ in XCTFail("Too large for meaning search"); return nil }
        XCTAssertEqual(matches.mode, .fallback)
        XCTAssertEqual(matches.hits.map(\.id), [0])
    }

    // spec[verify library.reader.search]
    func testMeaningSearchRanksEachPageOnceOrFallsBackAsAWhole() async throws {
        let article = NearbyReading(summary: "", markdown: "The canine rests.\u{c}\u{c}A cat watches."
            + String(repeating: " ", count: 320) + "The dog eats.")
        var query = NearbyReading.Query()
        query.text = "canine"
        query.meaning = true
        let matches = try article.matches(query) { question, _ in
            XCTAssertEqual(question, "canine")
            return { $0.contains("dog") ? 0.1 : 0.4 }
        }
        XCTAssertEqual(matches.mode, .meaning)
        XCTAssertEqual(matches.hits.map(\.id), [2, 0])
        XCTAssertTrue(try XCTUnwrap(matches.hits.first).excerpt.contains("dog"))
        for available in [false, true] {
            let fallback = try article.matches(query) { _, _ -> NearbyReading.Distance? in
                guard available else { return nil }
                return { $0.contains("dog") ? nil : 0.2 }
            }
            XCTAssertEqual(fallback.mode, .fallback)
            XCTAssertEqual(fallback.hits.map(\.id), [0])
        }
        // Run the installed model if present. CI and portable builds can lack it.
        let native = try await article.search(query)
        if native.mode == .meaning {
            XCTAssertEqual(Set(native.hits.map(\.id)), [0, 2])
        } else {
            XCTAssertEqual(native.mode, .fallback)
            XCTAssertEqual(native.hits.map(\.id), [0])
        }
    }

    // spec[verify session.live.revocation]
    @MainActor func testReopeningAndReconnectingDoNotReuseAPendingRead() async throws {
        let phone = NearbyReading.Reader()
        func share(_ text: String) throws -> NearbyReading.Publisher {
            let source = NearbyReading.Publisher()
            source.attach(visit, subject: subject)
            phone.update(try source.share(visit: visit, subject: subject, title: "Forecast", site: "example.org",
                                         pdf: true, summary: "", markdown: text, recheck: {}))
            phone.open()
            return source
        }
        let old = try share("Clouds")
        let first = try XCTUnwrap(phone.pending)
        let held = await old.frame(first.index, visit: visit)
        phone.collapse()
        phone.open()
        let reopened = try XCTUnwrap(phone.pending)
        XCTAssertEqual(first.index, reopened.index)
        XCTAssertNotEqual(first, reopened)
        try phone.receive(held, for: first)
        XCTAssertNil(phone.article)
        old.detach(visit)
        phone.update(nil)
        let fresh = try share("Storms")
        let active = try XCTUnwrap(phone.pending)
        XCTAssertEqual(active.index, reopened.index)
        XCTAssertNotEqual(active, reopened)
        try phone.receive(held, for: reopened)
        try phone.receive(Data(), for: first)
        XCTAssertNil(phone.article)
        XCTAssertEqual(phone.pending, active)
        try phone.receive(await fresh.frame(active.index, visit: visit), for: active)
        XCTAssertEqual(phone.article?.markdown, "Storms")
        let opening = try XCTUnwrap(phone.opening)
        var query = NearbyReading.Query()
        query.text = "Storm"
        let found = await phone.search(query, opening: opening)
        XCTAssertEqual(found?.hits.first?.excerpt, "Storms")
        phone.collapse()
        phone.open()
        let reread = try XCTUnwrap(phone.pending)
        try phone.receive(await fresh.frame(reread.index, visit: visit), for: reread)
        let stale = await phone.search(query, opening: opening)
        XCTAssertNil(stale)
        XCTAssertNotEqual(opening, phone.opening)
    }

    // spec[verify session.live.revocation]
    @MainActor func testLosingPermissionOnASecondFrameClearsTheEntireRead() async throws {
        @MainActor final class Checks { var count = 0 }
        let checks = Checks()
        let publisher = NearbyReading.Publisher()
        let phone = NearbyReading.Reader()
        publisher.attach(visit, subject: subject)
        let text = String(decoding: Data(repeating: UInt8(ascii: "a"), count: 400_000), as: UTF8.self)
        let article = try publisher.share(visit: visit, subject: subject, title: "Route", site: "example.org",
                                          pdf: false, summary: "A walk", markdown: text) {
            checks.count += 1
            if checks.count > 1 { throw CancellationError() }
        }
        phone.update(article)
        phone.open()
        let first = try XCTUnwrap(phone.pending)
        let wrong = await publisher.frame(first.index + 3, visit: visit)
        XCTAssertTrue(wrong.isEmpty)
        XCTAssertEqual(checks.count, 0)
        try phone.receive(await publisher.frame(first.index, visit: visit), for: first)
        XCTAssertNil(phone.article)
        let next = try XCTUnwrap(phone.pending)
        try phone.receive(await publisher.frame(next.index, visit: visit), for: next)
        XCTAssertEqual(checks.count, 2)
        XCTAssertNil(publisher.offer)
        XCTAssertNil(phone.article)
        XCTAssertNil(phone.pending)
        XCTAssertFalse(phone.expanded)
    }

    // spec[verify session.live.revocation]
    @MainActor func testAReplacedArticleSurvivesThePreviousCheck() async throws {
        let publisher = NearbyReading.Publisher()
        let phone = NearbyReading.Reader()
        publisher.attach(visit, subject: subject)
        let old = try publisher.share(visit: visit, subject: subject, title: "Old", site: "example.org",
                                      pdf: false, summary: "", markdown: "Before") { [weak publisher, visit, subject] in
            _ = try publisher?.share(visit: visit, subject: subject, title: "New", site: "example.org",
                                     pdf: false, summary: "", markdown: "After", recheck: {})
        }
        phone.update(old)
        phone.open()
        let pending = try XCTUnwrap(phone.pending)
        let late = await publisher.frame(pending.index, visit: visit)
        XCTAssertTrue(late.isEmpty)
        let current = await publisher.confirmed(visit: visit)
        XCTAssertEqual(current?.title, "New")
        XCTAssertEqual(publisher.offer, current)
    }

    @MainActor func testAHighNumberedChapterCannotAlsoBeAnArticleRequest() async throws {
        let json = Data(#"{"chapters":[{"first":2147483648,"last":2147483649}],"pending":false}"#.utf8)
        var history = try SharedChapterHistory.read(json, expand: nil)
        XCTAssertTrue(history.permits(1 << 31))
        XCTAssertFalse(history.acceptsTabs)
        let publisher = NearbyReading.Publisher()
        publisher.attach(visit, subject: subject)
        history.reading = try publisher.share(visit: visit, subject: subject, title: "Old", site: "example.org",
                                              pdf: false, summary: "", markdown: "Private", recheck: {})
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
                                          pdf: true, summary: "Two sites", markdown: text, recheck: {})
        let encoded = try JSONEncoder().encode(offered)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("Two sites"))
        reader.update(try JSONDecoder().decode(NearbyReading.Offer.self, from: encoded))
        XCTAssertNil(reader.pending)
        XCTAssertNil(reader.article)
        reader.open()
        for _ in 0..<4 {
            let request = try XCTUnwrap(reader.pending)
            XCTAssertTrue(NearbyReading.Offer.isArticle(request.index))
            let wrong = await publisher.frame(request.index, visit: UUID())
            XCTAssertTrue(wrong.isEmpty)
            let bytes = await publisher.frame(request.index, visit: visit)
            XCTAssertLessThan(bytes.count, 524_288 - 24)
            try reader.receive(bytes, for: request)
        }
        XCTAssertNil(reader.pending)
        XCTAssertEqual(reader.article?.summary, "Two sites")
        XCTAssertEqual(reader.article?.markdown, text)
        reader.collapse()
        XCTAssertNil(reader.article)
        XCTAssertFalse(reader.expanded)
        XCTAssertNotNil(reader.offer)
        reader.open()
        let request = try XCTUnwrap(reader.pending)
        publisher.withdraw(offered)
        try reader.receive(await publisher.frame(request.index, visit: visit), for: request)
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
                                pdf: pdf, summary: "🍎\u{c}", markdown: body, recheck: {})
        }

        for (pdf, body) in [(true, pages), (false, "x")] {
            let offer = try share(body, pdf: pdf)
            XCTAssertThrowsError(try share(body + "\u{c}", pdf: pdf))
            XCTAssertEqual(publisher.offer, offer)
            reader.update(offer)
            reader.open()
            let request = try XCTUnwrap(reader.pending)
            var data = await publisher.frame(request.index, visit: visit)
            try reader.receive(data, for: request)
            XCTAssertEqual(reader.article?.markdown, body)
            reader.collapse()
            reader.open()
            data[data.endIndex - 1] = 12
            let reopened = try XCTUnwrap(reader.pending)
            XCTAssertThrowsError(try reader.receive(data, for: reopened))
            XCTAssertNil(reader.offer)
            XCTAssertNil(reader.article)
        }
    }

    @MainActor func testReplacingTheOfferOrTheConnectionRetiresAnInFlightRead() async throws {
        let publisher = NearbyReading.Publisher()
        let reader = NearbyReading.Reader()
        publisher.attach(visit, subject: subject)
        let first = try publisher.share(visit: visit, subject: subject, title: "Old", site: "example.org",
                                        pdf: false, summary: "", markdown: "Private", recheck: {})
        reader.update(first)
        reader.open()
        let request = try XCTUnwrap(reader.pending)
        let late = await publisher.frame(request.index, visit: visit)
        let second = try publisher.share(visit: visit, subject: subject, title: "New", site: "example.org",
                                         pdf: false, summary: "", markdown: "Another", recheck: {})
        publisher.withdraw(first)
        XCTAssertEqual(publisher.offer, second)
        let replaced = await publisher.frame(request.index, visit: visit)
        XCTAssertTrue(replaced.isEmpty)
        reader.update(second)
        try reader.receive(late, for: request)
        XCTAssertFalse(reader.expanded)
        reader.open()
        try reader.receive(late, for: request)
        XCTAssertNil(reader.article)
        let next = try XCTUnwrap(reader.pending)
        let current = await publisher.frame(next.index, visit: visit)
        try reader.receive(current, for: next)
        XCTAssertEqual(reader.article?.markdown, "Another")
        reader.collapse()
        let replacement = try publisher.share(visit: visit, subject: subject, title: "Next", site: "example.org",
                                              pdf: false, summary: "", markdown: "New words", recheck: {})
        reader.update(replacement)
        try reader.receive(current, for: next)
        XCTAssertFalse(reader.expanded)
        XCTAssertNil(reader.pending)
        XCTAssertNil(reader.article)
        publisher.detach(visit)
        reader.update(nil)
        try reader.receive(current, for: next)
        XCTAssertNil(reader.offer)
        XCTAssertNil(reader.article)
        let detached = await publisher.frame(next.index, visit: visit)
        XCTAssertTrue(detached.isEmpty)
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
                                                     pdf: false, summary: "", markdown: text, recheck: {}))
        }
        XCTAssertNil(publisher.offer)
        let valid = try publisher.share(visit: visit, subject: subject, title: "Title", site: "example.org",
                                        pdf: false, summary: "", markdown: "hello", recheck: {})
        reader.update(valid)
        reader.open()
        let request = try XCTUnwrap(reader.pending)
        XCTAssertThrowsError(try reader.receive(Data([1]), for: request))
        XCTAssertNil(reader.offer)
        XCTAssertFalse(reader.expanded)
        XCTAssertNil(reader.article)
    }
}
