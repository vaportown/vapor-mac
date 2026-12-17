// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

@MainActor
final class TranscriptDraftTests: XCTestCase, @unchecked Sendable {
    // spec[verify compose.editor.round-trip]
    func testNativeOffsetsAndWholeCharactersCanHaveDifferentSharedEdges() async {
        let raw = PromptTextEdit(from: "😀", to: "😁😀")
        XCTAssertEqual(raw.old, NSRange(location: 1, length: 0))
        XCTAssertEqual(raw.new, NSRange(location: 1, length: 2))
        let characters = PromptTextEdit.characterEdit(from: "😀", to: "😁😀", replacing: nil)
        XCTAssertEqual(characters.old, NSRange(location: 0, length: 0))
        XCTAssertEqual(characters.new, NSRange(location: 0, length: 2))

        // Two different scalars that share their low surrogate.
        let end = PromptTextEdit(from: "\u{10000}", to: "\u{10400}")
        XCTAssertEqual(end.old, NSRange(location: 0, length: 1))
        XCTAssertEqual(end.new, NSRange(location: 0, length: 1))
        let prefix = String(repeating: "🧭\u{0}京", count: 500)
        let change = PromptTextEdit.characterEdit(from: prefix + "e", to: prefix + "e\u{301}", replacing: nil)
        XCTAssertEqual(change.old, NSRange(location: prefix.utf16.count, length: 1))
        XCTAssertEqual(change.new, NSRange(location: prefix.utf16.count, length: 2))
    }

    // spec[verify compose.undo.programmatic]
    func testOverlappingEdgesKeepValidNativeRangesAndRejectStaleOnes() async {
        let hint = NSRange(location: 1, length: 0)
        let edit = PromptTextEdit(from: "aa", to: "aaa", replacing: hint)
        XCTAssertEqual(edit.old, hint)
        XCTAssertEqual(edit.new, NSRange(location: 1, length: 1))
        XCTAssertEqual(PromptTextEdit(from: "aa", to: "aaa").old, NSRange(location: 2, length: 0))
        let stale = PromptTextEdit(from: "aa", to: "aab", replacing: hint)
        XCTAssertEqual(stale.old, NSRange(location: 2, length: 0))
        XCTAssertEqual(stale.new, NSRange(location: 2, length: 1))
        let wrapped = PromptTextEdit(from: "京🎙️", to: "a京🎙️b")
        XCTAssertEqual(wrapped.old, NSRange(location: 0, length: 0))
        XCTAssertEqual(wrapped.new, NSRange(location: 0, length: 1))
    }

    // spec[verify compose.editor.round-trip]
    func testEditorStringsBridgedFromUTF16KeepTheSameOffsets() async {
        func bridge(_ text: String) -> String {
            let units = Array(text.utf16)
            return NSString(characters: units, length: units.count) as String
        }
        let original = String(repeating: "🦊", count: 128)
        let inserted = original + "🦊"
        let valid = NSRange(location: 8, length: 0)
        let stale = NSRange(location: 999, length: 1)
        for hint in [valid, stale, nil] {
            let expected = PromptTextEdit(from: original, to: inserted, replacing: hint)
            XCTAssertEqual(PromptTextEdit(from: bridge(original), to: inserted, replacing: hint), expected)
            XCTAssertEqual(PromptTextEdit(from: original, to: bridge(inserted), replacing: hint), expected)
            XCTAssertEqual(PromptTextEdit(from: bridge(original), to: bridge(inserted), replacing: hint), expected)
        }
    }

    #if canImport(ObjectiveC)
    // spec[verify compose.editor.round-trip]
    func testTheBridgeCanRepairTheMatchingNeighborOfAnEdit() async {
        let common = Array(String(repeating: "京", count: 40).utf16)
        func bridge(_ middle: [UInt16]) -> String {
            let text = common + middle + common
            return NSString(characters: text, length: text.count) as String
        }
        let scalar = bridge([0xd800, 0xdc00])
        for other in [bridge([0xd800, 0x41]), bridge([0x41, 0xdc00])] {
            let edit = PromptTextEdit(from: scalar, to: other)
            XCTAssertEqual(edit.old, NSRange(location: common.count, length: 2))
            XCTAssertEqual(edit.new, edit.old)
        }
    }
    #endif

    func testLoadingInvalidRangesDropsOnlyBadAnnotations() async {
        var body = PromptDraftBody()
        body.text = "😀 hello there"
        let id = UUID()
        let valid = TranscriptSegment(id: id, range: NSRange(location: 3, length: 5))
        body.segments = [
            TranscriptSegment(id: UUID(), range: NSRange(location: 1, length: 1)),
            TranscriptSegment(id: UUID(), range: NSRange(location: 1, length: Int.max)),
            valid,
            TranscriptSegment(id: UUID(), range: NSRange(location: 6, length: 2)),
            TranscriptSegment(id: id, range: NSRange(location: 9, length: 5)),
            TranscriptSegment(id: UUID(), range: NSRange(location: NSNotFound, length: 2)),
        ]
        body.checkRecordingRanges()
        XCTAssertEqual(body.segments, [valid])
        XCTAssertEqual(body.text, "😀 hello there")
    }

