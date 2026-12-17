// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import VaporApp
import VaporMacCore
@testable import VaporUI

@MainActor final class MeetingNoteLibraryTests: XCTestCase {
    // spec[verify writing.meeting.recovery]
    func testPhoneLibraryRequiresTheCurrentVisitAndRejectsAnotherHost() async throws {
        @MainActor final class Access { var active = true }
        let access = Access()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = DeviceMeetingNotes(root: folder)
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let session = try note("former").subject
        let entry = MeetingNote(subject: session, id: uuid, title: "Debrief", transcript: "Discuss later", source: .ios, timing: nil)
        try await storage.save(entry, mode: mode)
        let reader = MeetingNoteLibrary(host: "east", mode: mode, device: storage, isCurrent: { access.active })
        let rows = try await reader.page(offset: 0)
        let listed = try XCTUnwrap(rows.first)
        XCTAssertNil(listed.transcript)
        let opened = try await reader.read(listed)
        XCTAssertTrue(opened.confirms(entry))
        do {
            _ = try await reader.read(note("former", host: "west").indexEntry)
            XCTFail("Another Mac’s note must not be opened.")
        } catch {}
        access.active = false
        do {
            _ = try await reader.read(listed)
            XCTFail("A closed visit must not open a note.")
        } catch is CancellationError {}
        do {
            try await reader.forget(opened)
            XCTFail("A closed visit must not delete a note.")
        } catch is CancellationError {}
        access.active = true
        try await reader.forget(opened)
        let after = try await reader.page(offset: 0)
        XCTAssertTrue(after.isEmpty)
    }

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

    private func indexEntries(_ subject: MeetingNote.Subject) -> [MeetingNote] {
        (0..<100).map { number in
            var entry = MeetingNote(subject: subject, id: UUID(), title: "Debrief \(number)", transcript: "",
                                    source: .ios, timing: nil)
            entry.created_at = 5_000
            return entry.indexEntry
        }
    }

    func testSessionAndDeviceListingsKeepDifferentPageContracts() async throws {
        let session = try note("one").subject
        let entries = indexEntries(session)
        @MainActor final class Calls { var offsets: [Int] = [] }
        let calls = Calls()
        let source = MeetingNoteSource(device: .mac, connection: connection, sessions: { [] },
            save: { _, _ in throw CancellationError() }, page: { scope, offset in
                XCTAssertEqual(scope, session)
                calls.offsets.append(offset)
                return offset == 0 ? entries : [entries[0]]
            }, read: { _, _ in throw CancellationError() }, forget: { _, _ in throw CancellationError() })
        var listing = MeetingNoteIndex()
        try listing.append(try await source.list(session), at: 0, paged: true)
        XCTAssertEqual(calls.offsets, [0])
        XCTAssertEqual(listing.matches("DEBRIEF 99").count, 1)
        XCTAssertFalse(listing.canAdvance("absent"))
        XCTAssertTrue(listing.canAdvance("DEBRIEF 99"))
        let next = try XCTUnwrap(listing.nextOffset)
        let repeated = try await source.list(session, offset: next)
        XCTAssertThrowsError(try listing.append(repeated, at: next, paged: true))
        XCTAssertEqual(listing.rows, entries)
        XCTAssertEqual(calls.offsets, [0, 100])
        let elsewhere = try note("one", host: "west").subject
        do {
            _ = try await source.list(elsewhere)
            XCTFail("Another host received the session read.")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .coderInvalidValue) }
        XCTAssertEqual(calls.offsets, [0, 100])

