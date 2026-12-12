// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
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
