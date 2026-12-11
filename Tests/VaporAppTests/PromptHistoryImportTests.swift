// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

private final class DifferentHistoryHost: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.path == "/v1/hosts",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            XCTFail("Unexpected import identity request")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let other = HostSummary(hostId: "other-mac", name: "Mac", online: true, lastSeenSecs: 1,
                                projectCount: 0, activeTasks: 0)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONEncoder().encode([other])) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor final class PromptHistoryImportTests: XCTestCase {
    private func window() throws -> PromptHistoryImport.Window {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let march8 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let march10 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 10)))
        let window = try XCTUnwrap(PromptHistoryImport.Window(host: "test-mac", from: march8, through: march8,
                                                               now: march10, calendar: calendar))
        XCTAssertEqual(window.before - window.after, 23 * 3600)
        let current = try XCTUnwrap(PromptHistoryImport.Window(host: "test-mac", from: march8, through: march10,
                                                                now: march8, calendar: calendar))
        XCTAssertEqual(current.before, current.after + 1)
        return window
    }

    private func reply(_ window: PromptHistoryImport.Window, apply: Bool, changes: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["mode": apply ? "applied" : "dry_run", "after": window.after,
                                                    "before": window.before, apply ? "changed" : "admissible": changes,
                                                    "unavailable": 1])
    }

    func testReviewAndApplyUseOneFixedWindowAndPreventConcurrentOrRepeatedWrites() async throws {
        let model = PromptHistoryImport(), window = try window()
        let preview = try reply(window, apply: false, changes: 3), applied = try reply(window, apply: true, changes: 2)
        var reads = 0, writes = 0
        await model.preview(window) { selected, apply in
            reads += 1
            XCTAssertEqual(selected.arguments(apply: apply), ["history", "import", "--after", String(window.after),
                           "--before", String(window.before), "--refresh-changed-sources"])
            await model.apply(on: window.host) { _, _ in XCTFail("Cannot apply while previewing"); return Data() }
            return preview
        }
        await model.apply(on: window.host) { selected, apply in
            writes += 1
            XCTAssertTrue(apply)
            XCTAssertEqual(selected, window)
            XCTAssertEqual(selected.arguments(apply: apply).last, "--apply")
            await model.apply(on: window.host) { _, _ in XCTFail("Duplicate apply"); return Data() }
            return applied
        }
        await model.apply(on: window.host) { _, _ in XCTFail("Repeated write"); return Data() }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(model.phase, .finished(window, try .init(applied, window: window, apply: true)))
    }

    func testWrongHostDateEditsAndZeroChangesInvalidateApply() async throws {
        let model = PromptHistoryImport(), window = try window()
        let preview = try reply(window, apply: false, changes: 2)
        await model.preview(window) { _, _ in preview }
        await model.apply(on: "other-mac") { _, _ in XCTFail("Wrong host"); return Data() }
        XCTAssertEqual(model.phase, .idle)
        await model.preview(window) { _, _ in preview }
        model.lastDay = model.lastDay.addingTimeInterval(3600)
        await model.apply(on: window.host) { _, _ in XCTFail("Edited dates"); return Data() }
        let empty = try reply(window, apply: false, changes: 0)
        await model.preview(window) { _, _ in empty }
        await model.apply(on: window.host) { _, _ in XCTFail("Empty plan"); return Data() }
    }

    func testSwitchingHostsWhileTheLocalCommandFinishesKeepsItsReceiptOnTheOriginalMac() async throws {
        let model = PromptHistoryImport(), window = try window()
        let preview = try reply(window, apply: false, changes: 1)
        await model.preview(window) { _, _ in preview }
        let applied = try reply(window, apply: true, changes: 1)
        await model.apply(on: window.host) { _, _ in
            model.reset() // A host change while the originally authorized process is finishing.
            XCTAssertTrue(model.busy)
            XCTAssertEqual(model.phase(for: "different-host"), .idle)
            return applied
        }
        XCTAssertEqual(model.phase(for: "different-host"), .idle)
        XCTAssertEqual(model.phase(for: window.host), .finished(window, try .init(applied, window: window, apply: true)))
    }

    func testClientConfirmsLiveDefaultHostBeforeStartingTheInstalledImporter() async throws {
        let window = try window()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DifferentHistoryHost.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session, useNativeTransport: false)
        do {
            _ = try await CloudHostLinker.importPromptHistory(window, apply: true, client: client)
            XCTFail("Unexpected import on changed host")
        } catch let VaporClientError.httpError(code, message) {
            XCTAssertEqual(code, 0)
            XCTAssertEqual(message, "The selected Mac changed.")
        }
    }

    func testIncorrectOrUncertainReceiptsRequireAFreshPreview() async throws {
        let model = PromptHistoryImport(), window = try window()
        let preview = try reply(window, apply: false, changes: 2)
        let invalid = try reply(window, apply: false, changes: -1)
        await model.preview(window) { _, _ in invalid }
        XCTAssertEqual(model.phase, .failed(window, applying: false))
        let wrongWindow = try JSONSerialization.data(withJSONObject: ["mode": "dry_run", "after": 0, "before": 1])
        await model.preview(window) { _, _ in wrongWindow }
        XCTAssertEqual(model.phase, .failed(window, applying: false))
        await model.preview(window) { _, _ in preview }
        await model.apply(on: window.host) { _, _ in preview } // Lost or incompatible apply receipt.
        XCTAssertEqual(model.phase, .failed(window, applying: true))
        await model.apply(on: window.host) { _, _ in XCTFail("Must reconcile before retrying"); return Data() }
    }
}
