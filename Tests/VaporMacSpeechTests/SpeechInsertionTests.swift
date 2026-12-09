import Foundation
import XCTest
@testable import VaporMacCore

final class SpeechInsertionTests: XCTestCase {
    private func caret(_ location: Int) -> SpeechTextRange {
        SpeechTextRange(location: location)
    }

    /// Applies a plan and returns the text and caret, failing on any other plan.
    private func insert(
        _ transcript: String,
        into text: String,
        anchor: SpeechAnchor,
        selection: SpeechTextRange? = nil,
        movesCaret: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> (text: String, caret: Int, edit: SpeechEdit)? {
        let plan = SpeechInsertion.plan(
            text: text, anchor: anchor, transcript: transcript,
            selection: selection ?? anchor.range, markedRange: nil, movesCaret: movesCaret
        )
        guard case .replace(let edit, let caret) = plan else {
            XCTFail("expected an edit, got \(plan)", file: file, line: line)
            return nil
        }
        return (edit.apply(to: text), caret, edit)
    }

    func testInsertsAtACaretInTheMiddle() {
        let text = "Fix the bug in parser"
        let result = insert("login", into: text, anchor: SpeechAnchor(selection: caret(15)))
        XCTAssertEqual(result?.text, "Fix the bug in login parser")
        XCTAssertEqual(result?.caret, 21, "the caret follows the inserted words and the space after them")
    }

    func testReplacesTheSelection() {
        let text = "Rename foo to bar"
        let selection = SpeechTextRange(location: 7, length: 3)
        let result = insert("the session", into: text, anchor: SpeechAnchor(selection: selection))
        XCTAssertEqual(result?.text, "Rename the session to bar")
    }

    func testInsertsAtTheEnd() {
        let text = "Summarise this."
        let result = insert("Then open a pull request", into: text, anchor: SpeechAnchor(selection: caret(15)))
        XCTAssertEqual(result?.text, "Summarise this. Then open a pull request")
        XCTAssertEqual(result?.caret, (result?.text as NSString?)?.length)
    }

    func testInsertsIntoAnEmptyPrompt() {
        let result = insert("  hello  ", into: "", anchor: SpeechAnchor(selection: caret(0)))
        XCTAssertEqual(result?.text, "hello")
    }

    func testNoSpaceBeforePunctuation() {
        let result = insert("now", into: "Do it.", anchor: SpeechAnchor(selection: caret(5)))
        XCTAssertEqual(result?.text, "Do it now.")
    }

    func testCountsUTF16LikeTheTextView() {
        let text = "😀 ok"
        let end = (text as NSString).length
        let result = insert("done", into: text, anchor: SpeechAnchor(selection: caret(end)))
        XCTAssertEqual(result?.text, "😀 ok done")
    }

    func testWaitsWhileAnInputMethodComposes() {
        let text = "前にかん"
        let anchor = SpeechAnchor(selection: caret(2))
        let marked = SpeechTextRange(location: 2, length: 2)
        let plan = SpeechInsertion.plan(
            text: text, anchor: anchor, transcript: "words",
            selection: caret(4), markedRange: marked, movesCaret: true
        )
        XCTAssertEqual(plan, .waitForComposition)

        // The input method commits its text at the anchor's caret: the spoken words go before it.
        var committed = anchor
        committed.follow(edit: marked, replacementLength: 1)
        let after = "前に漢"
        let result = insert("words", into: after, anchor: committed, selection: caret(3), movesCaret: false)
        XCTAssertEqual(result?.text, "前に words 漢")
        XCTAssertEqual(result?.caret, 10, "the caret stays after the committed text")
    }

    func testEmptyTranscriptChangesNothing() {
        let plan = SpeechInsertion.plan(
            text: "keep", anchor: SpeechAnchor(selection: caret(4)), transcript: " \n",
            selection: caret(4), markedRange: nil, movesCaret: true
        )
        XCTAssertEqual(plan, .nothing)
    }

    func testOneInsertionIsOneUndoableEdit() {
        let text = "Open the file"
        let anchor = SpeechAnchor(selection: SpeechTextRange(location: 9, length: 4))
        guard let result = insert("readme", into: text, anchor: anchor) else { return }
        XCTAssertEqual(result.text, "Open the readme")
        let undo = result.edit.inverse(in: text)
        XCTAssertEqual(undo.apply(to: result.text), text, "undoing the one edit restores the text")
    }

    func testAnchorFollowsEditsBeforeIt() {
        var anchor = SpeechAnchor(selection: caret(10))
        anchor.follow(edit: SpeechTextRange(location: 0), replacementLength: 4)
        XCTAssertEqual(anchor.range, caret(14))
        anchor.follow(edit: SpeechTextRange(location: 2, length: 3), replacementLength: 0)
        XCTAssertEqual(anchor.range, caret(11))
        anchor.follow(edit: SpeechTextRange(location: 20, length: 2), replacementLength: 9)
        XCTAssertEqual(anchor.range, caret(11), "edits after the anchor leave it")
    }

    func testTypingAtTheAnchorLandsAfterTheSpokenText() {
        var anchor = SpeechAnchor(selection: caret(5))
        anchor.follow(edit: caret(5), replacementLength: 1)
        XCTAssertEqual(anchor.range, caret(5))
        let result = insert("there", into: "Hello!", anchor: anchor, selection: caret(6), movesCaret: false)
        XCTAssertEqual(result?.text, "Hello there!")
        XCTAssertEqual(result?.caret, 12, "the keystroke's caret moves with the text before it")
    }

    func testAnEditOverTheSelectionLeavesACaret() {
        var anchor = SpeechAnchor(selection: SpeechTextRange(location: 4, length: 5))
        anchor.follow(edit: SpeechTextRange(location: 6, length: 4), replacementLength: 1)
        XCTAssertEqual(anchor.range, caret(4))
    }

    func testPauseAndResumeAppendAtTheSameAnchorAfterEditsBeforeIt() {
        // Listening starts at the end of "Plan:".
        var text = "Plan:"
        var anchor = SpeechAnchor(selection: caret(5))
        guard let first = insert("add a test", into: text, anchor: anchor) else { return }
        text = first.text
        XCTAssertEqual(text, "Plan: add a test")

        // Paused: the anchor is the caret after the inserted words. The person edits before it.
        anchor = SpeechAnchor(selection: caret(first.caret))
        text = SpeechEdit(range: caret(0), replacement: "Draft ").apply(to: text)
        anchor.follow(edit: caret(0), replacementLength: 6)
        XCTAssertEqual(text, "Draft Plan: add a test")

        // Resumed and paused again: the second part follows the first.
        guard let second = insert("and run it", into: text, anchor: anchor) else { return }
        XCTAssertEqual(second.text, "Draft Plan: add a test and run it")
    }

    func testWholeTextReplacedMovesTheAnchorToTheEnd() {
        var anchor = SpeechAnchor(selection: caret(3))
        anchor.textReplaced(newLength: 12)
        XCTAssertEqual(anchor.range, caret(12))
    }

    func testFallbackAppendsAtTheEnd() {
        XCTAssertEqual(SpeechInsertion.appended("more", to: "text "), "text more")
        XCTAssertEqual(SpeechInsertion.appended("more", to: ""), "more")
        XCTAssertEqual(SpeechInsertion.appended("  ", to: "keep"), "keep")
    }

    /// A failure inserts nothing: the machine gives no insert effect and the text is unchanged.
    func testFailureLeavesTheTextUntouched() {
        var control = SpeechControl()
        let now = Date(timeIntervalSince1970: 0)
        _ = control.press(at: now)
        control.started(at: now)
        _ = control.press(at: now)
        let effect = control.transcribed("", error: "Recognition failed.")
        XCTAssertEqual(effect, .none)
        let text = "unchanged"
        let plan = SpeechInsertion.plan(
            text: text, anchor: SpeechAnchor(selection: caret(3)), transcript: "",
            selection: caret(3), markedRange: nil, movesCaret: true
        )
        XCTAssertEqual(plan, .nothing)
    }
}
