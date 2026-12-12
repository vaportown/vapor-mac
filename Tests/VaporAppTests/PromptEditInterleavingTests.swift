// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
import VaporUI

final class PromptEditInterleavingTests: XCTestCase {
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