    func testRecordingOffsetsMustFallBetweenWholeCharacters() async throws {
        for letter in ["😀", "e\u{301}", "🐈‍⬛", "🇨🇦"] {
            let text = "a" + letter + "b"
            let length = letter.utf16.count
            let slice = try XCTUnwrap(text.recordingRange(NSRange(location: 1, length: length)))
            XCTAssertEqual(String(text[slice]), letter)
            for offset in 1..<length {
                XCTAssertNil(text.recordingRange(NSRange(location: 1, length: offset)))
                XCTAssertNil(text.recordingRange(NSRange(location: 1 + offset, length: 0)))
                XCTAssertNil(text.recordingRange(NSRange(location: 1 + offset, length: length - offset)))
            }
        }
    }

    func testLiveWordsFollowTheCursorAndStayBeforeAHandwrittenSuffix() async throws {
        let draft = CurrentPromptDraft()
        draft.edit(text: "Before after")
        let id = UUID()
        draft.beginSpeech(id, at: NSRange(location: 6, length: 0))
        draft.appendSpeech("first", id: id)
        XCTAssertEqual(draft.body.text, "Before first after")
        draft.edit(text: "👋 Before first after, typed")
        draft.appendSpeech("second", id: id)
        draft.endSpeech(id)
        XCTAssertEqual(draft.body.text, "👋 Before first second after, typed")
        XCTAssertEqual(draft.transcripts.first?.text(in: draft.body.text), "first second")
        let job = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "both" })
        let other = UUID()
        draft.beginSpeech(other, at: NSRange(location: draft.body.text.utf16.count, length: 0))
        await job.value
        draft.appendSpeech("third", id: other)
        XCTAssertEqual(draft.body.text, "👋 Before both after, typed third")
    }

    func testInsertingAnotherRecordingNeverCreatesOverlappingAnnotations() async throws {
        let draft = CurrentPromptDraft()
        let old = UUID(), next = UUID()
        draft.appendSpeech("one three", id: old)
        let job = try XCTUnwrap(draft.transform(old, with: .summarize) { _, _ in "stale" })
        draft.beginSpeech(next, at: NSRange(location: 3, length: 0))
        draft.appendSpeech("two", id: next)
        await job.value
        XCTAssertEqual(draft.body.text, "one two three")
        XCTAssertEqual(draft.transcripts.map { $0.text(in: draft.body.text) }, ["one", "two", "three"])
    }

    func testDictatingOverASelectionNeverAssignsTwoTakesToTheSameWords() async throws {
        let original = "one two three"
        for (selection, replacement, parts) in [
            ("one two three", "new", ["new"]),
            ("one", "new", ["new", "two three"]),
            ("three", "new", ["one two", "new"]),
            ("two", "new", ["one", "new", "three"]),
            ("one two three", original, [original]),
        ] {
            let draft = CurrentPromptDraft()
            let first = UUID(), next = UUID()
            draft.appendSpeech(original, id: first)
            let job = try XCTUnwrap(draft.transform(first, with: .summarize) { _, _ in "stale" })
            let range = (original as NSString).range(of: selection)
            draft.edit(text: (original as NSString).replacingCharacters(in: range, with: replacement),
                       dictation: next, replacing: range)
            await job.value
            XCTAssertEqual(draft.transcripts.compactMap { $0.text(in: draft.body.text) }, parts, selection)
            XCTAssertFalse(draft.transcripts.contains { $0.id == first })
            XCTAssertEqual(draft.transcripts.first { $0.id == next }?.text(in: draft.body.text), replacement)
            var reloaded = draft.body
            reloaded.checkRecordingRanges()
            XCTAssertEqual(reloaded, draft.body)
        }
    }

    func testAReplacementWithRepeatedCopiesCannotRetargetAnOutstandingEdit() async throws {
        let draft = CurrentPromptDraft()
        let id = UUID()
        draft.appendSpeech("old", id: id)
        let job = try XCTUnwrap(draft.transform(id, with: .cleanUp) { _, _ in "stale" })
        draft.edit(text: "(old old)")
        await job.value
        XCTAssertEqual(draft.body.text, "(old old)")
    }

    func testTwoTakesFinishInReverseWhileTypingOnBothSides() async throws {
        let draft = CurrentPromptDraft()
        let first = UUID(), second = UUID()
        let (waitForSecond, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        draft.edit(text: "um take one", dictation: first)
        let job = try XCTUnwrap(draft.transform(first, with: .cleanUp) { source, _ in
            XCTAssertEqual(source, "um take one")
            for await _ in waitForSecond { break }
            return "Take one."
        })
        draft.edit(text: "🪴 um take one")
        draft.edit(text: "🪴 um take one\nAfter")
        draft.edit(text: "🪴 um take one\nAfter take two", dictation: second)
        XCTAssertEqual(draft.transcripts.map(\.id), [first, second])
        let job2 = try XCTUnwrap(draft.transform(second, with: .summarize) { _, _ in "Two." })
        XCTAssertTrue(draft.isTransforming(first))
        XCTAssertTrue(draft.isTransforming(second))
        await job2.value
        XCTAssertTrue(draft.isTransforming(first))
        XCTAssertTrue(draft.hasUnfinishedSpeech)
        XCTAssertEqual(draft.body.text, "🪴 um take one\nAfter Two.")
        signal.finish()
        await job.value
        XCTAssertFalse(draft.hasUnfinishedSpeech)
        XCTAssertEqual(draft.body.text, "🪴 Take one.\nAfter Two.")
        XCTAssertEqual(draft.transcripts.map(\.range), [NSRange(location: 3, length: 9), NSRange(location: 19, length: 4)])
        draft.restoreTranscript(first)
        XCTAssertEqual(draft.body.text, "🪴 um take one\nAfter Two.")
        draft.restoreTranscript(second)
        XCTAssertEqual(draft.body.text, "🪴 um take one\nAfter take two")
    }

    func testTypingInsideCancelsEvenAfterUndoAndSameWordsElsewhereAreUntouched() async throws {
        let draft = CurrentPromptDraft()
        let id = UUID()
        draft.edit(text: "echo ")
        draft.edit(text: "echo echo", dictation: id)
        let job = try XCTUnwrap(draft.transform(id, with: .cleanUp) { _, _ in "Overwrite" })
        draft.edit(text: "echo ecXho")
        draft.edit(text: "echo echo")
        await job.value
        XCTAssertFalse(draft.isTransforming(id))
        XCTAssertNil(draft.transcriptChange)
        XCTAssertEqual(draft.body.text, "echo echo")
        draft.edit(text: "echo echo echo", replacing: NSRange(location: 0, length: 0))
        XCTAssertEqual(draft.transcripts.first?.range.location, 10)
    }

    func testClearingAndRecoveringNeverRevivesAJob() async throws {
        let draft = CurrentPromptDraft()
        let id = UUID()
        draft.edit(text: "First", dictation: id)
        draft.edit(text: "First second", dictation: id)
        XCTAssertEqual(draft.transcripts.count, 1)
        let job = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "Stale" })
        draft.edit(text: "")
        draft.recoverClearedDraft()
        await job.value
        XCTAssertEqual(draft.body.text, "First second")
        let job2 = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "Stale" })
        XCTAssertTrue(draft.hasUnfinishedSpeech)
        XCTAssertFalse(draft.consume(revision: draft.revision))
        draft.cancelTransform(id)
        XCTAssertFalse(draft.hasUnfinishedSpeech)
        XCTAssertTrue(draft.consume(revision: draft.revision))
        draft.restoreSubmittedDraft()
        await job2.value
        XCTAssertEqual(draft.body.text, "First second")
        XCTAssertFalse(draft.isTransforming(id))
    }

    func testExactInsertionRangeAndRestorationSurviveReopening() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("draft")
        let draft = CurrentPromptDraft(file: url)
        let id = UUID()
        draft.edit(text: "Hello 👨‍👩‍👦")
        draft.edit(text: "Hello 世界 👨‍👩‍👦", dictation: id, replacing: NSRange(location: 5, length: 0))
        XCTAssertEqual(draft.transcripts.first?.range, NSRange(location: 6, length: 2))
        let job = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "地球" })
        await job.value
        XCTAssertEqual(draft.transcriptChange?.range, NSRange(location: 6, length: 2))
        XCTAssertTrue(draft.flush())
        let reopened = CurrentPromptDraft(file: url)
        XCTAssertNil(reopened.transcriptChange)
        XCTAssertEqual(reopened.body.text, "Hello 地球 👨‍👩‍👦")
        reopened.restoreTranscript(id)
        XCTAssertEqual(reopened.body.text, "Hello 世界 👨‍👩‍👦")
    }

    func testStoppingWhileComposingRetainsEachCaretUntilTheInputMethodCommits() async {
        let draft = CurrentPromptDraft()
        let editor = UUID(), first = UUID(), second = UUID()
        draft.edit(text: "one three five")
        draft.compositionChanged(editor, active: true)
        draft.beginSpeech(first, at: NSRange(location: 3, length: 0))
        draft.appendSpeech("two", id: first)
        var saved = [UUID]()
        XCTAssertFalse(draft.endSpeech(first) { saved.append(first) })
        draft.beginSpeech(second, at: NSRange(location: 9, length: 0))
        draft.appendSpeech("four", id: second)
        XCTAssertFalse(draft.endSpeech(second) { saved.append(second) })
        XCTAssertTrue(draft.hasUnfinishedSpeech)
        XCTAssertFalse(draft.consume(revision: draft.revision))
        XCTAssertTrue(saved.isEmpty)
        draft.edit(text: "東京 one three five", replacing: NSRange(location: 0, length: 0))
        XCTAssertEqual(draft.body.text, "東京 one three five")
        draft.compositionChanged(editor, active: false)
        XCTAssertFalse(draft.hasUnfinishedSpeech)
        XCTAssertEqual(Set(saved), [first, second])
        XCTAssertEqual(draft.body.text, "東京 one two three four five")
        XCTAssertEqual(draft.transcripts.map(\.id), [first, second])
    }

    func testFailedDraftWriteNeverAcknowledgesDelayedAudio() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let draft = CurrentPromptDraft(file: dir.appendingPathComponent("draft"))
        // Make the parent a file after opening the draft so the queued write must fail.
        try Data().write(to: dir)
        let editor = UUID(), id = UUID()
        draft.beginSpeech(id, at: nil)
        draft.compositionChanged(editor, active: true)
        draft.appendSpeech("Keep this audio", id: id)
        XCTAssertFalse(draft.endSpeech(id) { XCTFail("Failed write acknowledged") })
        draft.compositionChanged(editor, active: false)
        XCTAssertTrue(draft.storageUnavailable)
        XCTAssertEqual(draft.body.text, "Keep this audio")
    }

    func testRetryingFailedSpeechWritesAcknowledgesOnlyTheSavedTakeOnce() async throws {
        for delayed in [false, true] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("draft")
            let draft = CurrentPromptDraft(file: file)
            try Data().write(to: dir)
            let editor = UUID(), id = UUID()
            var acknowledgements = 0
            draft.beginSpeech(id, at: nil)
            if delayed { draft.compositionChanged(editor, active: true) }
            draft.appendSpeech("Meeting notes", id: id)
            XCTAssertFalse(draft.endSpeech(id) { acknowledgements += 1 })
            if delayed { draft.compositionChanged(editor, active: false) }
            XCTAssertTrue(draft.storageUnavailable)
            XCTAssertTrue(draft.hasFailedSpeechSave)
            XCTAssertEqual(acknowledgements, 0)
            try FileManager.default.removeItem(at: dir)
            if delayed { draft.edit(text: "Meeting notes (typed later)") }
            XCTAssertTrue(draft.flush())
            XCTAssertEqual(acknowledgements, 1)
            XCTAssertFalse(draft.storageUnavailable)
            XCTAssertFalse(draft.hasFailedSpeechSave)
            XCTAssertEqual(CurrentPromptDraft(file: file).body.text, draft.body.text)
            XCTAssertTrue(draft.flush())
            XCTAssertEqual(acknowledgements, 1)
        }
    }

    func testRetryForAReplacementPromptDoesNotReleaseAnUnwrittenRecording() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let draft = CurrentPromptDraft(file: dir.appendingPathComponent("draft"))
        try Data().write(to: dir)
        let id = UUID()
        draft.beginSpeech(id, at: nil)
        draft.appendSpeech("Unsaved take", id: id)
        XCTAssertFalse(draft.endSpeech(id) { XCTFail("Unrelated save released the recording") })
        draft.edit(text: "")
        draft.edit(text: "Different prompt")
        try FileManager.default.removeItem(at: dir)
        XCTAssertTrue(draft.flush())
        XCTAssertFalse(draft.hasFailedSpeechSave)
    }

    func testAResultWaitsForMarkedTextAndAnEmptyResultPreservesTheRecording() async throws {
        let draft = CurrentPromptDraft()
        let id = UUID(), editor = UUID()
        draft.edit(text: "notes", dictation: id)
        let job = try XCTUnwrap(draft.transform(id, with: .cleanUp) { _, _ in "Notes." })
        draft.compositionChanged(editor, active: true)
        await job.value
        XCTAssertEqual(draft.body.text, "notes")
        draft.edit(text: "東京 notes")
        draft.compositionChanged(editor, active: false)
        XCTAssertEqual(draft.body.text, "東京 Notes.")
        let next = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in " \n" })
        await next.value
        XCTAssertEqual(draft.body.text, "東京 Notes.")
        XCTAssertFalse(draft.isTransforming(id))
        draft.restoreTranscript(id)
        XCTAssertEqual(draft.body.text, "東京 notes")
    }
}
