// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class ContinuousHistoryTests: XCTestCase {
    private func row(_ id: String) -> SessionHistoryRow {
        SessionHistoryRow(TaskRecord(id: id, prompt: "Example", title: "", provider: .codex, cwd: "/app",
                                     project: "app", rexSession: "", state: .exited, headline: "",
                                     createdAtSecs: 1, updatedAtSecs: 2))
    }

    private let cursor = SessionHistoryCursor(updatedAtSecs: "25", id: "last")
    private var first: SessionHistoryPage {
        SessionHistoryPage(tasks: [row("café"), row("work")], nextCursor: cursor, previewIds: ["work"])
    }

    // spec[verify session.archive.list]
    func testAppendingDeduplicatesByExactIdentityAndKeepsOriginalPreviewLabels() {
        var browser = SessionHistoryBrowser(hostID: "desk", autoStart: false)
        XCTAssertFalse(browser.loading)
        browser.requestOlder()
        browser.complete(.success(first), revision: browser.revision)
        browser.displayed = browser.page?.tasks.first
        browser.requestOlder()
        let inFlight = browser.revision
        browser.requestOlder()
        XCTAssertTrue(browser.loading)
        XCTAssertEqual(browser.revision, inFlight)
        XCTAssertEqual(browser.cursors, [cursor])
        XCTAssertEqual(browser.page, first)
        let page = SessionHistoryPage(tasks: [row("café"), row("cafe\u{301}"), row("check")],
                                      previewIds: ["café", "check"])
        browser.complete(.success(page), revision: inFlight)
        XCTAssertEqual(browser.page?.tasks.map(\.identityKey), ["café", "work", "cafe\u{301}", "check"].map(SessionIdentity.component))
        XCTAssertEqual(browser.page?.previewIds, ["work", "check"])
        XCTAssertEqual(browser.displayed?.id, "café")
        browser.requestOlder()
        XCTAssertFalse(browser.loading)
        XCTAssertEqual(browser.revision, inFlight)
        browser.complete(.failure(URLError(.timedOut)), revision: inFlight)
        XCTAssertNil(browser.error)
    }

    // spec[verify session.archive.list]
    func testRememberedRowsSurviveRetriesAndExpireWithTheLoadedPages() {
        var browser = SessionHistoryBrowser(hostID: "desk")
        let second = SessionHistoryPage(tasks: [row("a:b"), row("a:b")],
            nextCursor: SessionHistoryCursor(updatedAtSecs: "20", id: "a:b"), previewIds: ["a:b"])
        let third = SessionHistoryPage(tasks: [row("café"), row("a:b"), row("a%3Ab")],
            previewIds: ["café", "a:b", "a%3Ab"])
        browser.complete(.success(first), revision: browser.revision)
        browser.requestOlder()
        browser.complete(.success(second), revision: browser.revision)
        browser.requestOlder()
        let interrupted = browser.revision
        browser.complete(.failure(URLError(.timedOut)), revision: interrupted)
        browser.requestOlder()
        browser.complete(.success(third), revision: interrupted)
        XCTAssertTrue(browser.loading)
        browser.complete(.success(third), revision: browser.revision)
        XCTAssertEqual(browser.page?.tasks.map(\.id), ["café", "work", "a:b", "a%3Ab"])
        XCTAssertEqual(browser.page?.previewIds, ["work", "a:b", "a%3Ab"])

        browser.reload()
        browser.complete(.success(first), revision: browser.revision)
        browser.requestOlder()
        browser.complete(.success(second), revision: browser.revision)
        XCTAssertEqual(browser.page?.tasks.last?.id, "a:b")
        browser.requestOlder()
        browser.complete(.success(third.markedDeviceCopy()), revision: browser.revision)
        XCTAssertNil(browser.page)
        browser.requestOlder()
        browser.complete(.success(first.markedDeviceCopy()), revision: browser.revision)
        browser.requestOlder()
        browser.complete(.success(second.markedDeviceCopy()), revision: browser.revision)
        XCTAssertEqual(browser.page?.tasks.map(\.id), ["café", "work", "a:b"])
        XCTAssertEqual(browser.page?.fromDevice, true)
    }

    func testTransientInterruptionPreservesRowsAndRetriesSameCursorUntilScopeChanges() {
        var browser = SessionHistoryBrowser(hostID: "desk")
        browser.complete(.success(first), revision: browser.revision)
        browser.requestOlder()
        browser.complete(.failure(URLError(.timedOut)), revision: browser.revision)
        XCTAssertEqual(browser.page, first)
        XCTAssertNotNil(browser.error)
        browser.requestOlder()
        XCTAssertNil(browser.error)
        XCTAssertEqual(browser.cursors, [cursor])
        let retry = browser.revision
        browser.query = "new"
        browser.search()
        browser.complete(.success(first), revision: retry)
        XCTAssertNil(browser.page)
        XCTAssertTrue(browser.cursors.isEmpty)
        browser.complete(.success(first), revision: browser.revision)
        browser.requestOlder()
        browser.complete(.failure(VaporClientError.unauthorized), revision: browser.revision)
        XCTAssertNil(browser.page)
        XCTAssertTrue(browser.cursors.isEmpty)
        XCTAssertNotNil(browser.error)
    }

    func testDeviceAndHostPagesNeverMixOrChaseARepeatedCursor() {
        var browser = SessionHistoryBrowser(hostID: "desk")
        browser.complete(.success(first.markedDeviceCopy()), revision: browser.revision)
        browser.requestOlder()
        browser.complete(.success(first.markedDeviceCopy()), revision: browser.revision)
        XCTAssertNotNil(browser.error)
        XCTAssertEqual(browser.page, first.markedDeviceCopy())
        browser.requestOlder()
        browser.complete(.success(SessionHistoryPage(tasks: [row("another")])), revision: browser.revision)
        XCTAssertNil(browser.page)
        XCTAssertNotNil(browser.error)
    }

    func testAnEmptyScanWindowOffersManualContinuationWithoutAnAutomaticLoop() {
        var browser = SessionHistoryBrowser(hostID: nil)
        browser.complete(.success(SessionHistoryPage(tasks: [], nextCursor: cursor)), revision: browser.revision)
        XCTAssertFalse(browser.madeProgress)
        browser.requestOlder()
        XCTAssertTrue(browser.loading)
        browser.complete(.success(SessionHistoryPage(tasks: [row("older")])), revision: browser.revision)
        XCTAssertTrue(browser.madeProgress)
        XCTAssertEqual(browser.page?.tasks.map(\.id), ["older"])
    }
}
