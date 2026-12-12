// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Native typing registers its own undo. These entries cover edits that arrive through the model.
@MainActor
public final class PromptEditorUndo {
    public struct Snapshot: Sendable {
        public let text: String
        public let selection: NSRange
        fileprivate var state: CurrentPromptDraft.EditorState?
        public init(_ text: String, selection: NSRange) { self.text = text; self.selection = selection }
        public func selection(afterApplying newText: String) -> NSRange {
            guard selection.location >= 0, selection.length >= 0, selection.location <= text.utf16.count,
                  selection.length <= text.utf16.count - selection.location else {
                return NSRange(location: newText.utf16.count, length: 0)
            }
            return PromptTextEdit(from: text, to: newText).moves(selection)
        }
    }

    /// One undo step can span several live updates from the same recording.
    @MainActor private final class Step {
        var expected: CurrentPromptDraft.EditorState?
        init(_ expected: CurrentPromptDraft.EditorState?) { self.expected = expected }
    }

    private var installed = false
    private weak var owner: CurrentPromptDraft?
    private var displayed: CurrentPromptDraft.EditorState?
    private var lastDictation: (id: UUID, step: Step)?
    public init() {}

    /// The draft already has the incoming text. Pair the editor's outgoing text with
    /// the recording boundaries from its previous render or last native keystroke.
    public func prepare(_ editor: Snapshot, draft: CurrentPromptDraft?, manager: UndoManager?) -> Snapshot? {
        defer {
            installed = true
            owner = draft
            displayed = draft?.editorState
        }
        guard installed else { return nil }
        guard owner === draft, (displayed == nil) == (draft == nil) else {
            lastDictation = nil
            manager?.removeAllActions()
            return nil
        }
        if let displayed, !displayed.text.utf8.elementsEqual(editor.text.utf8) { return nil }
        var before = editor
        before.state = displayed
        return before
    }

    public func separateTyping(in draft: CurrentPromptDraft? = nil) {
        lastDictation = nil
        if let draft, draft === owner { displayed = draft.editorState }
    }

    public func restore(_ saved: Snapshot, replacing expected: CurrentPromptDraft.EditorState?,
                        editor: Snapshot, draft: CurrentPromptDraft?) -> Snapshot? {
        if draft == nil, expected == nil, saved.state == nil { return editor }
        guard let draft, draft === owner, let expected, let state = saved.state,
              editor.text.utf8.elementsEqual(expected.text.utf8),
              draft.restoreEditorState(state, replacing: expected) else { return nil }
        displayed = state
        var inverse = editor
        inverse.state = expected
        return inverse
    }

    public func record(_ before: Snapshot, dictation: UUID?, manager: UndoManager?,
                       restore: @escaping @MainActor (Snapshot, CurrentPromptDraft.EditorState?) -> Snapshot?) {
        guard let manager else { return }
        if let lastDictation, lastDictation.id == dictation, lastDictation.step.expected == before.state {
            lastDictation.step.expected = displayed
            return
        }
        let step = Step(displayed)
        lastDictation = dictation.map { ($0, step) }
        let ownsGroup = manager.groupingLevel == 0
        if ownsGroup { manager.beginUndoGrouping() }
        register(before, step: step, name: dictation == nil ? "Prompt edit" : "Dictation", manager: manager, restore: restore)
        if ownsGroup { manager.endUndoGrouping() }
    }

    private func register(_ state: Snapshot, step: Step, name: String, manager: UndoManager,
                          restore: @escaping @MainActor (Snapshot, CurrentPromptDraft.EditorState?) -> Snapshot?) {
        manager.registerUndo(withTarget: self) { [weak manager] target in
            MainActor.assumeIsolated {
                target.separateTyping()
                guard let manager, let inverse = restore(state, step.expected) else { return }
                target.register(inverse, step: Step(state.state), name: name, manager: manager, restore: restore)
            }
        }
        manager.setActionName(name)
    }
}
