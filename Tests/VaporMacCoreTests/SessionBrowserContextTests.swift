// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore

final class SessionBrowserContextTests: XCTestCase {
    private let request = String(repeating: "e", count: 64)
    private let owner = BrowserSessionLink(sessionId: "wrapper-4", taskId: "task-9")

    func testAWrapperCanContinueButAProfileOrSimilarIDCannotClaimATab() {
        XCTAssertTrue(owner.belongs(to: owner))
        XCTAssertTrue(BrowserSessionLink(sessionId: "wrapper-4").belongs(to: owner))
        XCTAssertFalse(owner.belongs(to: .init(sessionId: "wrapper-4")))
        for other in [BrowserSessionLink(), .init(sessionId: ""), .init(taskId: "task-9 "),
                      .init(sessionId: "wrapper-4", taskId: "task-90"), .init(sessionId: "profile"),
                      .init(sessionId: "wrapper-4\n"), .init(sessionId: "wrapper-40", taskId: "task-9")] {
            XCTAssertFalse(other.belongs(to: owner))
        }
    }

    func testLocalCommandsMatchBrowserAndOnlyCarryTheTabReference() throws {
        let document = UUID().uuidString
        let command = SessionBrowserCommand.sessionTabAction(tabId: "tab-3", documentId: document, link: owner,
                                                             action: "focus", requestId: request)
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? NSDictionary
        XCTAssertEqual(wire, ["sessionTabAction": ["tabId": "tab-3", "documentId": document,
            "link": ["sessionId": "wrapper-4", "taskId": "task-9"], "action": "focus", "requestId": request]])
        let list = try JSONEncoder().encode(SessionBrowserCommand.sessionTabs)
        XCTAssertEqual(String(decoding: list, as: UTF8.self), #"{"sessionTabs":{}}"#)
    }

    func testTabDataExcludesAddressDetailsAndUnconfirmedSelections() {
        let document = UUID().uuidString
        func tab(_ origin: String, _ selected: String? = nil, busy: Bool = false, enabled: Bool = true) -> SessionBrowserTab {
            .init(tabId: "report", link: owner, documentId: document, origin: origin, profile: "work",
                  requestId: busy ? request : nil, requestKind: busy ? "pick" : nil, canPick: enabled, canPreview: enabled,
                  selection: selected.map { .init(id: $0, element: .init(tag: "button", selector: "body>button")) })
        }
        XCTAssertTrue(tab("https://example.org", UUID().uuidString).wellFormed)
        XCTAssertTrue(tab("http://localhost:3000").wellFormed)
        XCTAssertTrue(tab("about:blank", enabled: false).wellFormed)
        XCTAssertTrue(tab("Private tab", busy: true, enabled: false).wellFormed)
        for input in ["https://example.org/private", "https://example.org?q=query", "https://example.org#private",
                      "https://user@example.org", "file:///tmp", "Private tab", "about:blank", "data:text/plain,example"] {
            XCTAssertFalse(tab(input).wellFormed)
        }
        XCTAssertFalse(tab("https://example.org", document).wellFormed)
        XCTAssertFalse(tab("https://example.org", "not-a-reference").wellFormed)
        XCTAssertFalse(tab("https://example.org", busy: true).wellFormed)
        XCTAssertFalse(tab("https://example.org", UUID().uuidString, busy: true, enabled: false).wellFormed)
    }

    func testOnlyApprovedReactContextRoundTrips() throws {
        let sample = #"{"tag":"button","selector":"body>button","react":{"components":["ExportButton","Report"],"source":"ExportButton.tsx:17:8"}}"#
        func decode(_ json: String) throws -> BrowserPickedElement {
            try JSONDecoder().decode(BrowserPickedElement.self, from: Data(json.utf8))
        }
        let picked = try decode(sample)
        let encoded = try JSONEncoder().encode(picked)
        XCTAssertTrue(String(decoding: encoded, as: UTF8.self).contains("ExportButton.tsx:17:8"))
        let dom = try decode(#"{"tag":"button","selector":"body>button"}"#)
        XCTAssertNotEqual(dom, picked)
        for name in ["", "A", "two words", "Button\\n", "Export/Report", String(repeating: "X", count: 49)] {
            XCTAssertThrowsError(try decode(sample.replacingOccurrences(of: "Report", with: name)))
        }
        for source in ["", "path/App.tsx:3:1", "App.tsx:0", "App.tsx:03:1", "App.tsx:2?query", "notes.md:1"] {
            XCTAssertThrowsError(try decode(sample.replacingOccurrences(of: "ExportButton.tsx:17:8", with: source)))
        }
    }

    // spec[verify notification.browser.private]
    func testOneSessionOneRowEvenWithSimultaneousPermissionAndBrowserRequests() throws {
        let fields: [String: JSONValue] = [
            "request_id": .string(request), "kind": .string("handoff"), "primary": .bool(false),
            "shared": .bool(true), "count": .int(2), "since_secs": .int(22)
        ]
        var row = TaskRecord(id: "task-9", prompt: "", title: "Report", provider: .codex, cwd: "", project: "",
                             rexSession: "", sessionId: "wrapper-4", state: .working, headline: "",
                             createdAtSecs: 1, updatedAtSecs: 21, hostId: "desk",
                             attention: .init(kind: .permission, message: "Review changes", sinceSecs: 19),
                             facets: ["vapor.browser": .object(fields)])
        let need = try XCTUnwrap(row.browserNeed)
        XCTAssertTrue(need.shared)
        XCTAssertFalse(need.primary)
        XCTAssertEqual(need.count, 2)
        XCTAssertEqual(TaskPresentation.groups([row]).needsYou, [row])
        XCTAssertEqual(row.attention?.kind, .permission)
        for (key, value) in [("kind", JSONValue.string("pick")), ("count", .int(0)), ("count", .int(65)),
                              ("primary", .string("true")), ("request_id", .string(UUID().uuidString)),
                              ("request_id", .string(String(repeating: "Z", count: 64)))] {
            row.facets["vapor.browser"] = .object(fields.merging([key: value]) { _, replacement in replacement })
            XCTAssertNil(row.browserNeed)
        }
    }
}
