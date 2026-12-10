// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
import VaporMacCore
@testable import VaporApp

/// Spoken text in a real text view: one undo step, and an input method's composition is
/// never broken. These drive marked text, so they run in CI only.
@MainActor
final class SpeechComposerInsertionTests: XCTestCase {
    @MainActor
    private final class UndoDelegate: NSObject, NSTextViewDelegate {
        let manager = UndoManager()
        func undoManager(for view: NSTextView) -> UndoManager? { manager }
    }

    private var delegate: UndoDelegate!
    private var textView: NSTextView!

    override func setUp() async throws {
        delegate = UndoDelegate()
        textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        textView.allowsUndo = true
        textView.delegate = delegate
    }

    private func request(_ text: String, movesCaret: Bool = true) -> SpeechInsertionRequest {
        SpeechInsertionRequest(composer: nil, text: text, movesCaret: movesCaret)
    }

    func testAnInsertionIsOneUndoStepNamedDictation() {
        textView.string = "Open the file"
        textView.setSelectedRange(NSRange(location: 9, length: 4))
        let inserter = ComposerSpeechInserter()
        inserter.listeningBegan(in: textView)
        XCTAssertTrue(inserter.apply(request("readme and the notes"), to: textView, undoManager: delegate.manager))
        XCTAssertEqual(textView.string, "Open the readme and the notes")
        XCTAssertEqual(delegate.manager.undoActionName, "Dictation")
        delegate.manager.undo()
        XCTAssertEqual(textView.string, "Open the file", "one undo removes the whole insertion")
    }

    func testTheSameRequestIsAppliedOnce() {
        textView.string = "Hi"
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        let inserter = ComposerSpeechInserter()
        inserter.listeningBegan(in: textView)
        let once = request("there")
        inserter.apply(once, to: textView, undoManager: delegate.manager)
        inserter.apply(once, to: textView, undoManager: delegate.manager)
        XCTAssertEqual(textView.string, "Hi there")
    }

    func testMarkedTextAtThePauseIsCommittedFirst() {
        textView.string = "前に"
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        let inserter = ComposerSpeechInserter()
        inserter.listeningBegan(in: textView)
        textView.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        let pending = request("words")
        XCTAssertFalse(inserter.apply(pending, to: textView, undoManager: delegate.manager),
                       "an open composition waits")
        XCTAssertEqual(textView.string, "前にかん")
        textView.insertText("漢", replacementRange: textView.markedRange())
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertTrue(inserter.apply(pending, to: textView, undoManager: delegate.manager))
        XCTAssertEqual(textView.string, "前にwords漢", "the words go at the anchor, the committed text stays whole")
    }

    func testMarkedTextAtResumeIsNotTheAnchor() {
        textView.string = "abc"
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        textView.setMarkedText("de", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        let inserter = ComposerSpeechInserter()
        inserter.listeningBegan(in: textView)
        textView.insertText("DE", replacementRange: textView.markedRange())
        inserter.follow(edit: NSRange(location: 3, length: 2), replacement: "DE")
        XCTAssertTrue(inserter.apply(request("more"), to: textView, undoManager: delegate.manager))
        XCTAssertTrue(textView.string.hasPrefix("abcDE"), "the composition was committed whole")
        XCTAssertTrue(textView.string.hasSuffix("more"), "the words follow it")
    }
}
