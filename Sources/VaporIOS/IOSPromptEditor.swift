// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

/// Gives the software keyboard the same draft and dispatch actions as the composer.
struct IOSPromptEditor: UIViewRepresentable {
    @Binding var text: String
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
        var initialTextInstalled = false
        let dispatch = UIButton(type: .system)
        let voice = UIButton(type: .system)

        init(_ parent: IOSPromptEditor) { self.parent = parent }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if textView.textStorage.length > 0, range == NSRange(location: 0, length: textView.textStorage.length),
               text != textView.text { parent.beforeReplacingDraft() }
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            promptUndo.separateTyping()
            parent.text = textView.text
        }
        @objc func undoEdit() { editor?.undoManager?.undo() }
        @objc func redoEdit() { editor?.undoManager?.redo() }
        func updateText(in editor: UITextView) {
            guard editor.markedTextRange == nil else { return }
            defer { initialTextInstalled = true }
            guard editor.text != parent.text else { return }
            let before = PromptEditorUndo.Snapshot(editor.text, selection: editor.selectedRange)
            editor.textStorage.replaceCharacters(in: NSRange(location: 0, length: editor.textStorage.length), with: parent.text)
            editor.selectedRange = before.selection(afterApplying: parent.text)
            guard initialTextInstalled else { return }
            promptUndo.record(before, dictation: parent.dictation, manager: editor.undoManager) { [weak self, weak editor] saved in
                guard let self, let editor else { return nil }
                let inverse = PromptEditorUndo.Snapshot(editor.text, selection: editor.selectedRange)
                editor.textStorage.replaceCharacters(in: NSRange(location: 0, length: editor.textStorage.length), with: saved.text)
                editor.selectedRange = saved.selection
                self.parent.text = saved.text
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

    func makeUIView(context: Context) -> UITextView {
        #if DEBUG
        let editor = PreviewTextView()
        #else
        let editor = UITextView()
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
    }
}
