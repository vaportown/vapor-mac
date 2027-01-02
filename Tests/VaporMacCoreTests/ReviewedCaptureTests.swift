// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class ReviewedCaptureTests: XCTestCase {
    // spec[verify compose.send.observed-revision]
    func testSendFollowsTheOfferedModelAndExactEligibleComputers() {
        let account = UUID(), visit = UUID()
        func mac(_ id: String, _ name: String, _ load: Int = 0, online: Bool = true) -> HostSummary {
            HostSummary(hostId: id, name: name, online: online, lastSeenSecs: UInt64(load),
                        projectCount: load, activeTasks: load)
        }
        func offer(_ rows: [HostSummary], host: String? = nil, project: String = "caf\u{e9}",
                   model: SessionModelPreference = .init(), signedIn: UUID? = nil,
                   document: UUID? = nil, context: Bool = false) -> CompanionSendTarget {
            CompanionSendTarget(account: signedIn ?? account, visit: document ?? visit, host: host,
                                project: project, model: model, hosts: rows, projects: [], hasContext: context)
        }
        let a = mac("a", "Studio"), b = mac("b", "Laptop")
        let auto = offer([a, b])
        XCTAssertEqual(auto, offer([b, mac("a", "Studio", 9), mac("c", "Work", online: false)]))
        XCTAssertNotEqual(auto, offer([a]))
        XCTAssertNotEqual(auto, offer([a, mac("b", "Laptop", online: false)]))
        XCTAssertNotEqual(auto, offer([a, mac("c", "Laptop")]))
        let pinned = offer([a, b], host: "a")
        XCTAssertEqual(pinned, offer([a], host: "a"))
        XCTAssertNotEqual(pinned, offer([a]))
        XCTAssertNotEqual(pinned, offer([mac("a", "Home")], host: "a"))
        XCTAssertNotEqual(pinned, offer([a], host: "a", model: .init(ultra: true)))
        XCTAssertNotEqual(pinned, offer([a], host: "a", model: .init(choice: .light)))
        XCTAssertNotEqual(pinned, offer([a], host: "a", project: "cafe\u{301}"))
        XCTAssertNotEqual(pinned, offer([a], host: "a", signedIn: UUID()))
        XCTAssertNotEqual(pinned, offer([a], host: "a", document: UUID()))
        XCTAssertNotEqual(pinned, offer([a], host: "a", context: true))
        XCTAssertNotEqual(offer([mac("caf\u{e9}", "Work")]), offer([mac("cafe\u{301}", "Work")]))
    }

    // spec[verify compose.send.observed-revision]
    func testSendTracksTheProjectOnEachOnlineComputer() {
        let account = UUID(), visit = UUID()
        let hosts = ["a", "b", "away"].map {
            HostSummary(hostId: $0, name: $0, online: $0 != "away", lastSeenSecs: 0,
                        projectCount: 1, activeTasks: 0)
        }
        func folder(_ host: String?, _ path: String = "/Sample", name: String = "Sample", active: Bool = false) -> ProjectInfo {
            ProjectInfo(name: name, path: path, activeRexSession: active, hostId: host)
        }
        func offer(_ paths: [ProjectInfo], host: String? = nil, project: String? = "Sample") -> CompanionSendTarget {
            CompanionSendTarget(account: account, visit: visit, host: host, project: project,
                                model: .init(), hosts: hosts, projects: paths, hasContext: false)
        }
        let a = folder("a"), b = folder("b")
        XCTAssertTrue(offer([a]).projectAvailable)
        XCTAssertFalse(offer([b], host: "a").projectAvailable)
        XCTAssertFalse(offer([folder("away"), folder(nil), folder("a", name: "Other")]).projectAvailable)
        XCTAssertTrue(offer([], project: nil).projectAvailable)
        XCTAssertNotEqual(offer([a]), offer([b]))
        XCTAssertNotEqual(offer([a]), offer([a, b]))
        XCTAssertNotEqual(offer([a], host: "a"), offer([folder("a", "/other/Sample")], host: "a"))
        XCTAssertNotEqual(offer([folder("a", "/caf\u{e9}"), b]), offer([folder("a", "/cafe\u{301}"), b]))
        XCTAssertNotEqual(offer([a, folder("b", "/old")]), offer([b, folder("a", "/old")]))
        XCTAssertEqual(offer([a, b]), offer([b, folder("a", active: true), folder("away")]))
        XCTAssertEqual(offer([a], host: "a"), offer([a, b], host: "a"))
        XCTAssertEqual(offer([a], project: nil), offer([b], project: nil))
    }

    // spec[verify files.ingest.bytes-not-paths]
    func testRoutedDispatchCarriesOnlyTypeAndBytes() throws {
        let capture = try XCTUnwrap(ReviewedCapture(kind: .text, data: Data("hello".utf8)))
        let request = DispatchRequest(prompt: "Review", hostId: "desk", route: .init(), capture: capture)
        let json = try JSONEncoder().encode(request)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(fields["capture"] as? [String: String], ["kind": "text", "data": "aGVsbG8="])
        XCTAssertEqual(try JSONDecoder().decode(DispatchRequest.self, from: json), request)
        let legacy = try JSONDecoder().decode(DispatchRequest.self, from: Data(#"{"prompt":"Review"}"#.utf8))
        XCTAssertNil(legacy.capture)
    }

    func testLimitsAndTypeMismatches() {
        let full = Data(repeating: 65, count: ReviewedCapture.maximumBytes)
        XCTAssertNotNil(ReviewedCapture(kind: .text, data: full))
        XCTAssertNil(ReviewedCapture(kind: .text, data: full + [65]))
        XCTAssertNil(ReviewedCapture(kind: .text, data: Data([0xff])))
        XCTAssertNil(ReviewedCapture(kind: .text, data: Data([0])))
        XCTAssertNil(ReviewedCapture(kind: .text, data: Data()))
        XCTAssertNil(ReviewedCapture(kind: .jpeg, data: full))
        XCTAssertNil(ReviewedCapture(kind: .pdf, data: full))
        XCTAssertThrowsError(try JSONDecoder().decode(ReviewedCapture.self, from: Data(#"{"kind":"text","data":""}"#.utf8)))
    }

    // spec[verify naming.compat.features]
    func testNeverFallsBackWhenThePairedHostLacksCaptureOrChangesIdentity() throws {
        func route(_ host: String, _ features: [String], needsFile: Bool = true) throws -> SessionModelPreference {
            try ReviewedCapture.route(.init(), host: "desk", features: .init(version: nil, features: features, host: host),
                                      needsFile: needsFile)
        }
        let base = ["dispatch-model-selection"]
        let both = base + [ReviewedCapture.feature]
        XCTAssertThrowsError(try ReviewedCapture.route(.init(), host: "caf\u{e9}",
            features: .init(version: nil, features: both, host: "cafe\u{301}"), needsFile: true))
        XCTAssertThrowsError(try route("other", both))
        XCTAssertThrowsError(try route("desk", base))
        XCTAssertThrowsError(try route("desk", [ReviewedCapture.feature]))
        XCTAssertEqual(try route("desk", base, needsFile: false), .init())
        XCTAssertEqual(try route("desk", both), .init())
    }
}

extension CurrentPromptDraftTests {
    func testDraftPreservesCaptureAcrossClosingAndRejectsStaleSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("active")
        let draft = CurrentPromptDraft(file: url)
        let capture = try XCTUnwrap(ReviewedCapture(kind: .text, data: Data("hello".utf8)))
        draft.edit(capture: capture)
        XCTAssertFalse(draft.body.isEmpty)
        XCTAssertTrue(draft.flush())
        let reopened = CurrentPromptDraft(file: url)
        XCTAssertEqual(reopened.body.capture, capture)
        let sent = reopened.revision
        reopened.edit(capture: nil)
        XCTAssertFalse(reopened.consume(revision: sent))
        XCTAssertNil(reopened.body.capture)
        XCTAssertTrue(reopened.flush())
    }
}

#if canImport(CryptoKit)
extension CurrentPromptDraftTests {
    func testShortcutContextIsBoundBeforeReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = PromptShareInbox(root: root)
        let scope = String(repeating: "a", count: 64)
        XCTAssertThrowsError(try inbox.stageContext(String(repeating: "b", count: 4097), for: scope))
        XCTAssertThrowsError(try inbox.stageContext("   ", for: scope))
        try inbox.stageContext("At the station", for: scope)
        XCTAssertNil(try inbox.next(for: String(repeating: "b", count: 64)))
        XCTAssertThrowsError(try inbox.stageContext("Repeated", for: scope))
        let id = try XCTUnwrap(inbox.next(for: scope))
        XCTAssertEqual(try inbox.read(id, for: scope).capture?.data, Data("At the station".utf8))
        try inbox.discard(id, for: scope)
        XCTAssertNil(try inbox.next(for: scope))
    }

    func testShareTransfersOneFileWithoutOverwritingAnotherDraftOrCrossingPairings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = PromptShareInbox(root: root.appendingPathComponent("shares"))
        let url = try XCTUnwrap(URL(string: "https://relay.test"))
        let mode = RelayConnectionMode.cloudRelay(baseURL: url, token: "fixture")
        let draft = CurrentPromptDraft(paired: mode, root: root)
        let other = CurrentPromptDraft(paired: .cloudRelay(baseURL: url, token: "other"), root: root)
        draft.edit(text: "Review this")
        let existing = try XCTUnwrap(ReviewedCapture(kind: .text, data: Data("selected file".utf8)))
        let staged = try XCTUnwrap(ReviewedCapture(kind: .pdf, data: Data("%PDF-1.7".utf8)))
        draft.edit(capture: existing)
        XCTAssertThrowsError(try inbox.stage("", kind: .attachment))
        XCTAssertThrowsError(try inbox.stage("conflict", kind: .text, capture: staged))
        let id = try inbox.stage("", kind: .attachment, capture: staged)
        XCTAssertThrowsError(try PromptShareTransfer.append(id, from: inbox, to: draft))
        XCTAssertEqual(draft.body.capture, existing)
        XCTAssertNil(try PromptShareTransfer.next(in: inbox, draft: other))
        draft.edit(capture: nil)
        try PromptShareTransfer.append(id, from: inbox, to: draft)
        XCTAssertTrue(draft.flush())
        let reopened = CurrentPromptDraft(paired: mode, root: root)
        XCTAssertEqual(reopened.body.text, "Review this")
        XCTAssertEqual(reopened.body.capture, staged)
        XCTAssertNil(try PromptShareTransfer.next(in: inbox, draft: reopened))
    }
}
#endif
