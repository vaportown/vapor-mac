// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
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

    func testShimmerUsesTheChangedGlyphsOnceAndLeavesTextSelectionAndUndoAlone() async throws {
        let draft = CurrentPromptDraft()
        draft.edit(text: "Before\n")
        let id = UUID()
        draft.appendSpeech("a meeting transcript", id: id)
        draft.edit(text: draft.body.text + "\nAfter")
        let job = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "Summary" })
        await job.value
        let change = try XCTUnwrap(draft.transcriptChange)
        let window = NSWindow(contentRect: textView.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = textView
        defer { window.contentView = nil }
        textView.string = draft.body.text
        textView.wantsLayer = true
        let selection = NSRange(location: 0, length: 6)
        textView.setSelectedRange(selection)
        let shimmer = TranscriptShimmer()
        func strips() -> [CALayer] {
            textView.layer?.sublayers?.filter { layer in
                layer.sublayers?.contains { $0.animation(forKey: "transcript") != nil } == true
            } ?? []
        }
        shimmer.update(change, in: textView)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(strips().isEmpty)
        } else {
            let highlight = try XCTUnwrap(strips().first)
            XCTAssertNotNil(highlight.mask?.contents)
            XCTAssertGreaterThan(highlight.bounds.width, 0)
            XCTAssertLessThan(highlight.bounds.width, textView.bounds.width)
            XCTAssertLessThan(highlight.bounds.height, textView.bounds.height)
            shimmer.update(change, in: textView)
            XCTAssertTrue(highlight === strips().first)
            shimmer.clear()
            shimmer.update(change, in: textView)
            XCTAssertTrue(strips().isEmpty)
        }
        XCTAssertEqual(textView.string, "Before\nSummary\nAfter")
        XCTAssertEqual(textView.selectedRange(), selection)
        XCTAssertFalse(delegate.manager.canUndo)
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

    private func area(_ draft: CurrentPromptDraft, didRead: @escaping () -> Void = {}) -> VaporComposerTextArea {
        let binding = Binding(get: {
            didRead()
            return draft.body.text
        }, set: { draft.edit(text: $0) })
        return VaporComposerTextArea(text: binding, placeholder: "", isEnabled: true, focusRequest: 0,
            onFocusChange: { _ in }, onSubmit: {}, onAttach: { _ in }, onNotice: { _ in },
            onWidthChange: { _ in }, onDropTargetChange: { _ in }, speech: ComposerSpeech(draft: draft))
    }

    private func connect(_ draft: CurrentPromptDraft, to scroll: VaporComposerScrollView) -> VaporComposerTextArea.Coordinator {
        let coordinator = area(draft).makeCoordinator()
        coordinator.scrollView = scroll
        scroll.composerTextView.delegate = coordinator
        coordinator.update(scroll)
        return coordinator
    }

    func testMovingTheCaretReadsTheDraftOnlyToFinishComposition() {
        let draft = CurrentPromptDraft()
        draft.edit(text: "Draft")
        var reads = 0
        let coordinator = area(draft) { reads += 1 }.makeCoordinator()
        let change = Notification(name: NSTextView.didChangeSelectionNotification, object: textView)
        textView.string = "Draft"
        let initialReads = reads
        coordinator.textViewDidChangeSelection(change)
        XCTAssertEqual(reads, initialReads)

        let other = UUID()
        draft.compositionChanged(coordinator.composerID, active: true)
        draft.compositionChanged(other, active: true)
        textView.string = "Uncommitted"
        coordinator.textViewDidChangeSelection(change)
        draft.compositionChanged(other, active: false)
        XCTAssertTrue(draft.hasMarkedText)
        textView.string = "Draft"
        coordinator.textViewDidChangeSelection(change)
        XCTAssertFalse(draft.hasMarkedText)
        XCTAssertEqual(draft.body.text, "Draft")
    }

    func testTypingBeforeTheNextRenderReconcilesTheEditorAndDraft() throws {
        let draft = CurrentPromptDraft(), take = UUID()
        draft.edit(text: "Draft")
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        draft.appendSpeech("meeting", id: take)
        manager.beginUndoGrouping()
        editor.insertText("!", replacementRange: NSRange(location: 0, length: 0))
        manager.endUndoGrouping()
        XCTAssertEqual(editor.string, "!Draft meeting")
        XCTAssertEqual(draft.body.text, editor.string)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
        coordinator.update(scroll)
        XCTAssertEqual(editor.string, "!Draft meeting")
        manager.undo()
        XCTAssertEqual(editor.string, "Draft meeting")
        XCTAssertEqual(draft.body.text, editor.string)
        XCTAssertEqual(draft.transcripts.first?.id, take)
        XCTAssertTrue(manager.canUndo)
        manager.undo()
        XCTAssertEqual(editor.string, "Draft")
        XCTAssertEqual(draft.body.text, editor.string)
        XCTAssertTrue(draft.transcripts.isEmpty)
        manager.redo()
        XCTAssertEqual(editor.string, "Draft meeting")
        manager.redo()
        XCTAssertEqual(editor.string, "!Draft meeting")
        XCTAssertEqual(draft.body.text, editor.string)
        XCTAssertEqual(draft.transcripts.first?.id, take)
    }

    func testUndoBeforeRenderCoalescesIncomingSpeechWithItsTake() throws {
        let draft = CurrentPromptDraft(), take = UUID()
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        draft.appendSpeech("first", id: take)
        coordinator.update(scroll)
        draft.appendSpeech("second", id: take)
        let complete = draft.editorState
        XCTAssertEqual(editor.string, "first")

        manager.undo()
        coordinator.update(scroll)
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(draft.body.text, "")
        XCTAssertTrue(draft.transcripts.isEmpty)
        XCTAssertFalse(manager.canUndo)
        XCTAssertTrue(manager.canRedo)
        manager.redo()
        XCTAssertEqual(draft.editorState, complete)
        XCTAssertEqual(editor.string, "first second")
    }

    func testUndoBeforeRenderFindsTheFirstRecordingWithTheKeyboard() throws {
        let draft = CurrentPromptDraft(), scroll = VaporComposerScrollView()
        let coordinator = connect(draft, to: scroll)
        let editor = scroll.composerTextView
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        draft.appendSpeech("first", id: UUID())
        let complete = draft.editorState
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: 0, context: nil, characters: "z", charactersIgnoringModifiers: "z",
            isARepeat: false, keyCode: 6))
        editor.keyDown(with: key)
        coordinator.update(scroll)
        XCTAssertTrue(draft.transcripts.isEmpty)
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(manager.canRedo)
        manager.redo()
        XCTAssertEqual(draft.editorState, complete)
        XCTAssertEqual(editor.string, "first")
    }

    func testRedoBeforeRenderKeepsNewSpeechAndDropsTheSupersededRedo() throws {
        let draft = CurrentPromptDraft(), scroll = VaporComposerScrollView()
        let coordinator = connect(draft, to: scroll)
        let editor = scroll.composerTextView
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        draft.appendSpeech("old", id: UUID())
        coordinator.update(scroll)
        manager.undo()
        XCTAssertTrue(manager.canRedo)
        draft.appendSpeech("new", id: UUID())
        let latest = draft.editorState

        manager.redo()
        XCTAssertEqual(editor.string, "new")
        XCTAssertEqual(draft.editorState, latest)
        XCTAssertFalse(manager.canRedo)
        XCTAssertTrue(manager.canUndo)
        manager.undo()
        XCTAssertEqual(editor.string, "")
        manager.redo()
        XCTAssertEqual(draft.editorState, latest)
        XCTAssertEqual(editor.string, "new")
    }

    func testAnUnrenderedChunkExtendsTheSameDictationBeforeTyping() throws {
        let draft = CurrentPromptDraft(), take = UUID()
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        draft.appendSpeech("first", id: take)
        // A draft update can be visible before SwiftUI rebuilds the parent.
        coordinator.update(scroll)
        XCTAssertEqual(manager.undoActionName, "Dictation")
        XCTAssertEqual(editor.string, "first")
        draft.appendSpeech("second", id: take)
        manager.beginUndoGrouping()
        editor.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        manager.endUndoGrouping()
        let final = draft.editorState
        XCTAssertEqual(editor.string, "first second!")
        manager.undo()
        XCTAssertEqual(editor.string, "first second")
        manager.undo()
        XCTAssertTrue(draft.transcripts.isEmpty)
        XCTAssertEqual(editor.string, "")
        XCTAssertFalse(manager.canUndo)
        manager.redo()
        XCTAssertEqual(editor.string, "first second")
        manager.redo()
        XCTAssertEqual(draft.editorState, final)
        XCTAssertEqual(editor.string, draft.body.text)
    }

    func testUndoCrossesAnUnrenderedSummaryBeforeReplayingEarlierNativeTyping() async throws {
        let draft = CurrentPromptDraft(), take = UUID()
        draft.appendSpeech("A much longer recording", id: take)
        let initial = draft.editorState
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        editor.insertText(" note", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        manager.endUndoGrouping()
        let typed = draft.editorState
        let job = try XCTUnwrap(draft.transform(take, with: .summarize) { _, _ in "Brief" })
        await job.value
        let shortened = draft.editorState
        manager.beginUndoGrouping()
        editor.insertText("!", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        manager.endUndoGrouping()
        coordinator.update(scroll)
        let final = draft.editorState
        XCTAssertEqual(editor.string, "Brief note!")
        for expected in [shortened, typed, initial] {
            manager.undo()
            XCTAssertEqual(draft.editorState, expected)
            XCTAssertEqual(editor.string, draft.body.text)
            guard draft.editorState == expected else { return }
        }
        for expected in [typed, shortened, final] {
            manager.redo()
            XCTAssertEqual(draft.editorState, expected)
            XCTAssertEqual(editor.string, draft.body.text)
        }
    }

    func testPostSubmitTypingCannotResurrectASentPromptWithASharedPrefix() throws {
        let draft = CurrentPromptDraft()
        draft.edit(text: "Ask old")
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(draft.consume(revision: draft.revision))
        draft.edit(text: "Ask new")
        editor.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        coordinator.update(scroll)
        XCTAssertEqual(editor.string, "Ask new!")
        XCTAssertEqual(draft.body.text, editor.string)
        manager.undo()
        XCTAssertEqual(editor.string, "Ask new")
        XCTAssertEqual(draft.body.text, editor.string)
        XCTAssertFalse(manager.canUndo)
        manager.redo()
        XCTAssertEqual(editor.string, "Ask new!")
    }

    func testNativeInsertionCreatesOneEditableSegmentAtTheOriginalCaret() async throws {
        let draft = CurrentPromptDraft()
        let scroll = VaporComposerScrollView()
        let editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        editor.insertText("Before after", replacementRange: NSRange(location: 0, length: 0))
        manager.endUndoGrouping()
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        let recording = SpeechInsertionRequest(composer: coordinator.composerID, text: "um words", movesCaret: true)
        coordinator.parent.speech.insertion = recording
        coordinator.update(scroll)
        XCTAssertEqual(draft.body.text, "Before um words after")
        XCTAssertEqual(draft.transcripts.first?.text(in: draft.body.text), "um words")
        coordinator.parent.speech.insertion = nil
        let inserted = draft.editorState
        manager.undo()
        XCTAssertEqual(draft.body.text, "Before after")
        XCTAssertTrue(draft.transcripts.isEmpty)
        manager.undo()
        XCTAssertEqual(draft.body.text, "")
        manager.redo()
        XCTAssertEqual(draft.body.text, "Before after")
        manager.redo()
        XCTAssertEqual(draft.editorState, inserted)
        XCTAssertEqual(draft.transcripts.first?.id, recording.id)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        let job = try XCTUnwrap(draft.transform(recording.id, with: .cleanUp) { _, _ in "words" })
        await job.value
        coordinator.update(scroll)
        XCTAssertEqual(editor.string, "Before words after")
        XCTAssertEqual(editor.selectedRange().location, 0)
        editor.undoManager?.undo()
        XCTAssertEqual(draft.body.text, "Before um words after")
        editor.undoManager?.redo()
        XCTAssertEqual(draft.transcripts.first?.action, .cleanUp)
        draft.restoreTranscript(recording.id)
        XCTAssertEqual(draft.body.text, "Before um words after")
    }

    func testNativeTypingUndoRestoresTheSummaryAndThenTheOriginal() async throws {
        let draft = CurrentPromptDraft(), id = UUID()
        draft.edit(text: "Before\n")
        draft.appendSpeech("The complete original.", id: id)
        draft.edit(text: draft.body.text + "\nAfter")
        let original = draft.editorState
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        let job = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "Summary." })
        await job.value
        coordinator.update(scroll)
        let summary = draft.editorState

        editor.setSelectedRange(NSRange(location: 10, length: 0))
        manager.beginUndoGrouping()
        for letter in ["x", "y", "z"] { editor.insertText(letter, replacementRange: editor.selectedRange()) }
        manager.endUndoGrouping()
        editor.breakUndoCoalescing()
        XCTAssertEqual(editor.string, "Before\nSumxyzmary.\nAfter")
        XCTAssertNil(draft.transcripts.first?.action)
        let typed = draft.editorState
        manager.undo()
        XCTAssertEqual(draft.editorState, summary)
        XCTAssertEqual(draft.transcripts.first?.action, .summarize)
        manager.redo()
        XCTAssertEqual(draft.editorState, typed)
        manager.undo()
        manager.undo()
        XCTAssertEqual(draft.editorState, original)
        XCTAssertEqual(editor.string, "Before\nThe complete original.\nAfter")
        manager.redo()
        XCTAssertEqual(draft.editorState, summary)
        draft.restoreTranscript(id)
        XCTAssertEqual(draft.editorState, original)
    }

    func testDeletingATakeAndUndoingRestoresBothRecordingIdentities() async throws {
        let draft = CurrentPromptDraft(), first = UUID(), second = UUID()
        draft.appendSpeech("First.", id: first)
        draft.edit(text: draft.body.text + "\nNote\n")
        draft.appendSpeech("The complete original.", id: second)
        draft.edit(text: draft.body.text + "\nAfter")
        let job = try XCTUnwrap(draft.transform(second, with: .summarize) { _, _ in "Summary." })
        await job.value
        let summary = draft.editorState
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        editor.insertText("", replacementRange: try XCTUnwrap(draft.transcripts.last?.range))
        manager.endUndoGrouping()
        XCTAssertEqual(draft.transcripts.map(\.id), [first])
        let erased = draft.editorState
        manager.undo()
        XCTAssertEqual(draft.editorState, summary)
        manager.redo()
        XCTAssertEqual(draft.editorState, erased)
        manager.undo()
        draft.restoreTranscript(second)
        coordinator.update(scroll)
        XCTAssertEqual(editor.string, "First.\nNote\nThe complete original.\nAfter")
        XCTAssertEqual(draft.transcripts.map(\.id), [first, second])
    }

    func testRewriteBeforeIdenticalTypedWordsMovesSelectionAndLiveInsertionTogether() async throws {
        let draft = CurrentPromptDraft(), id = UUID()
        draft.appendSpeech("go go", id: id)
        draft.edit(text: draft.body.text + " go")
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        editor.setSelectedRange(NSRange(location: 6, length: 2))
        coordinator.parent.speech.ownerID = coordinator.composerID
        _ = coordinator.parent.speech.control.press(at: Date())
        coordinator.update(scroll)
        let job = try XCTUnwrap(draft.transform(id, with: .summarize) { _, _ in "go" })
        await job.value
        coordinator.update(scroll)
        XCTAssertEqual(editor.string, "go go")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
        coordinator.parent.speech.insertion = SpeechInsertionRequest(composer: coordinator.composerID,
                                                                    text: "home", movesCaret: true)
        coordinator.update(scroll)
        XCTAssertEqual(editor.string, "go home")
        XCTAssertEqual(draft.transcripts.first?.action, .summarize)
    }

    func testUndoRestoreRetainsBothTakesTypedEdgesAndTheOriginal() async throws {
        let draft = CurrentPromptDraft(), first = UUID(), second = UUID()
        draft.edit(text: "Intro\n")
        draft.appendSpeech("First take.", id: first)
        draft.edit(text: draft.body.text + "\nNote\n")
        draft.appendSpeech("A long second take.", id: second)
        draft.edit(text: draft.body.text + "\nEnding")
        let job = try XCTUnwrap(draft.transform(second, with: .summarize) { _, _ in "Summary." })
        await job.value
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false
        let summarized = draft.editorState
        draft.restoreTranscript(second)
        coordinator.update(scroll)
        let restored = draft.editorState

        let pending = try XCTUnwrap(draft.transform(second, with: .cleanUp) { _, _ in "Late replacement." })
        let attachment = ComposerAttachment(kind: .text, path: "/tmp/notes.txt")
        draft.edit(attachments: [attachment])
        manager.undo()
        await pending.value
        XCTAssertTrue(pending.isCancelled)
        XCTAssertEqual(draft.editorState, summarized)
        XCTAssertEqual(editor.string, "Intro\nFirst take.\nNote\nSummary.\nEnding")
        XCTAssertEqual(draft.body.attachments, [attachment])
        manager.redo()
        XCTAssertEqual(draft.editorState, restored)
        manager.undo()
        draft.restoreTranscript(second)
        coordinator.update(scroll)
        XCTAssertEqual(draft.editorState, restored)
        XCTAssertEqual(editor.string, "Intro\nFirst take.\nNote\nA long second take.\nEnding")
    }

    func testNativeUndoRejectsMatchingTextAfterRecordingsChangeOrDraftSwitches() throws {
        let draft = CurrentPromptDraft(), scroll = VaporComposerScrollView()
        draft.edit(text: "Unsent notes")
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(scroll.composerTextView.undoManager)
        manager.groupsByEvent = false
        draft.appendSpeech("spoken", id: UUID())
        coordinator.update(scroll)
        let visible = draft.body.text
        draft.edit(text: "")
        draft.edit(text: visible)
        manager.undo()
        XCTAssertEqual(draft.body.text, visible)
        XCTAssertTrue(draft.transcripts.isEmpty)
        XCTAssertEqual(scroll.composerTextView.string, visible)

        coordinator.update(scroll)
        draft.appendSpeech("again", id: UUID())
        coordinator.update(scroll)
        XCTAssertTrue(manager.canUndo)
        let other = CurrentPromptDraft()
        other.edit(text: draft.body.text)
        coordinator.parent = area(other)
        coordinator.update(scroll)
        XCTAssertFalse(manager.canUndo)
        XCTAssertFalse(manager.canRedo)
        XCTAssertEqual(other.body.text, visible + " again")
        XCTAssertTrue(other.transcripts.isEmpty)
    }

    func testCoalescedLiveSpeechRestoresTheWholeTake() throws {
        let draft = CurrentPromptDraft(), take = UUID(), scroll = VaporComposerScrollView()
        draft.edit(text: "Typed")
        let coordinator = connect(draft, to: scroll)
        let manager = try XCTUnwrap(scroll.composerTextView.undoManager)
        manager.groupsByEvent = false
        for words in ["first", "last"] {
            draft.appendSpeech(words, id: take)
            coordinator.update(scroll)
        }
        let complete = draft.editorState
        manager.undo()
        XCTAssertEqual(draft.body.text, "Typed")
        XCTAssertTrue(draft.transcripts.isEmpty)
        manager.redo()
        XCTAssertEqual(draft.editorState, complete)
        XCTAssertEqual(scroll.composerTextView.string, "Typed first last")
        XCTAssertEqual(draft.transcripts.first?.id, take)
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
