// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

// Swift 6.0 discovers the async main-actor tests from a nonisolated Linux shim.
// The fixture stores only an immutable, Sendable subject. Drafts stay on the main actor.
final class MeetingNoteTests: XCTestCase, @unchecked Sendable {
    private let scope = FieldSubject(kind: .session, id: "session-a", host: "east", project: "paper")

    private func note(_ text: String, title: String = "Design review", id: UUID = UUID()) throws -> MeetingNote {
        MeetingNote(subject: try .init(scope), id: id, title: title, transcript: text, source: .ios,
                    timing: .init(start: Date(timeIntervalSince1970: 100), end: Date(timeIntervalSince1970: 4176)))
    }

    // spec[verify writing.meeting.recovery]
    @MainActor func testChoosingAutoWithdrawsNotesEvenWithAnExactSessionsFilterAndOnlyOneHost() async {
        let studio = HostSummary(hostId: "studio", name: "Studio", online: true,
                                 lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [studio], selectedHostId: studio.hostId)
        let draft = CurrentPromptDraft()
        func selected() -> String? { CompanionMacChoices(state).meetingHost(for: draft.body) }
        XCTAssertNil(selected())
        draft.prepareDestination(host: state.selectedHostId)
        XCTAssertEqual(selected(), studio.hostId)
        draft.edit(text: "Unsent")
        draft.setDestination(host: nil, project: nil)
        XCTAssertNil(selected())
        draft.prepareDestination(host: state.selectedHostId)
        XCTAssertNil(selected(), "Reopening the unsent draft must preserve Auto.")
        draft.setDestination(host: studio.hostId, project: nil)
        XCTAssertEqual(selected(), studio.hostId)
        state.selectedHostId = "laptop"
        XCTAssertNil(selected())
        state.selectedHostId = studio.hostId
        state.hosts = [studio, studio]
        XCTAssertNil(selected())
        state.hosts = [studio]
        state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
        XCTAssertNil(selected())
        XCTAssertEqual(draft.body.text, "Unsent")
    }

