// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
import VaporMacCore
import VaporUI

final class PromptEditorUndoTests: XCTestCase {
    // spec[verify compose.editor.round-trip]
    @MainActor func testUndoUsesTheExactSpellingAfterALongSharedPrefix() throws {
        let draft = CurrentPromptDraft()
        let undo = PromptEditorUndo()
        let prefix = String(repeating: "Verify 🧭\n", count: 4_000)
        let composed = prefix + "café"
        let decomposed = prefix + "cafe\u{301}"
        func snapshot(_ text: String) -> PromptEditorUndo.Snapshot {
            .init(text, selection: NSRange(location: text.utf16.count, length: 0))
        }
        draft.edit(text: composed)
        let first = draft.editorState
        XCTAssertNil(undo.prepare(snapshot(composed), draft: draft, manager: nil))
        XCTAssertTrue(undo.hasUncommittedChange(decomposed, in: draft))
        draft.edit(text: decomposed)
        let next = draft.editorState
        XCTAssertNotEqual(first, next)
        let before = try XCTUnwrap(undo.prepare(snapshot(composed), draft: draft, manager: nil))
        XCTAssertNil(undo.restore(before, replacing: next, editor: snapshot(composed), draft: draft))
        XCTAssertEqual(Data(draft.body.text.utf8), Data(decomposed.utf8))
        XCTAssertNotNil(undo.restore(before, replacing: next, editor: snapshot(decomposed), draft: draft))
        XCTAssertEqual(Data(draft.body.text.utf8), Data(composed.utf8))
        XCTAssertFalse(undo.hasUncommittedChange(composed, in: draft))
    }

    func testARewritePreservesTheCaretAndTheSelectionOnEitherSide() {
        let before = "The um long words plus a note"
        let after = "The words plus a note"
        for range in [NSRange(location: 1, length: 2), NSRange(location: 24, length: 2)] {
            let move = PromptEditorUndo.Snapshot(before, selection: range).selection(afterApplying: after)
            XCTAssertEqual((before as NSString).substring(with: range), (after as NSString).substring(with: move))
        }
    }

