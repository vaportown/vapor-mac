// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class NearbyPanelLayoutTests: XCTestCase, @unchecked Sendable {
    private let subject = FieldSubject(kind: .session, id: "selected", host: "studio", project: "notes")

    private func panel(_ tabs: [String], _ focus: String? = nil) throws -> ConversationPanel {
        let header = #"{"host_id":"studio","kind":"session","id":"selected","revision":7,"tabs":["#
        let raw = header + tabs.joined(separator: ",") + #"],"focus":"# + (focus.map { "\"\($0)\"" } ?? "null") + "}"
        return try ConversationPanel.read(Data(raw.utf8), for: subject)
    }

    private let files = #"{"id":"a_1","app":"files","title":"Plans","target":"private-file","pinned":true}"#
    private let reports = #"{"id":"a_2","app":"files","title":"Reports","target":"private-pdf","pinned":false}"#
    private let music = #"{"id":"a_3","app":"music","title":"Piano","target":"private-folder","pinned":true}"#

    // spec[verify field.agent.tabs+2] spec[verify field.agent.visibility+2]
    func testApprovedOrderTwoFileViewsFocusRenamePinAndRemovePreservePersonalChoices() throws {
        let baseline = try XCTUnwrap(ConversationPanel.phone(subject).selectingOnPhone(.notes))
        let layout = try NearbyPanelLayout(panel([files, reports, music], "a_2"), for: subject)
        let data = try layout.encoded()
        let raw = String(decoding: data, as: UTF8.self)
        for secret in ["a_1", "a_2", "a_3", "private-", "selected", "studio", "notes", "revision", "target"] {
            XCTAssertFalse(raw.contains(secret))
        }
        let copy = try NearbyPanelLayout(data: data)
        let first = try XCTUnwrap(baseline.acceptingOnPhone(copy, for: subject))
        XCTAssertEqual(first.tabs.map(\.title), ["Forum", "Notes", "Plans", "Reports", "Piano"])
        XCTAssertEqual(first.tabs.map(\.isPinned), [true, true, true, false, true])
        XCTAssertEqual(first.focus, first.tabs[3].id)
        XCTAssertEqual(Set(first.tabs.map(\.id)).count, 5)
        XCTAssertTrue(first.tabs.suffix(3).allSatisfy { $0.layoutOnly && $0.localApp == nil && $0.target == nil })
        let pinned = try XCTUnwrap(first.phonePins(for: subject, selected: first.tabs[3]))
        XCTAssertEqual(pinned.tabs.map(\.title), ["Forum", "Notes", "Plans", "Piano"])
        let opening = try XCTUnwrap(first.selectingOnPhone(.files))
        XCTAssertEqual(opening.focus, "files")
        XCTAssertFalse(try XCTUnwrap(opening.tabs.last).layoutOnly)
        let edited = try XCTUnwrap(first.editingOnPhone(first.tabs[2], title: "My plan", pinned: true, position: 0))
        let pinnedReports = reports.replacingOccurrences(of: "Reports", with: "Today").replacingOccurrences(of: "false", with: "true")
        let changed = try NearbyPanelLayout(panel([music, pinnedReports], "a_2"), for: subject)
        let second = try XCTUnwrap(edited.acceptingOnPhone(changed, for: subject))
        XCTAssertEqual(second.tabs.map(\.title), ["My plan", "Forum", "Notes", "Piano", "Today"])
        XCTAssertTrue(second.tabs.allSatisfy(\.isPinned))
        XCTAssertEqual(second.focus, second.tabs.last?.id)
        XCTAssertTrue(second.tabs[0].layoutOnly)
        XCTAssertEqual(second.phoneLayoutCount, 2)
        let closed = try XCTUnwrap(second.acceptingOnPhone(NearbyPanelLayout(panel([]), for: subject), for: subject))
        XCTAssertEqual(closed.tabs.map(\.title), ["My plan", "Forum", "Notes"])
        XCTAssertEqual(closed.tabs[0], edited.tabs[0])
        XCTAssertEqual(closed.tabs[1], baseline.tabs[0])
    }

    func testOnlyBuiltinLabelsTravelAndReferencesNeverGrantARead() throws {
        let browser = #"{"id":"b","app":"browser","title":"https://example.com/private","target":"private-url"}"#
        let custom = #"{"id":"private-app","app":"custom","title":"Personal library","target":"local-id"}"#
        let note = #"{"id":"n","app":"notes","title":"starter","target":"starter"}"#
        let local = try panel([custom, browser, note], "private-app")
        let layout = try NearbyPanelLayout(local, for: subject)
        XCTAssertEqual(layout.tabs.map(\.title), ["Browser", "Notes"])
        XCTAssertNil(layout.focus)
        let raw = String(decoding: try layout.encoded(), as: UTF8.self)
        for secret in ["personal", "private", "local-id", "starter", "http", "example"] {
            XCTAssertFalse(raw.lowercased().contains(secret))
        }
        for changed in [
            FieldSubject(kind: .session, id: "new", host: "studio", project: "notes"),
            FieldSubject(kind: .session, id: "selected", host: "work", project: "notes"),
            FieldSubject(kind: .mission, id: "selected", host: "studio", project: "notes")
        ] {
            XCTAssertThrowsError(try NearbyPanelLayout(local, for: changed))
            XCTAssertNil(ConversationPanel.phone(subject).acceptingOnPhone(layout, for: changed))
        }
        for bad in [
            raw + " ", raw.replacingOccurrences(of: "Browser", with: "link.example"),
            raw.replacingOccurrences(of: "browser", with: "custom"),
            raw.replacingOccurrences(of: "Browser", with: "Bad\\u202eName"),
            raw.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"target\":\"link\"")
        ] { XCTAssertThrowsError(try NearbyPanelLayout(data: Data(bad.utf8))) }
        let full = try panel((0..<32).map { files.replacingOccurrences(of: "a_1", with: "file\($0)") })
        let all = try NearbyPanelLayout(full, for: subject)
        XCTAssertNil(ConversationPanel.phone(subject).acceptingOnPhone(all, for: subject))
    }
}