    @MainActor func testOnlyReviewedRecordingEntersThePayload() async throws {
        let draft = CurrentPromptDraft()
        draft.edit(text: "Private instructions")
        let take = UUID()
        draft.appendSpeech("Meeting minutes", id: take)
        draft.appendSpeech("Second recording", id: UUID())
        let item = try XCTUnwrap(draft.transcripts.first(where: { $0.id == take }))
        let value = try note(XCTUnwrap(item.text(in: draft.body.text)), id: item.id)
        let encoded = try value.saveBody()
        XCTAssertEqual(value.transcript, "Meeting minutes")
        XCTAssertEqual(value.duration_secs, 4076)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["subject", "id", "title", "transcript", "source", "started_at", "duration_secs"])
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("Private instructions"))
        XCTAssertTrue(draft.body.text.contains("Second recording"))
        XCTAssertFalse(value.confirms(value))
        var receipt = value
        receipt.created_at = 4200
        XCTAssertTrue(receipt.confirms(value))
        receipt.transcript = "Other"
        XCTAssertFalse(receipt.confirms(value))
    }

    func testReceiptRequiresMatchingTimingAndABoundedCreationTime() throws {
        let value = try note("Minutes / 09:00")
        let body = try value.saveBody()
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Minutes / 09:00"))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        fields["created_at"] = 4200
        for key in ["started_at", "duration_secs"] {
            for replacement: Int? in [nil, 50] {
                var changed = fields
                changed[key] = replacement
                let receipt = try JSONDecoder().decode(MeetingNote.self,
                    from: JSONSerialization.data(withJSONObject: changed))
                XCTAssertFalse(receipt.confirms(value), key)
            }
        }
        fields["created_at"] = 253402300800
        let invalid = try JSONSerialization.data(withJSONObject: fields)
        XCTAssertThrowsError(try MeetingNote.receipt(invalid, for: value.subject, id: value.id))
        XCTAssertFalse(try JSONDecoder().decode(MeetingNote.self, from: invalid).confirms(value))
    }

    // spec[verify app.notes.transcribe]
    func testLongHandsFreeCaptureRequiresExplicitStartAndStopsOnCommand() throws {
        let start = Date(timeIntervalSince1970: 100)
        let end = start.addingTimeInterval(7245)
        var desktop = SpeechControl()
        _ = desktop.press(at: start)
        desktop.started(at: start)
        desktop.setBackgroundRecording(true)
        XCTAssertEqual(desktop.teardown(.focusLost, awaitingPermission: false, at: end), .none)
        XCTAssertEqual(desktop.elapsed(at: end), 7245)
        XCTAssertEqual(desktop.finish(at: end), .stopEngine)
        XCTAssertFalse(desktop.isMicrophoneOpen)

        var phone = MobileRecording()
        XCTAssertNil(phone.request(.handsFree, foreground: false))
        let take = try XCTUnwrap(phone.request(.handsFree, foreground: true))
        XCTAssertTrue(phone.canOpen(take, foreground: true))
        phone.started(at: start)
        XCTAssertTrue(phone.mayContinueInBackground)
        let timing = MeetingNote.Timing(start: try XCTUnwrap(phone.startedAt), end: end)
        let value = MeetingNote(subject: try .init(scope), id: take, title: "Debrief", transcript: "The plan",
                                source: .ios, timing: timing)
        XCTAssertEqual(value.duration_secs, 7245)
        phone.end()
        XCTAssertFalse(phone.mayContinueInBackground)
    }

    // spec[verify compose.meeting.separate] spec[verify writing.meeting.recovery]
    @MainActor func testRelaunchBeforeFinishKeepsOnlyConfirmedRecordingTime() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("prompt")
        let began = Date(timeIntervalSince1970: 1_700_000_000)
        let id: UUID
        do {
            let owner = CurrentPromptDraft(file: file)
            owner.edit(text: "Ordinary draft")
            XCTAssertTrue(owner.flush())
            let meeting = owner.meeting
            meeting.begin(began)
            meeting.receive("First", at: began.addingTimeInterval(12))
            meeting.receive("First plan", at: began.addingTimeInterval(33))
            meeting.receive("First plan", at: began.addingTimeInterval(120))
            id = try XCTUnwrap(meeting.draft.transcripts.first?.id)
            XCTAssertTrue(meeting.draft.flush())
            // No finish callback arrives before the process exits.
        }

        let owner = CurrentPromptDraft(file: file)
        let resumed = owner.meeting
        XCTAssertEqual(owner.body.text, "Ordinary draft")
        XCTAssertFalse(resumed.active)
        XCTAssertTrue(resumed.interrupted)
        XCTAssertEqual(resumed.draft.body.text, "First plan")
        XCTAssertEqual(resumed.draft.timing(for: id)?.seconds, 33)
        resumed.begin(began.addingTimeInterval(333))
        resumed.receive("Next plan", at: began.addingTimeInterval(351))
        XCTAssertTrue(resumed.finish(began.addingTimeInterval(361)))
        let final = CurrentPromptDraft(file: file).meeting
        XCTAssertEqual(final.draft.body.text, "First plan Next plan")
        XCTAssertEqual(final.draft.transcripts.map(\.id), [id])
        XCTAssertEqual(final.draft.timing(for: id)?.started, 1_700_000_000)
        XCTAssertEqual(final.draft.timing(for: id)?.seconds, 61)
        XCTAssertTrue(final.interrupted, "Resuming cannot recover audio from the gap.")
        final.discard()
        XCTAssertFalse(CurrentPromptDraft(file: file).meeting.interrupted)
    }

    // spec[verify compose.meeting.separate]
    @MainActor func testCaptureLossPersistsUntilDiscardButCleanFinishClearsTheCheckpoint() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("prompt")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for lost in [true, false] {
            let active = CurrentPromptDraft(file: file).meeting
            XCTAssertFalse(active.interrupted)
            active.begin(start)
            active.receive("Confirmed.", at: start.addingTimeInterval(9))
            XCTAssertTrue(active.finish(start.addingTimeInterval(15), interrupted: lost))
            active.receive("Late words", at: start.addingTimeInterval(45))
            let saved = CurrentPromptDraft(file: file).meeting
            XCTAssertEqual(saved.interrupted, lost)
            XCTAssertEqual(saved.draft.body.text, "Confirmed.")
            let id = try XCTUnwrap(saved.draft.transcripts.first?.id)
            XCTAssertEqual(saved.draft.timing(for: id)?.seconds, 15)
            saved.discard()
        }
    }

    // spec[verify app.notes.transcribe] spec[verify app.notes.save]
    @MainActor func testSeparateMeetingResumesAcrossInterruptionAndReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("prompt")
        let owner = CurrentPromptDraft(file: file)
        owner.edit(text: "Leave this prompt alone")
        let meeting = owner.meeting
        meeting.begin(Date(timeIntervalSince1970: 500))
        meeting.receive("First")
        meeting.receive("First plan")
        meeting.receive("First plan")
        XCTAssertTrue(meeting.finish(Date(timeIntervalSince1970: 3500)))
        meeting.receive("Stale callback")
        let key = try XCTUnwrap(meeting.draft.transcripts.first?.id)
        XCTAssertEqual(meeting.draft.transcripts.count, 1)
        XCTAssertTrue(owner.flush())
        XCTAssertEqual(owner.body.text, "Leave this prompt alone")
        let reopened = CurrentPromptDraft(file: file)
        XCTAssertEqual(reopened.body.text, owner.body.text)
        XCTAssertFalse(reopened.meeting.active)
        XCTAssertEqual(reopened.meeting.draft.body.text, "First plan")
        reopened.meeting.begin(Date(timeIntervalSince1970: 3600))
        reopened.meeting.receive("Next plan")
        XCTAssertTrue(reopened.meeting.finish(Date(timeIntervalSince1970: 4800)))
        let joined = reopened.meeting.draft
        XCTAssertEqual(joined.transcripts.map { $0.id }, [key])
        XCTAssertEqual(joined.body.text, "First plan Next plan")
        XCTAssertEqual(joined.timing(for: key)?.seconds, 4200)
        XCTAssertEqual(joined.timing(for: key)?.started, 500)
        reopened.meeting.discard()
        let final = CurrentPromptDraft(file: file)
        XCTAssertEqual(final.body.text, owner.body.text)
        XCTAssertFalse(final.meeting.hasWords)
    }

    @MainActor func testResumedTakeThatEndsBeforeItsFirstWordsIsMarkedInterrupted() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("prompt")
        let owner = CurrentPromptDraft(file: file)
        let meeting = owner.meeting
        meeting.begin(Date(timeIntervalSince1970: 500))
        meeting.receive("First plan", at: Date(timeIntervalSince1970: 800))
        XCTAssertTrue(meeting.finish(Date(timeIntervalSince1970: 800)))
        meeting.begin(Date(timeIntervalSince1970: 900))
        meeting.receive("Second plan", at: Date(timeIntervalSince1970: 1000))
        XCTAssertTrue(meeting.finish(Date(timeIntervalSince1970: 1000)))
        XCTAssertFalse(meeting.interrupted, "A clean resumed take leaves no warning.")
        meeting.begin(Date(timeIntervalSince1970: 1010))
        XCTAssertTrue(meeting.finish(Date(timeIntervalSince1970: 1020)))
        XCTAssertFalse(meeting.interrupted, "A clean resumed take without words leaves no warning.")
        // The app ends during the next take, before any words are confirmed.
        meeting.begin(Date(timeIntervalSince1970: 1100))
        XCTAssertTrue(meeting.draft.flush())
        let reopened = CurrentPromptDraft(file: file).meeting
        XCTAssertTrue(reopened.interrupted)
        XCTAssertEqual(reopened.draft.body.text, meeting.draft.body.text)
        reopened.begin(Date(timeIntervalSince1970: 1200))
        reopened.receive("Third plan", at: Date(timeIntervalSince1970: 1300))
        XCTAssertTrue(reopened.finish(Date(timeIntervalSince1970: 1300)))
        XCTAssertTrue(reopened.interrupted, "A later clean take keeps the earlier warning.")
    }

    func testInvalidInputsNeverSave() throws {
        XCTAssertThrowsError(try MeetingNote.Subject(.init(kind: .mission, id: "s", host: "east", project: "app")))
        XCTAssertThrowsError(try MeetingNote.Subject(.init(kind: .session, id: "s", host: nil, project: "app")))
        XCTAssertThrowsError(try note(" \t   \n").saveBody())
        XCTAssertThrowsError(try note("words", title: "one\ntwo").saveBody())
        XCTAssertThrowsError(try note("words", title: String(repeating: "a", count: 129)).saveBody())
        let oversized = String(decoding: Data(repeating: 0x61, count: 1_048_577), as: UTF8.self)
        XCTAssertThrowsError(try note(oversized).saveBody())
        XCTAssertNil(MeetingNote.Timing(start: Date(timeIntervalSince1970: 4), end: Date(timeIntervalSince1970: 1)))
        XCTAssertNil(MeetingNote.Timing(start: Date(timeIntervalSince1970: 1), end: Date(timeIntervalSince1970: 604802)))
    }

    func testPanelWriteOnlyPinsOneOpaqueNoteAndBindsTheHost() throws {
        let value = try note("Call customer")
        let data = Data(#"{"host_id":"east","kind":"session","id":"session-a","revision":6,"tabs":[{"id":"forum","app":"forum","title":"Forum","pinned":true}]}"#.utf8)
        let current = try ConversationPanel.read(data, for: scope)
        let next = try XCTUnwrap(current.pinningNote(value))
        XCTAssertEqual(next.tabs.count, 2)
        XCTAssertEqual(next.tabs.last?.target, value.id)
        XCTAssertEqual(next.focus, next.tabs.last?.id)
        XCTAssertEqual(next.revision, 6)
        XCTAssertEqual(next.pinningNote(value), next)
        let output = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        XCTAssertFalse(output.contains("Call customer"))
        XCTAssertFalse(output.contains("Design review"))
        let wrong = FieldSubject(kind: .session, id: scope.id, host: "other", project: scope.project)
        let other = ConversationPanel.phoneNotes(for: try .init(wrong), latest: value.id)
        XCTAssertNil(other.pinningNote(value))
    }

    #if canImport(CryptoKit)
    // spec[verify app.notes.transcribe] spec[verify app.notes.save] spec[verify writing.meeting.recovery]
    @MainActor func testLongPhoneMeetingSurvivesRelaunchResumeAndLostSaveReceipt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let opening = "Pat opened the call."
        let middle = "Ana reviewed the build."
        let closing = "Jae closed the call."
        func report(_ range: ClosedRange<Int>) -> String {
            range.map { "We reviewed the results for case \($0)." }.joined(separator: " ")
        }
        let first = [opening, report(1...650), middle].joined(separator: " ")
        let second = [report(651...1300), closing].joined(separator: " ")
        let id: UUID
        do {
            let owner = CurrentPromptDraft(paired: mode, root: folder)
            owner.edit(text: "Private unsent prompt")
            XCTAssertTrue(owner.flush())
            let meeting = owner.meeting
            meeting.begin(start)
            meeting.receive(opening)
            meeting.receive(first)
            meeting.receive(first)
            XCTAssertTrue(meeting.finish(start.addingTimeInterval(1800)))
            meeting.receive("Late words from the stopped microphone")
            id = try XCTUnwrap(meeting.draft.transcripts.first?.id)
        }

        let owner = CurrentPromptDraft(paired: mode, root: folder)
        XCTAssertEqual(owner.body.text, "Private unsent prompt")
        let resumed = owner.meeting
        XCTAssertFalse(resumed.active)
        XCTAssertTrue(resumed.draft.body.text.utf8.elementsEqual(first.utf8))
        resumed.begin(start.addingTimeInterval(2100))
        resumed.receive(second)
        XCTAssertTrue(resumed.finish(start.addingTimeInterval(4050)))
        let draft = resumed.draft
        XCTAssertEqual(draft.transcripts.map(\.id), [id])
        let words = try XCTUnwrap(draft.transcripts.first?.text(in: draft.body.text))
        let saved = MeetingNote(subject: try .init(scope), id: id, title: "Release review",
                                transcript: words, source: .ios, timing: draft.timing(for: id))
        let storage = DeviceMeetingNotes(root: folder)
        try await storage.save(saved, mode: mode)
        try await storage.save(note("A later meeting"), mode: mode)
        let reopened = DeviceMeetingNotes(root: folder)
        try await reopened.save(saved, mode: mode)
        let rows = try await reopened.list(saved.subject, mode: mode)
        XCTAssertEqual(rows.count, 2)
        let original = try await reopened.read(saved.subject, id: saved.id, mode: mode)
        XCTAssertEqual(original.started_at, 1_700_000_000)
        XCTAssertEqual(original.duration_secs, 3750, "Recording time excludes the five-minute break.")
        let text = try XCTUnwrap(original.transcript)
        XCTAssertTrue(text.hasPrefix(opening))
        XCTAssertTrue(text.contains("case 650. \(middle) We reviewed the results for case 651."))
        XCTAssertTrue(text.hasSuffix(closing))
        XCTAssertTrue(text.utf8.elementsEqual((first + " " + second).utf8))
        XCTAssertEqual(owner.body.text, "Private unsent prompt")
    }

    @MainActor func testOpeningAnInterruptedSaveNeverSelectsANewerMeeting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let store = DeviceMeetingNotes(root: folder)
        let first = try note("Reviewed transcript")
        let newer = try note("Different meeting")
        let initial = try await store.save(first, mode: mode)
        try await store.save(newer, mode: mode)
        let opened = try await store.save(first, mode: mode)
        XCTAssertEqual(opened, initial)
        let rows = try await store.list(first.subject, mode: mode)
        XCTAssertEqual(rows.map(\.id), [newer.id, first.id])
        for other in [FieldSubject(kind: .session, id: scope.id, host: "west", project: "paper"),
                      FieldSubject(kind: .session, id: "session-b", host: "east", project: "paper")] {
            XCTAssertNil(opened.target(for: try MeetingNote.Subject(other)))
        }
        let target = try XCTUnwrap(opened.target(for: first.subject))
        let page = ConversationPanel.phoneNotes(for: first.subject, latest: target)
        XCTAssertEqual(page.tabs.first { $0.id == page.focus }?.target, first.id)
        try await store.forget(first.subject, id: first.id, mode: mode)
        do {
            _ = try await store.read(first.subject, id: target, mode: mode)
            XCTFail("An unavailable note must never select another meeting.")
        } catch CocoaError.fileNoSuchFile {}
    }

    @MainActor func testPhoneSealsOnlyPerPairingAndRejectsConflictingRetries() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = DeviceMeetingNotes(root: folder)
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let other = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "elsewhere")
        let value = try note("Call customer")
        try await storage.save(value, mode: mode)
        try await storage.save(value, mode: mode)
        var conflict = value
        conflict.transcript = "Changed"
        do {
            try await storage.save(conflict, mode: mode)
            XCTFail("Conflicting save must be refused.")
        } catch {}
        let rows = try await storage.list(value.subject, mode: mode)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.transcript)
        let loaded = try await storage.read(value.subject, id: value.id, mode: mode)
        XCTAssertTrue(loaded.confirms(value))
        let denied = try await storage.list(value.subject, mode: other)
        XCTAssertTrue(denied.isEmpty)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        var inspected = 0
        for case let file as URL in files.allObjects where !file.hasDirectoryPath {
            let data = try Data(contentsOf: file)
            XCTAssertNil(data.range(of: Data("Call customer".utf8)))
            inspected += 1
        }
        XCTAssertEqual(inspected, 2, "A sealed session and a sealed directory of session IDs")
        try await storage.forget(value.subject, id: value.id, mode: mode)
        let after = try await storage.list(value.subject, mode: mode)
        XCTAssertTrue(after.isEmpty)
    }

    // spec[verify writing.meeting.recovery]
    @MainActor func testReturningToAnOlderPhoneSessionMakesItsExistingNotesRecoverable() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let store = DeviceMeetingNotes(root: folder)
        let old = try XCTUnwrap(PairedDeviceCache(mode: mode,
            directory: folder.appendingPathComponent("Vapor/MeetingNotes", isDirectory: true),
            domain: "town.vapor.device-notes.v1"))
        var saved = try note("Keep the original transcript")
        saved.created_at = 1_765_004_811
        try old.writeDraft(JSONEncoder().encode([saved]), name: "east/session-a")
        let before = try await store.library(host: "east", offset: 0, limit: 100, mode: mode)
        XCTAssertTrue(before.isEmpty)
        _ = try await store.list(saved.subject, mode: mode)
        let recovered = try await store.library(host: "east", offset: 0, limit: 100, mode: mode)
        XCTAssertEqual(recovered, [saved.indexEntry])
        let opened = try await store.read(saved.subject, id: saved.id, mode: mode)
        XCTAssertEqual(opened, saved)
    }

    // spec[verify writing.meeting.recovery]
    @MainActor func testPhoneLibraryRecoversRemovedSessionByPairingAndHost() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "fixture")
        let other = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "other")
        let take = UUID()
        let first = try note("First call", id: take)
        func second(_ host: String) throws -> MeetingNote {
            let scope = FieldSubject(kind: .session, id: "session-b", host: host, project: "paper")
            return MeetingNote(subject: try .init(scope), id: take, title: "Roadmap", transcript: "Other call", source: .ios, timing: nil)
        }
        let storage = DeviceMeetingNotes(root: folder)
        try await storage.save(first, mode: mode)
        try await storage.save(second("east"), mode: mode)
        try await storage.save(second("west"), mode: mode)
        let reopened = DeviceMeetingNotes(root: folder)
        let latest = try await reopened.library(host: "east", offset: 0, limit: 1, mode: mode)
        let older = try await reopened.library(host: "east", offset: 1, limit: 1, mode: mode)
        let denied = try await reopened.library(host: "east", offset: 0, limit: 100, mode: other)
        XCTAssertTrue(denied.isEmpty)
        XCTAssertEqual(latest.map(\.subject.id), ["session-b"])
        XCTAssertEqual(older.map(\.subject), [first.subject])
        XCTAssertNil(older.first?.transcript)
        let original = try await reopened.read(first.subject, id: first.id, mode: mode)
        XCTAssertTrue(original.confirms(first))
        var stale = original
        stale.transcript = "Replaced"
        do {
            try await reopened.forget(stale, mode: mode)
            XCTFail("A different note must not be removed.")
        } catch {}
        try await reopened.forget(original, mode: mode)
        let remaining = try await reopened.library(host: "east", offset: 0, limit: 100, mode: mode)
        XCTAssertEqual(remaining, latest)
        let west = try await reopened.library(host: "west", offset: 0, limit: 100, mode: mode)
        XCTAssertEqual(west.map(\.subject.host_id), ["west"])
    }
    #endif
}
