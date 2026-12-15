// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Native typing owns its undo groups. Track the recording information those edits
/// cannot reconstruct, and register replacements that arrive through the model.
@MainActor
public final class PromptEditorUndo {
    /// A keyboard shortcut or menu can reach the manager before SwiftUI renders
    /// a recording. Install that edit before the system chooses a group to replay.
    @MainActor
    public final class Manager: UndoManager {
        private let reconcile: @MainActor () -> Bool
        private var handlingCommand = false

        public init(reconcile: @escaping @MainActor () -> Bool) {
            self.reconcile = reconcile
            super.init()
        }

        public override func undo() { replay(redo: false) }
        public override func redo() { replay(redo: true) }

        private func replay(redo: Bool) {
            guard !handlingCommand, !isUndoing, !isRedoing else { return }
            handlingCommand = true
            defer { handlingCommand = false }
            guard reconcile() else { return }
            if redo {
                if super.canRedo { super.redo() }
            } else if super.canUndo {
                super.undo()
            }
        }
    }

    public struct Snapshot: Sendable {
        public let text: String
        public let selection: NSRange
        fileprivate var state: CurrentPromptDraft.EditorState?
        fileprivate var replacement: NSRange?
        fileprivate var incoming: (from: CurrentPromptDraft.EditorState, selection: NSRange, dictation: UUID?)?
        public init(_ text: String, selection: NSRange) { self.text = text; self.selection = selection }
        public func change(to newText: String) -> PromptTextEdit {
            PromptTextEdit(from: text, to: newText, replacing: replacement)
        }
        public func selection(afterApplying newText: String) -> NSRange {
            guard selection.location >= 0, selection.length >= 0, selection.location <= text.utf16.count,
                  selection.length <= text.utf16.count - selection.location else {
                return NSRange(location: newText.utf16.count, length: 0)
            }
            return change(to: newText).moves(selection)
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
    private var typing: [CurrentPromptDraft.EditorState.NativeEdit] = []
    private var undone: [CurrentPromptDraft.EditorState.NativeEdit] = []
    private weak var systemManager: UndoManager?
    private var reconcile: (@MainActor (String) -> Void)?
    private var reconciling = false
    public init() {}

    /// UIKit owns the typing stack. A system gesture goes straight to that
    /// manager, bypassing the editor's buttons and key commands. Its checkpoint
    /// precedes group selection, while the will-undo notification comes too late.
    public func observeSystemManager(_ manager: UndoManager?, reconcile: (@MainActor (String) -> Void)? = nil) {
        guard manager == nil || manager !== systemManager else { return }
        let center = NotificationCenter.default
        center.removeObserver(self, name: .NSUndoManagerCheckpoint, object: systemManager)
        systemManager = manager
        self.reconcile = manager == nil ? nil : reconcile
        if let manager {
            center.addObserver(self, selector: #selector(checkpoint), name: .NSUndoManagerCheckpoint, object: manager)
        }
    }

    @objc private func checkpoint(_ notification: Notification) {
        guard !reconciling, let manager = systemManager, manager === notification.object as? UndoManager,
              !manager.isUndoing, !manager.isRedoing, manager.isUndoRegistrationEnabled,
              let owner, let displayed, displayed != owner.editorState else { return }
        reconciling = true
        defer { reconciling = false }
        reconcile?(displayed.text)
    }

    /// A refresh can arrive between UIKit changing storage and reporting the edit.
    /// An abandoned edit leaves the displayed text unchanged and must not block a refresh.
    public func hasUncommittedChange(_ text: String, in draft: CurrentPromptDraft) -> Bool {
        guard owner === draft, let displayed else { return false }
        return !displayed.text.utf8.elementsEqual(text.utf8)
    }

    /// The draft already has the incoming text. Pair the editor's outgoing text with
    /// the recording boundaries from its previous render or last native keystroke.
    public func prepare(_ editor: Snapshot, draft: CurrentPromptDraft?, manager: UndoManager?) -> Snapshot? {
        let incoming = draft?.editorState
        defer {
            installed = true
            owner = draft
            displayed = incoming
        }
        guard installed else { return nil }
        guard owner === draft, displayed?.documentID == incoming?.documentID else {
            forgetTyping()
            manager?.removeAllActions()
            return nil
        }
        if let displayed, !displayed.text.utf8.elementsEqual(editor.text.utf8) {
            forgetTyping()
            return nil
        }
        var before = editor
        before.state = displayed
        if let displayed, let incoming, displayed != incoming {
            if displayed.text.utf8.elementsEqual(incoming.text.utf8) { forgetTyping() }
            else { before.replacement = displayed.rewrittenRange(to: incoming) }
        }
        return before
    }

    public func separateTyping() {
        lastDictation = nil
    }

    private func forgetTyping() {
        separateTyping()
        typing.removeAll()
        undone.removeAll()
    }

    /// Intercept an edit with stale offsets before the text system records them
    /// for Undo. The editor installs the result as a replacement of the latest draft.
    public func pendingEdit(_ visible: String, replacing range: NSRange, with words: String,
                            in draft: CurrentPromptDraft, manager: UndoManager?) -> (before: Snapshot, caret: NSRange)? {
        guard draft === owner, let displayed, manager?.isUndoing != true, manager?.isRedoing != true else { return nil }
        let sameDocument = displayed.documentID == draft.editorState.documentID
        if !sameDocument {
            forgetTyping()
            manager?.removeAllActions()
        }
        guard !visible.utf8.elementsEqual(draft.body.text.utf8), visible.utf8.elementsEqual(displayed.text.utf8),
              let text = PromptTextEdit.replacing(range, in: visible, with: words) else { return nil }
        // The next render will see the combined text. Keep the intervening model
        // change here so Undo reaches the text on which native offsets were based.
        let dictation = draft.lastDictation
        guard var result = rebase(text, replacing: range, dictation: nil, in: draft) else { return nil }
        if sameDocument { result.before.incoming = (displayed, range, dictation) }
        self.displayed = draft.editorState
        return result
    }

    private func rebase(_ text: String, replacing range: NSRange?, dictation: UUID?, in draft: CurrentPromptDraft)
        -> (before: Snapshot, caret: NSRange)? {
        let current = draft.editorState
        guard let edit = displayed?.rebasing(text, replacing: range, onto: current),
              let target = edit.ranges.first else { return nil }
        var before = Snapshot(current.text, selection: target)
        before.state = current
        for (index, span) in edit.ranges.enumerated().reversed() {
            guard let next = PromptTextEdit.replacing(span, in: draft.body.text, with: index == 0 ? edit.words : "") else { return nil }
            draft.edit(text: next, dictation: index == 0 ? dictation : nil, replacing: span)
        }
        // An input method may send another edit before rendering the combined text.
        displayed = edit.visible
        return (before, edit.caret)
    }

    /// Called from the text system, including Undo and Redo. Never register another
    /// action here: AppKit and UIKit decide where a typing group begins and ends.
    public func nativeEdit(_ text: String, replacing range: NSRange?, dictation: UUID? = nil,
                           in draft: CurrentPromptDraft, manager: UndoManager?) {
        guard !installed || draft === owner else { forgetTyping(); return }
        let before = draft.editorState
        separateTyping()
        if let displayed, !displayed.text.utf8.elementsEqual(before.text.utf8) {
            guard manager?.isUndoing != true, manager?.isRedoing != true else { return }
            _ = rebase(text, replacing: range, dictation: dictation, in: draft)
            return
        }
        defer { displayed = draft.editorState }
        guard let manager, displayed == before else {
            forgetTyping()
            if manager?.isUndoing == true || manager?.isRedoing == true { return }
            draft.edit(text: text, dictation: dictation, replacing: range)
            return
        }
        if manager.isUndoing || manager.isRedoing {
            let undo = manager.isUndoing
            let history = undo ? typing : undone
            if undo, history.isEmpty, draft.transcripts.isEmpty {
                // Typing before the first recording needed no metadata. If Undo crosses
                // that point, keep Redo aligned with the later dictation.
                draft.edit(text: text, replacing: range)
                if !undone.isEmpty, let step = draft.editorState.nativeEdit(to: before, replacing: nil) {
                    undone.append(step)
                }
            } else if let match = before.replay(history, undoing: undo, to: text),
               draft.restoreEditorState(match.state, replacing: before) {
                if undo {
                    undone.append(contentsOf: typing.suffix(match.count).reversed())
                    typing.removeLast(match.count)
                } else {
                    typing.append(contentsOf: undone.suffix(match.count).reversed())
                    undone.removeLast(match.count)
                }
            } else {
                forgetTyping()
                draft.edit(text: text, replacing: range)
            }
            return
        }
        let hadRecordings = !draft.transcripts.isEmpty
        draft.edit(text: text, dictation: dictation, replacing: range)
        guard manager.isUndoRegistrationEnabled else { forgetTyping(); return }
        undone.removeAll()
        if hadRecordings || !draft.transcripts.isEmpty || !typing.isEmpty,
           let step = before.nativeEdit(to: draft.editorState, replacing: range) {
            typing.append(step)
        }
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
        inverse.replacement = expected.rewrittenRange(to: state)
        return inverse
    }

    public func record(_ before: Snapshot, dictation: UUID?, manager: UndoManager?,
                       restore: @escaping @MainActor (Snapshot, CurrentPromptDraft.EditorState?) -> Snapshot?) {
        guard let manager, manager.isUndoRegistrationEnabled else { separateTyping(); return }
        undone.removeAll()
        var before = before
        if let incoming = before.incoming {
            before.incoming = nil
            var visible = Snapshot(incoming.from.text, selection: incoming.selection)
            visible.state = incoming.from
            let added = append(visible, expected: before.state, dictation: incoming.dictation, manager: manager, restore: restore)
            // The editor may already have opened the current event's group. Keep
            // the keystroke separate while leaving the caller's group depth intact.
            if added, manager.groupingLevel == 1 {
                manager.endUndoGrouping()
                manager.beginUndoGrouping()
            }
        }
        append(before, expected: displayed, dictation: dictation, manager: manager, restore: restore)
    }

    /// Coalescing into the previous group leaves the new one empty. Closing that
    /// empty group would put a no-op between the keystroke and the recording.
    @discardableResult
    private func append(_ before: Snapshot, expected: CurrentPromptDraft.EditorState?, dictation: UUID?,
                        manager: UndoManager,
                        restore: @escaping @MainActor (Snapshot, CurrentPromptDraft.EditorState?) -> Snapshot?) -> Bool {
        if let lastDictation, lastDictation.id == dictation, lastDictation.step.expected == before.state {
            lastDictation.step.expected = expected
            return false
        }
        let step = Step(expected)
        lastDictation = dictation.map { ($0, step) }
        let ownsGroup = manager.groupingLevel == 0
        if ownsGroup { manager.beginUndoGrouping() }
        register(before, step: step, name: dictation == nil ? "Prompt edit" : "Dictation", manager: manager, restore: restore)
        if ownsGroup { manager.endUndoGrouping() }
        return true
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