    @MainActor func testUndoCoalescedDeletionAcrossATakeBoundaryRestoresTheOriginalRange() async throws {
        let draft = CurrentPromptDraft(), id = UUID(), undo = PromptEditorUndo()
        draft.appendSpeech("Before the summary.", id: id)
        draft.edit(text: draft.body.text + "!")
        let job = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "Brief" })
        await job.value
        let summary = draft.editorState
        let manager = UndoManager()
        manager.groupsByEvent = false
        let end = NSRange(location: 6, length: 0)
        _ = undo.prepare(.init("Brief!", selection: end), draft: draft, manager: manager)
        for newText in ["Brief", "Brie", "Bri"] {
            let deletion = NSRange(location: newText.utf16.count, length: 1)
            undo.nativeEdit(newText, replacing: deletion, in: draft, manager: manager)
        }
        XCTAssertNil(draft.transcripts.first?.action)
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: undo) { target in
            MainActor.assumeIsolated {
                target.nativeEdit("Brief!", replacing: NSRange(location: 3, length: 0), in: draft, manager: manager)
            }
        }
        manager.endUndoGrouping()
        manager.undo()
        XCTAssertEqual(draft.editorState, summary)
        draft.restoreTranscript(id)
        XCTAssertEqual(draft.body.text, "Before the summary.!")
    }

    @MainActor func testTypingBeforeRenderKeepsConfirmedSpeechAcrossSuccessiveCallbacks() {
        let draft = CurrentPromptDraft(), undo = PromptEditorUndo(), manager = UndoManager(), take = UUID()
        draft.edit(text: "Draft")
        let start = NSRange(location: 0, length: 0)
        _ = undo.prepare(.init("Draft", selection: start), draft: draft, manager: manager)
        draft.appendSpeech("meeting", id: take)
        undo.nativeEdit("!Draft", replacing: start, in: draft, manager: manager)
        XCTAssertEqual(draft.body.text, "!Draft meeting")
        undo.nativeEdit("!?Draft", replacing: NSRange(location: 1, length: 0), in: draft, manager: manager)
        XCTAssertEqual(draft.body.text, "!?Draft meeting")
        XCTAssertEqual(draft.transcripts.first?.id, take)
        XCTAssertEqual(draft.transcripts.first?.text(in: draft.body.text), "meeting")
    }

    @MainActor func testConfirmedSpeechPrecedesTypingAtTheSameCaret() {
        let draft = CurrentPromptDraft(), undo = PromptEditorUndo(), manager = UndoManager(), take = UUID()
        draft.edit(text: "Draft")
        let end = NSRange(location: 5, length: 0)
        _ = undo.prepare(.init("Draft", selection: end), draft: draft, manager: manager)
        draft.appendSpeech("meeting", id: take)
        undo.nativeEdit("Draft!", replacing: end, in: draft, manager: manager)
        XCTAssertEqual(draft.body.text, "Draft meeting!")
        XCTAssertEqual(draft.transcripts.first?.id, take)
        XCTAssertEqual(draft.transcripts.first?.text(in: draft.body.text), "meeting")
    }

    @MainActor func testReplacingTypedWordsAfterAnUnrenderedSummaryPreservesRestore() async throws {
        let draft = CurrentPromptDraft(), undo = PromptEditorUndo(), manager = UndoManager(), take = UUID()
        draft.appendSpeech("go go", id: take)
        draft.edit(text: draft.body.text + " go")
        let last = NSRange(location: 6, length: 2)
        _ = undo.prepare(.init("go go go", selection: last), draft: draft, manager: manager)
        let job = try XCTUnwrap(draft.transform(take, with: .summarize) { _, _ in "go" })
        await job.value
        undo.nativeEdit("go go home", replacing: last, in: draft, manager: manager)
        XCTAssertEqual(draft.body.text, "go home")
        XCTAssertEqual(draft.transcripts.first?.action, .summarize)
        draft.restoreTranscript(take)
        XCTAssertEqual(draft.body.text, "go go home")
    }

    @MainActor func testCorrectionInsideAnUnrenderedSummaryKeepsTheFollowingTake() async throws {
        let draft = CurrentPromptDraft(), undo = PromptEditorUndo(), first = UUID(), second = UUID()
        draft.appendSpeech("Book the room.", id: first)
        let room = NSRange(location: 9, length: 4)
        _ = undo.prepare(.init(draft.body.text, selection: room), draft: draft, manager: nil)
        let job = try XCTUnwrap(draft.transform(first, with: .summarize) { _, _ in "Reserve." })
        await job.value
        draft.appendSpeech("New recording.", id: second)
        undo.nativeEdit("Book the hall.", replacing: room, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, "Book the hall. New recording.")
        XCTAssertEqual(draft.transcripts.map(\.id), [first, second])
        XCTAssertNil(draft.transcripts.first?.action)
        XCTAssertEqual(draft.transcripts.last?.text(in: draft.body.text), "New recording.")
    }

    @MainActor func testTypingAfterSubmitKeepsOnlyFreshCharacters() {
        let draft = CurrentPromptDraft(), undo = PromptEditorUndo()
        let prior = "Sent prompt"
        draft.edit(text: prior)
        let caret = NSRange(location: 4, length: 0)
        _ = undo.prepare(.init(prior, selection: caret), draft: draft, manager: nil)
        XCTAssertTrue(draft.consume(revision: draft.revision))
        undo.nativeEdit("Sent🌿 prompt", replacing: caret, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, "🌿")
    }

    @MainActor func testTypingAnAccentWhileSpeechArrivesDoesNotSplitTheCharacter() {
        let draft = CurrentPromptDraft(), undo = PromptEditorUndo(), take = UUID()
        draft.edit(text: "Cafe")
        let caret = NSRange(location: 4, length: 0)
        _ = undo.prepare(.init("Cafe", selection: caret), draft: draft, manager: nil)
        draft.appendSpeech("notes", id: take)
        undo.nativeEdit("Cafe\u{301}", replacing: caret, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, "Café notes")
        XCTAssertEqual(draft.transcripts.first?.text(in: draft.body.text), "notes")
    }

    // spec[verify compose.editor.round-trip]
    @MainActor func testRefreshWaitsForTypingButNotAnAbandonedEditOrAnotherDraft() {
        let undo = PromptEditorUndo(), draft = CurrentPromptDraft()
        let insertion = NSRange(location: 2, length: 0)
        draft.edit(text: "sa")
        _ = undo.prepare(.init("sa", selection: insertion), draft: draft, manager: nil)
        XCTAssertFalse(undo.hasUncommittedChange("sa", in: draft))
        XCTAssertTrue(undo.hasUncommittedChange("sample", in: draft))
        XCTAssertFalse(undo.hasUncommittedChange("sample", in: CurrentPromptDraft()))
        undo.nativeEdit("sample", replacing: insertion, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, "sample")
        XCTAssertFalse(undo.hasUncommittedChange("sample", in: draft))

        // A cancelled input can leave its range behind without changing storage.
        draft.edit(text: "replacement")
        XCTAssertFalse(undo.hasUncommittedChange("sample", in: draft))
        XCTAssertTrue(undo.hasUncommittedChange("sampl", in: draft))

        draft.edit(text: "café")
        _ = undo.prepare(.init("sample", selection: insertion), draft: draft, manager: nil)
        XCTAssertTrue(undo.hasUncommittedChange("cafe\u{301}", in: draft))
    }

    @MainActor func testALateNativeUndoCannotOverwriteAnotherDraft() {
        let prior = CurrentPromptDraft(), next = CurrentPromptDraft(), undo = PromptEditorUndo()
        prior.appendSpeech("First", id: UUID())
        next.appendSpeech("Second", id: UUID())
        let expected = next.editorState
        let manager = UndoManager()
        manager.groupsByEvent = false
        let range = NSRange(location: 2, length: 1)
        _ = undo.prepare(.init("First", selection: range), draft: prior, manager: manager)
        undo.nativeEdit("Fist", replacing: range, in: prior, manager: manager)
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: undo) { target in
            MainActor.assumeIsolated {
                target.nativeEdit("First", replacing: nil, in: next, manager: manager)
            }
        }
        manager.endUndoGrouping()
        manager.undo()
        XCTAssertEqual(next.editorState, expected)
    }

    // spec[verify compose.editor.round-trip]
    @MainActor func testSystemUndoBeforeRenderIncludesTheLastWordsOfTheSameRecording() {
        let manager = UndoManager()
        let tracker = PromptEditorUndo(), draft = CurrentPromptDraft(), take = UUID()
        var text = ""
        func snapshot() -> PromptEditorUndo.Snapshot {
            .init(text, selection: NSRange(location: text.utf16.count, length: 0))
        }
        func render() {
            let outgoing = tracker.prepare(snapshot(), draft: draft, manager: manager)
            guard text != draft.body.text, let outgoing else { return }
            text = draft.body.text
            tracker.record(outgoing, dictation: draft.lastDictation, manager: manager) { saved, expected in
                guard let inverse = tracker.restore(saved, replacing: expected, editor: snapshot(), draft: draft) else { return nil }
                text = saved.text
                return inverse
            }
        }
        tracker.observeSystemManager(manager) { _ in render() }
        defer {
            tracker.observeSystemManager(nil)
            manager.removeAllActions()
        }
        render()
        draft.appendSpeech("first", id: take)
        render()
        draft.appendSpeech("second", id: take)
        manager.undo()
        render()
        XCTAssertEqual(text, "")
        XCTAssertTrue(draft.transcripts.isEmpty)
        manager.redo()
        XCTAssertEqual(text, "first second")
        XCTAssertEqual(draft.transcripts.map(\.id), [take])
        manager.undo()
        XCTAssertEqual(draft.body.text, "")
        // A new take that arrives before a system Redo must invalidate Redo.
        let next = UUID()
        draft.appendSpeech("new", id: next)
        manager.redo()
        render()
        XCTAssertEqual(text, "new")
        XCTAssertEqual(draft.transcripts.map(\.id), [next])
        XCTAssertFalse(manager.canRedo)
        manager.undo()
        XCTAssertEqual(draft.body.text, "")
    }

    @MainActor func testInterleavedTypingSeparatesDictationGroupsOnTheNativeUndoStack() {
        let manager = UndoManager()
        manager.groupsByEvent = false
        let undo = PromptEditorUndo()
        let recording = UUID()
        let editor = NSTextView()
        editor.string = "start"

        func edit(_ text: String, group: UUID?) {
            let before = PromptEditorUndo.Snapshot(editor.string, selection: editor.selectedRange())
            editor.string = text
            undo.record(before, dictation: group, manager: manager) { state, _ in
                let inverse = PromptEditorUndo.Snapshot(editor.string, selection: editor.selectedRange())
                editor.string = state.text
                editor.setSelectedRange(state.selection)
                return inverse
            }
        }
        edit("start one", group: recording)
        edit("start one two", group: recording)
        undo.separateTyping()
        edit("start one two with my edit", group: nil)
        edit("start one two with my edit three", group: recording)
        manager.undo()
        XCTAssertEqual(editor.string, "start one two with my edit")
        manager.undo()
        XCTAssertEqual(editor.string, "start one two")
        manager.undo()
        XCTAssertEqual(editor.string, "start")
        manager.redo()
        XCTAssertEqual(editor.string, "start one two")
    }
}
