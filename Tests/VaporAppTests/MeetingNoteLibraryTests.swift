// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation
import XCTest
@testable import VaporApp
import VaporMacCore
@testable import VaporUI

@MainActor final class MeetingNoteLibraryTests: XCTestCase {
    func testMeetingControlsFollowMicrophoneWhileTranscriptFinishes() throws {
        XCTAssertNil(MeetingCaptureStatus(recording: false, active: false, finishing: false))
        let preparing = try XCTUnwrap(MeetingCaptureStatus(recording: true, active: false, finishing: false))
        XCTAssertEqual(preparing.heading, "Preparing meeting…")
        XCTAssertEqual(preparing.action, "Cancel")
        let live = try XCTUnwrap(MeetingCaptureStatus(recording: true, active: true, finishing: false))
        XCTAssertEqual(live.heading, "Meeting · microphone")
        XCTAssertEqual(live.action, "Stop meeting")
        for recording in [false, true] {
            let finishing = try XCTUnwrap(MeetingCaptureStatus(recording: recording, active: true, finishing: true))
            XCTAssertEqual(finishing.heading, "Finishing meeting transcript…")
            XCTAssertNil(finishing.action)
        }
    }

    private let uuid = UUID()
    private let connection = MeetingNoteLibrary.Connection(host: "east", generation: 1)
    private struct Page: Encodable { let notes: [MeetingNote] }

    private func note(_ session: String, host: String = "east") throws -> MeetingNote {
        let scope = FieldSubject(kind: .session, id: session, host: host, project: "demo")
        var value = MeetingNote(subject: try .init(scope), id: uuid, title: "Debrief", transcript: "Next steps",
                                source: .menu, timing: nil)
        value.created_at = 5_000
        return value
    }

    // spec[verify writing.meeting.recovery]
    func testLibraryReadsAndRemovesOnlyTheOriginalSessionAndUUID() async throws {
        let first = try note("one")
        let second = try note("two")
        @MainActor final class Calls { var actions = [MeetingNoteLibrary.Action]() }
        let calls = Calls()
        let library = MeetingNoteLibrary(connection: connection, isCurrent: { true }) { action, bytes in
            calls.actions.append(action)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            if action == .library {
                XCTAssertEqual(Set(body.keys), ["host_id", "offset"])
                XCTAssertEqual(body["host_id"] as? String, "east")
                XCTAssertEqual(body["offset"] as? Int, 100)
                return try JSONEncoder().encode(Page(notes: [first.indexEntry, second.indexEntry]))
            }
            XCTAssertEqual(Set(body.keys), ["subject", "id"])
            XCTAssertEqual(body["id"] as? String, second.id)
            XCTAssertEqual(body["subject"] as? [String: String], ["host_id": "east", "kind": "session", "id": "two"])
            if action == .read { return try JSONEncoder().encode(second) }
            return Data(#"{"removed":true}"#.utf8)
        }
        let values = try await library.page(offset: 100)
        XCTAssertEqual(values, [first.indexEntry, second.indexEntry])
        let selected = try await library.read(try XCTUnwrap(values.last))
        XCTAssertEqual(selected, second)
        try await library.forget(selected)
        XCTAssertEqual(calls.actions, [.library, .read, .read, .forget])
    }

    func testLibraryHostAndNoteIdentitiesUseTheExactWireBytes() throws {
        let first = MeetingNoteLibrary.Connection(host: "desk-K", generation: 4)
        let replacement = MeetingNoteLibrary.Connection(host: "desk-\u{212A}", generation: 4)
        XCTAssertNotEqual(first, replacement)
        let item = try note("session-K")
        let bytes = String(decoding: try JSONEncoder().encode(item), as: UTF8.self)
            .replacingOccurrences(of: "session-K", with: "session-\u{212A}")
        XCTAssertThrowsError(try MeetingNote.receipt(Data(bytes.utf8), for: item.subject, id: item.id))
    }

    func testRejectsLeakedTextWrongHostDuplicatesAndOversizedPages() async throws {
        let value = try note("one")
        let other = try note("two", host: "west")
        for rows in [[value], [other.indexEntry], [value.indexEntry, value.indexEntry],
                     try (0...100).map { try note(String($0)).indexEntry }] {
            let library = MeetingNoteLibrary(connection: connection, isCurrent: { true }) { _, _ in
                try JSONEncoder().encode(Page(notes: rows))
            }
            do {
                _ = try await library.page(offset: 0)
                XCTFail("Accepted an invalid local index.")
            } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
        }
    }

    func testReplacementAndWithdrawalLeaveNothingToDelete() async throws {
        let opened = try note("one")
        var changed = opened
        changed.transcript = "A different transcript"
        var later = opened
        later.created_at = 5_001
        let elsewhere = try note("two")
        for replacement in [changed, later, elsewhere] {
            let library = MeetingNoteLibrary(connection: connection, isCurrent: { true }) { action, _ in
                XCTAssertEqual(action, .read)
                return try JSONEncoder().encode(replacement)
            }
            do {
                try await library.forget(opened)
                XCTFail("Deleted a different note.")
            } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
        }

        @MainActor final class Access { var current = true }
        let access = Access()
        let library = MeetingNoteLibrary(connection: connection, isCurrent: { access.current }) { action, _ in
            XCTAssertTrue(access.current)
            XCTAssertEqual(action, .read)
            access.current = false
            return try JSONEncoder().encode(opened)
        }
        for _ in 0..<2 {
            do {
                _ = try await library.read(opened.indexEntry)
                XCTFail("Displayed a note after a connection change.")
            } catch { XCTAssertTrue(error is CancellationError) }
        }
    }
}
#endif