        let local = MeetingNoteSource(device: .ios, visit: UUID(), sessions: { [] },
            save: { _, _ in throw CancellationError() }, list: { _ in entries },
            read: { _, _ in throw CancellationError() }, forget: { _, _ in throw CancellationError() })
        var device = MeetingNoteIndex()
        try device.append(try await local.list(session), at: 0, paged: false)
        XCTAssertNil(device.nextOffset)
        XCTAssertEqual(device.rows, entries)
        do {
            _ = try await local.list(session, offset: next)
            XCTFail("A device-local index cannot ask for another page.")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .coderInvalidValue) }
    }

    private func list(in view: NSView) -> VaporOverlayScrollView? {
        if let scroll = view as? VaporOverlayScrollView { return scroll }
        for child in view.subviews { if let scroll = list(in: child) { return scroll } }
        return nil
    }

    private func show(_ panel: some View, test: @MainActor (NSWindow, NSView) throws -> Void) rethrows {
        let host = NSHostingView(rootView: panel.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 620, height: 340)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil }
        try test(window, host)
    }

    // spec[verify app.notes.save] spec[verify ui.surfaces.shared]
    func testScrollingTheSaveChooserRevealsLaterSessionsWithoutSaving() throws {
        let sessions = try (0..<64).map { n in
            let session = TaskRecord(id: "session-\(n)", prompt: "Review the launch", title: "Debrief \(n)", provider: .codex,
                cwd: "/example", project: "demo", rexSession: "shell", sessionId: "wrapper", state: .working,
                headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 2)
            let scope = FieldSubject(kind: .session, id: session.id, host: "east", project: session.project)
            return try XCTUnwrap(MeetingNoteSource.Destination(session, scope: scope))
        }
        let source = MeetingNoteSource(device: .menu, sessions: { sessions }, save: { _, _ in XCTFail("Unexpected save") },
            list: { _ in throw CancellationError() }, read: { _, _ in throw CancellationError() },
            forget: { _, _ in throw CancellationError() })
        let draft = CurrentPromptDraft()
        draft.appendSpeech("Next steps", id: uuid)
        let item = try XCTUnwrap(draft.transcripts.first)
        try show(SaveMeetingNote(source: source, draft: draft, item: item, cancel: {})) { _, host in
            _ = try SnapshotRenderer.element(in: host, id: "vapor.notes.session.session-0", inScroll: true)
            let document = try XCTUnwrap(list(in: host)?.documentView)
            let initial = document.bounds.height
            try SnapshotRenderer.scrollNoteLibrary(in: host) { document.bounds.height > initial * 1.5 }
            let last = try SnapshotRenderer.element(in: host, id: "vapor.notes.session.session-63", inScroll: true, enabled: true)
            XCTAssertTrue(last.accessibilityPerformPress?() == true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.notes.save", enabled: true)
            XCTAssertEqual(draft.body.text, "Next steps")
        }
    }

    // spec[verify app.notes.open]
    func testNoMatchesNeedsAPressAndDenialStopsSearch() throws {
        @MainActor final class Calls { var offsets: [Int] = [] }
        let calls = Calls()
        let session = try note("one").subject
        let entries = indexEntries(session)
        let source = MeetingNoteSource(device: .mac, connection: connection, sessions: { [] },
            save: { _, _ in throw CancellationError() }, page: { _, offset in
                calls.offsets.append(offset)
                if offset == 0 { return entries }
                throw VaporClientError.httpError(statusCode: 403, message: "")
            }, read: { _, _ in throw CancellationError() }, forget: { _, _ in throw CancellationError() })
        try show(MeetingNotesPanel(source: source, subject: session, target: nil)) { window, host in
            _ = try SnapshotRenderer.element(in: host, id: "vapor.notes.open.one." + entries[0].id, inScroll: true)
            let field = try XCTUnwrap(SnapshotRenderer.visibleTextField(in: host, placeholder: "Find a note by title"))
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText("absent", replacementRange: NSRange(location: 0, length: 0))
            XCTAssertTrue(window.makeFirstResponder(nil))
            let search = try SnapshotRenderer.element(in: host, text: "Search older notes", inScroll: true, enabled: true)
            XCTAssertEqual(calls.offsets, [0])
            XCTAssertTrue(search.accessibilityPerformPress?() == true)
            _ = try SnapshotRenderer.element(in: host, text: "Couldn’t load Notes. Refresh to try again.")
            XCTAssertNil(SnapshotRenderer.visibleTextField(in: host, placeholder: "Find a note by title"))
            XCTAssertEqual(calls.offsets, [0, 100])
        }
    }

    // spec[verify app.notes.open]
    func testDeniedDetailWithdrawsTheIndexUntilExplicitRefresh() throws {
        @MainActor final class Calls { var offsets: [Int] = [] }
        let entry = try note("one").indexEntry
        for status in [401, 403, 404] {
            let calls = Calls()
            let source = MeetingNoteSource(device: .mac, connection: connection, sessions: { [] },
                save: { _, _ in throw CancellationError() }, page: { _, offset in
                    calls.offsets.append(offset)
                    return calls.offsets.count == 1 ? [entry] : []
                }, read: { _, _ in throw VaporClientError.httpError(statusCode: status, message: "") },
                forget: { _, _ in throw CancellationError() })
            try show(MeetingNotesPanel(source: source, subject: entry.subject, target: nil)) { _, host in
                @MainActor func press(_ id: String) throws {
                    let control = try SnapshotRenderer.element(in: host, id: "vapor.notes." + id, enabled: true)
                    XCTAssertTrue(control.accessibilityPerformPress?() == true)
                }
                try press("open.one." + entry.id)
                _ = try SnapshotRenderer.element(in: host, text: "This note isn’t available. Check All notes or refresh.")
                try press("back")
                _ = try SnapshotRenderer.element(in: host, text: "Couldn’t load Notes. Refresh to try again.")
                XCTAssertEqual(calls.offsets, [0])
                try press("refresh")
                _ = try SnapshotRenderer.element(in: host, text: "No saved notes.")
                XCTAssertEqual(calls.offsets, [0, 0])
            }
        }
    }

    // spec[verify writing.meeting.recovery] spec[verify ui.surfaces.shared]
    func testLibraryScrollRetriesTheSameOffsetAndBackKeepsTheOpenedRow() throws {
        @MainActor final class Calls {
            var offsets = [Int]()
            var reads = 0
        }
        let calls = Calls()
        let notes = try (0...100).map { try note("meeting-\($0)") }
        let selected = try XCTUnwrap(notes.last)
        var source = MeetingNoteSource(device: .menu, sessions: { [] }, save: { _, _ in throw CancellationError() },
                                       list: { _ in throw CancellationError() }, read: { _, _ in throw CancellationError() },
                                       forget: { _, _ in throw CancellationError() })
        source.library = MeetingNoteLibrary(connection: connection, isCurrent: { true }) { action, bytes in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            switch action {
            case .library:
                let offset = try XCTUnwrap(body["offset"] as? Int)
                calls.offsets.append(offset)
                if calls.offsets.count == 2 { throw URLError(.networkConnectionLost) }
                let entries = notes.dropFirst(offset).prefix(100).map(\.indexEntry)
                return try JSONEncoder().encode(Page(notes: entries))
            case .read:
                calls.reads += 1
                XCTAssertEqual((body["subject"] as? [String: String])?["id"], selected.subject.id)
                return try JSONEncoder().encode(selected)
            case .forget:
                XCTFail("Reading a list must not change a note.")
                throw CancellationError()
            }
        }
        let view = MeetingControls(meeting: CurrentPromptDraft().meeting, busy: false, recording: false,
                                   start: { XCTFail("Unexpected recording") }, stop: {})
            .environment(\.meetingNotes, source).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 334, height: 340)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil }
        func press(_ id: String, inScroll: Bool = false) throws {
            let control = try SnapshotRenderer.element(in: host, id: "vapor.notes." + id, inScroll: inScroll, enabled: true)
            XCTAssertTrue(control.accessibilityPerformPress?() == true)
        }
        try press("library")
        _ = try SnapshotRenderer.element(in: host, id: "vapor.notes.open.meeting-0." + notes[0].id, inScroll: true)
        let scroll = try XCTUnwrap(list(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        let initialHeight = document.bounds.height
        XCTAssertEqual(calls.offsets, [0])
        try SnapshotRenderer.scrollNoteLibrary(in: host) { calls.offsets.count >= 2 }
        XCTAssertGreaterThan(document.bounds.height, 2 * initialHeight)
        let retry = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
        XCTAssertEqual(calls.offsets, [0, 100])
        XCTAssertEqual(calls.reads, 0)
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        try SnapshotRenderer.scrollNoteLibrary(in: host) { calls.offsets.count >= 3 }
        let id = "open." + selected.subject.id + "." + selected.id
        let y = clip.bounds.minY
        try press(id, inScroll: true)
        _ = try SnapshotRenderer.element(in: host, text: "Forget…", enabled: true)
        try press("back")
        _ = try SnapshotRenderer.element(in: host, id: "vapor.notes." + id, inScroll: true, enabled: true)
        XCTAssertTrue(list(in: host)?.contentView === clip)
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
        XCTAssertEqual(calls.offsets, [0, 100, 100])
        XCTAssertEqual(calls.reads, 1)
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
