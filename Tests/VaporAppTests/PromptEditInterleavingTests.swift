// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
import VaporUI

final class PromptEditInterleavingTests: XCTestCase {
    func testNativeReplacementReproducesEveryByteAcrossWrappingAndGraphemeChanges() throws {
        let original = "👩🏽‍💻 go go e\u{301} 京"
        let samples = ["", "Café", "Cafe\u{301}", "👩🏼‍💻", original, "first \(original) last", "go go go", "🎙️"]
        for current in samples {
            for next in samples {
                let edit = PromptTextEdit.characterEdit(from: current, to: next, replacing: nil)
                let range = try XCTUnwrap(Range(edit.new, in: next))
                let updated = try XCTUnwrap(PromptTextEdit.replacing(edit.old, in: current, with: String(next[range])))
                XCTAssertTrue(updated.utf8.elementsEqual(next.utf8))
            }
        }
    }

    // spec[verify compose.editor.round-trip]
    @MainActor func testEverySelectionInTheVisibleTextKeepsAnUnrenderedTake() {
        let original = "👩🏽‍💻 go go e\u{301} 京"
        let boundaries = Array(original.indices) + [original.endIndex]
        for start in boundaries {
            for end in boundaries where end >= start {
                let selection = NSRange(start..<end, in: original)
                let draft = CurrentPromptDraft(), editor = PromptEditorUndo(), id = UUID()
                draft.edit(text: original)
                _ = editor.prepare(.init(original, selection: selection), draft: draft, manager: nil)
                draft.appendSpeech("早上好", id: id)
                let arrived = draft.body.text
                let changed = original.replacingCharacters(in: start..<end, with: "📝")
                editor.nativeEdit(changed, replacing: selection, in: draft, manager: nil)
                let expected = start == original.endIndex ? arrived + "📝" : changed + String(arrived.dropFirst(original.count))
                XCTAssertEqual(draft.body.text, expected, "Editing \(selection)")
                XCTAssertEqual(draft.transcripts.map(\.id), [id])
                XCTAssertEqual(draft.transcripts.first?.text(in: draft.body.text), "早上好")
            }
        }
    }

    @MainActor func testTypingOverTheSecondCopyOfAWordDoesNotReplaceAnIdenticalTakeBetweenThem() {
        let draft = CurrentPromptDraft(), editor = PromptEditorUndo(), id = UUID()
        let selection = NSRange(location: 3, length: 2)
        draft.edit(text: "go go")
        _ = editor.prepare(.init("go go", selection: selection), draft: draft, manager: nil)
        draft.beginSpeech(id, at: NSRange(location: 2, length: 0))
        draft.appendSpeech("go", id: id)
        XCTAssertEqual(draft.body.text, "go go go")
        editor.nativeEdit("go home", replacing: selection, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, "go go home")
        XCTAssertEqual(draft.transcripts.first?.id, id)
        XCTAssertEqual(draft.transcripts.first?.range, NSRange(location: 3, length: 2))
    }

    @MainActor func testTypingInTheSecondHalfOfASplitRecordingTargetsTheVisibleWords() throws {
        let draft = CurrentPromptDraft(), editor = PromptEditorUndo(), first = UUID(), second = UUID()
        let selection = NSRange(location: 6, length: 4)
        draft.appendSpeech("alpha beta", id: first)
        _ = editor.prepare(.init(draft.body.text, selection: selection), draft: draft, manager: nil)
        draft.beginSpeech(second, at: NSRange(location: 5, length: 0))
        draft.appendSpeech("one", id: second)
        XCTAssertEqual(draft.body.text, "alpha one beta")
        let ids = draft.transcripts.map(\.id)
        let edit = try XCTUnwrap(editor.pendingEdit("alpha beta", replacing: selection, with: "gamma",
                                                   in: draft, manager: nil))
        XCTAssertEqual(draft.body.text, "alpha one gamma")
        XCTAssertEqual(edit.caret, NSRange(location: 15, length: 0))
        XCTAssertEqual(draft.transcripts.map(\.id), ids)
        XCTAssertEqual(draft.transcripts.compactMap { $0.text(in: draft.body.text) }, ["alpha", "one", "gamma"])
    }

    @MainActor func testTwoIdenticalTakesSplittingARecordingStayOnEitherSideOfTheEdit() {
        let draft = CurrentPromptDraft(), editor = PromptEditorUndo(), first = UUID(), second = UUID()
        let selection = NSRange(location: 3, length: 2)
        draft.appendSpeech("go go go", id: UUID())
        _ = editor.prepare(.init(draft.body.text, selection: selection), draft: draft, manager: nil)
        draft.beginSpeech(first, at: NSRange(location: 2, length: 0))
        draft.beginSpeech(second, at: NSRange(location: 5, length: 0))
        draft.appendSpeech("go", id: first)
        draft.appendSpeech("go", id: second)
        XCTAssertEqual(draft.body.text, "go go go go go")
        editor.nativeEdit("go home go", replacing: selection, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, "go go home go go")
        XCTAssertEqual(draft.transcripts.first { $0.id == first }?.range, NSRange(location: 3, length: 2))
        XCTAssertEqual(draft.transcripts.first { $0.id == second }?.range, NSRange(location: 11, length: 2))
    }

    @MainActor func testNestedInsertionMovesAnEditByWholeUnicodeCharacters() {
        let draft = CurrentPromptDraft(), editor = PromptEditorUndo(), inserted = UUID()
        let prefix = "👩🏽‍💻", suffix = "e\u{301}"
        let selection = NSRange(location: prefix.utf16.count + 1, length: suffix.utf16.count)
        draft.appendSpeech(prefix + " " + suffix, id: UUID())
        _ = editor.prepare(.init(draft.body.text, selection: selection), draft: draft, manager: nil)
        draft.beginSpeech(inserted, at: NSRange(location: prefix.utf16.count, length: 0))
        draft.appendSpeech("go", id: inserted)
        editor.nativeEdit(prefix + " 京", replacing: selection, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, prefix + " go 京")
        XCTAssertEqual(draft.transcripts.first { $0.id == inserted }?.text(in: draft.body.text), "go")
    }

    @MainActor func testTypingBetweenTwoArrivalsKeepsBothRecordings() {
        let draft = CurrentPromptDraft(), editor = PromptEditorUndo(), first = UUID(), second = UUID()
        let selection = NSRange(location: 6, length: 4)
        draft.edit(text: "alpha beta omega")
        _ = editor.prepare(.init(draft.body.text, selection: selection), draft: draft, manager: nil)
        draft.beginSpeech(first, at: NSRange(location: 5, length: 0))
        draft.beginSpeech(second, at: NSRange(location: 10, length: 0))
        draft.appendSpeech("one", id: first)
        draft.appendSpeech("two", id: second)
        XCTAssertEqual(draft.body.text, "alpha one beta two omega")
        editor.nativeEdit("alpha detail omega", replacing: selection, in: draft, manager: nil)
        XCTAssertEqual(draft.body.text, "alpha one detail two omega")
        XCTAssertEqual(draft.transcripts.map(\.id), [first, second])
    }
}
