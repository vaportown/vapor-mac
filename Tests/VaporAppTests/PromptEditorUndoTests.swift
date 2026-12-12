// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
import VaporMacCore
import VaporUI

final class PromptEditorUndoTests: XCTestCase {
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
