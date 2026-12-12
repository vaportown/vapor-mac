// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

/// Gives the software keyboard the same draft and dispatch actions as the composer.
struct IOSPromptEditor: UIViewRepresentable {
    @MainActor final class Selection { var range: NSRange? }
    let selection: Selection
    let draft: CurrentPromptDraft
    private var text: String { draft.body.text }
    var dictation: UUID?
    var beforeReplacingDraft: () -> Void = {}
    let canDispatch: Bool
    let voiceAvailable: Bool
    let onVoice: (Bool) -> Void
    let onDispatch: () -> Void

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: IOSPromptEditor
        weak var editor: UITextView?
        let promptUndo = PromptEditorUndo()
        let shimmer = TranscriptShimmer()
        let composition = UUID()
        var pendingEdit: NSRange?
        let dispatch = UIButton(type: .system)
        let voice = UIButton(type: .system)

        init(_ parent: IOSPromptEditor) { self.parent = parent }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            pendingEdit = range
            if textView.textStorage.length > 0, range == NSRange(location: 0, length: textView.textStorage.length),
               text != textView.text { parent.beforeReplacingDraft() }
            if textView.markedTextRange == nil,
               let edit = promptUndo.pendingEdit(textView.text, replacing: range, with: text, in: parent.draft,
                                                 manager: textView.undoManager) {
                pendingEdit = nil
                shimmer.clear()
                textView.textStorage.replaceCharacters(in: NSRange(location: 0, length: textView.textStorage.length), with: parent.text)
                textView.selectedRange = edit.caret
                registerUndo(edit.before, dictation: nil, in: textView)
                return false
            }
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            shimmer.clear()
            promptUndo.nativeEdit(textView.text, replacing: pendingEdit, in: parent.draft, manager: textView.undoManager)
            if textView.markedTextRange == nil, !textView.text.utf8.elementsEqual(parent.text.utf8) {
                let before = PromptEditorUndo.Snapshot(textView.text, selection: textView.selectedRange)
                _ = promptUndo.prepare(before, draft: parent.draft, manager: textView.undoManager)
                textView.textStorage.replaceCharacters(in: NSRange(location: 0, length: textView.textStorage.length), with: parent.text)
                textView.selectedRange = before.selection(afterApplying: parent.text)
            }
            pendingEdit = nil
            parent.draft.compositionChanged(composition, active: textView.markedTextRange != nil)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            parent.selection.range = textView.selectedRange
            if textView.markedTextRange != nil { parent.draft.compositionChanged(composition, active: true) }
            else if textView.text == parent.text { parent.draft.compositionChanged(composition, active: false) }
        }
        @objc func undoEdit() { editor?.undoManager?.undo() }
        @objc func redoEdit() { editor?.undoManager?.redo() }
        func updateText(in editor: UITextView) {
            guard editor.markedTextRange == nil else { return }
            let before = PromptEditorUndo.Snapshot(editor.text, selection: editor.selectedRange)
            let outgoing = promptUndo.prepare(before, draft: parent.draft, manager: editor.undoManager)
            guard !before.text.utf8.elementsEqual(parent.text.utf8) else { return }
            editor.textStorage.replaceCharacters(in: NSRange(location: 0, length: editor.textStorage.length), with: parent.text)
            editor.selectedRange = (outgoing ?? before).selection(afterApplying: parent.text)
            if let outgoing { registerUndo(outgoing, dictation: parent.dictation, in: editor) }
        }

        private func registerUndo(_ outgoing: PromptEditorUndo.Snapshot, dictation: UUID?, in editor: UITextView) {
            promptUndo.record(outgoing, dictation: dictation, manager: editor.undoManager) { [weak self, weak editor] saved, expected in
                guard let self, let editor, editor.markedTextRange == nil else { return nil }
                let current = PromptEditorUndo.Snapshot(editor.text, selection: editor.selectedRange)
                guard let inverse = self.promptUndo.restore(saved, replacing: expected, editor: current, draft: self.parent.draft) else { return nil }
                editor.textStorage.replaceCharacters(in: NSRange(location: 0, length: editor.textStorage.length), with: saved.text)
                editor.selectedRange = saved.selection
                return inverse
            }
        }
        @objc func dismissKeyboard() { editor?.resignFirstResponder() }
        @objc func up() { move(.up) }
        @objc func down() { move(.down) }
        @objc func send() { if parent.canDispatch { parent.onDispatch() } }
        @objc func beginVoice() { if parent.voiceAvailable { parent.onVoice(true) } }
        @objc func endVoice() { parent.onVoice(false) }

        private func move(_ direction: UITextLayoutDirection) {
            guard let editor, let selection = editor.selectedTextRange else { return }
            let edge = direction == .up ? selection.start : selection.end
            guard let point = editor.position(from: edge, in: direction, offset: 1) else { return }
            editor.selectedTextRange = editor.textRange(from: point, to: point)
            editor.scrollRangeToVisible(editor.selectedRange)
        }

        func accessory() -> UIView {
            let row = UIStackView()
            row.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
            row.autoresizingMask = [.flexibleWidth]
            row.backgroundColor = UIColor(VaporTheme.panelBg)
            row.axis = .horizontal
            row.distribution = .fillEqually
            for (button, title, label, handler) in [
                (UIButton(type: .system), "Esc", "Hide keyboard", #selector(dismissKeyboard)),
                (UIButton(type: .system), "Undo", "Undo edit", #selector(undoEdit)),
                (UIButton(type: .system), "Redo", "Redo edit", #selector(redoEdit)),
                (UIButton(type: .system), "↑", "Move up one line", #selector(up)),
                (UIButton(type: .system), "↓", "Move down one line", #selector(down)),
                (voice, "Voice", "Hold to dictate", #selector(beginVoice)),
                (dispatch, VaporShortcut.dispatch.symbols, "Dispatch session", #selector(send)),
            ] {
                if title == "Undo" || title == "Redo" {
                    button.setImage(UIImage(systemName: title == "Undo" ? "arrow.uturn.backward" : "arrow.uturn.forward"), for: .normal)
                } else {
                    button.setTitle(title, for: .normal)
                }
                button.accessibilityLabel = label
                button.tintColor = UIColor(VaporTheme.ink)
                button.titleLabel?.font = UIFont(name: VaporFontRegistry.regularPostScriptName, size: 14) ?? .monospacedSystemFont(ofSize: 14, weight: .regular)
                button.addTarget(self, action: handler, for: button === voice ? .touchDown : .touchUpInside)
                row.addArrangedSubview(button)
            }
            voice.addTarget(self, action: #selector(endVoice), for: [.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel])
            return row
        }
    }

    #if DEBUG
    @MainActor
    final class PreviewTextView: UITextView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil && IOSPreviewScenario.current == .composerKeyboard {
                Task { @MainActor in
                    if becomeFirstResponder() { IOSPreview.focusedEditor = self }
                }
            }
        }
    }
    #endif

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func dismantleUIView(_ editor: UITextView, coordinator: Coordinator) {
        coordinator.parent.selection.range = nil
        coordinator.shimmer.clear()
        editor.delegate = nil
        coordinator.parent.draft.compositionChanged(coordinator.composition, active: false)
    }

    func makeUIView(context: Context) -> UITextView {
        #if DEBUG
        let editor = PreviewTextView(usingTextLayoutManager: false)
        #else
        let editor = UITextView(usingTextLayoutManager: false)
        #endif
        editor.delegate = context.coordinator
        context.coordinator.editor = editor
        editor.inputAccessoryView = context.coordinator.accessory()
        editor.backgroundColor = UIColor(VaporTheme.fieldBg)
        editor.textColor = UIColor(VaporTheme.ink)
        editor.tintColor = UIColor(VaporTheme.accent)
        editor.font = UIFont(name: VaporFontRegistry.regularPostScriptName, size: 14) ?? .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.accessibilityIdentifier = "vapor.compose.prompt"
        editor.accessibilityLabel = "Prompt"
        return editor
    }

    func updateUIView(_ editor: UITextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.dispatch.isEnabled = canDispatch
        context.coordinator.voice.isEnabled = voiceAvailable
        context.coordinator.updateText(in: editor)
        context.coordinator.shimmer.update(draft.transcriptChange, in: editor)
    }
}
