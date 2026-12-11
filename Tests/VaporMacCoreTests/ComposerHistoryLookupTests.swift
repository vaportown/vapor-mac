// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

@MainActor final class ComposerHistoryLookupTests: XCTestCase, @unchecked Sendable {
    private var filter: ComposerHistoryFilter {
        var filter = ComposerHistoryFilter()
        filter.query = "release history"
        filter.similarMeaning = true
        return filter
    }

    private func page(_ used: Bool) -> ComposerHistoryPage {
        .init(items: [], nextCursor: "next", projects: [], usedVectors: used)
    }

    func testTextResultsAreVisibleBeforeTheModelReturnsAndCursorsKeepTheirRequest() async throws {
        var calls: [String] = []
        let result = try await ComposerHistoryLookup.read(filter, cursor: nil, load: { request, _ in
            calls.append(request.similarMeaning ? "model" : "text")
            return self.page(false) // A capable host can return a lexical result for a hybrid request.
        }, preview: { _ in calls.append("display") })
        XCTAssertEqual(calls, ["text", "display", "model"])
        XCTAssertTrue(result.requestedMeaning)
        XCTAssertFalse(result.page.usedVectors)
        _ = try await ComposerHistoryLookup.read(filter, cursor: "next", load: { request, after in
            XCTAssertTrue(request.similarMeaning)
            XCTAssertEqual(after, "next")
            return self.page(true)
        }, preview: { _ in XCTFail("Pagination must not replace the displayed page") })
    }

    func testFailedModelRechecksTheLexicalPageAndWithdrawnAccessClearsResults() async throws {
        var calls = 0
        let result = try await ComposerHistoryLookup.read(filter, cursor: nil, load: { request, _ in
            calls += 1
            if request.similarMeaning { throw URLError(.timedOut) }
            return self.page(false)
        }, preview: { _ in XCTAssertEqual(calls, 1) })
        XCTAssertEqual(calls, 3)
        XCTAssertFalse(result.requestedMeaning)
        calls = 0
        do {
            _ = try await ComposerHistoryLookup.read(filter, cursor: nil, load: { _, _ in
                calls += 1
                guard calls == 1 else { throw URLError(.userAuthenticationRequired) }
                return self.page(false)
            }, preview: { _ in })
            XCTFail("The first page cannot authorize a later failed read")
        } catch { XCTAssertEqual((error as? URLError)?.code, .userAuthenticationRequired) }
        XCTAssertEqual(calls, 3)
    }

    func testCancelledSearchNeverPublishesPreviewOrStartsTheModel() async {
        var requests = 0
        let task = Task { @MainActor in
            try await ComposerHistoryLookup.read(filter, cursor: nil, load: { _, _ in
                requests += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return self.page(false)
            }, preview: { _ in XCTFail("A cancelled query published a preview") })
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(requests, 1)
    }

    func testOrdinaryTextSearchUsesOnlyOneRequest() async throws {
        var ordinary = filter
        ordinary.similarMeaning = false
        var calls = 0
        _ = try await ComposerHistoryLookup.read(ordinary, cursor: nil, load: { _, _ in
            calls += 1
            return self.page(false)
        }, preview: { _ in XCTFail("Ordinary text search needs no provisional page") })
        XCTAssertEqual(calls, 1)
    }
}
