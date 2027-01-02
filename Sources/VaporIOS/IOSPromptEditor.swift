// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

/// An edit can clear a warning synchronously, before SwiftUI replaces
/// the header and keyboard. Keep each button tied to what it offered.
@MainActor
struct IOSPromptOffer {
    struct Key: Hashable {
        let draft: ObjectIdentifier
        let revision: UInt64
        let unconfirmed: Bool
        let sharing: Bool
        let target: CompanionSendTarget
        let action: String
        let enabled: Bool
    }

    let label: VaporActionLabel
    let key: Key
    let destinationLabel: String
    private let owner: CurrentPromptDraft

    init(draft: CurrentPromptDraft, sharing: Bool, target: CompanionSendTarget,
         destinationLabel: String, sending: Bool = false, disabledReason: String?) {
        owner = draft
        self.destinationLabel = destinationLabel
        let action = VaporActionLabel.promptAction(unconfirmed: draft.launchUnconfirmed && !sending,
                                                   sharing: sharing, disabledReason: disabledReason)
        label = action
        key = Key(draft: ObjectIdentifier(draft), revision: draft.revision, unconfirmed: draft.launchUnconfirmed,
                  sharing: sharing, target: target, action: action.name, enabled: action.isEnabled)
    }

    func accepts(_ draft: CurrentPromptDraft) -> Bool {
        label.isEnabled && owner === draft && key.revision == draft.revision
            && key.unconfirmed == draft.launchUnconfirmed
    }

    func accepts(_ draft: CurrentPromptDraft, sharing: Bool, target: CompanionSendTarget) -> Bool {
        accepts(draft) && key.sharing == sharing && key.target == target
    }
}

/// Gives the software keyboard the same draft and dispatch actions as the composer.
struct IOSPromptEditor: UIViewRepresentable {
    @MainActor final class Selection { var range: NSRange? }
    let selection: Selection
    let font: UIFont
    let draft: CurrentPromptDraft
    @Binding var requestFocus: Bool
    let dismissOverlay: () -> Bool
    let didLeaveEditor: () -> Void
    private var text: String { draft.body.text }
    var beforeReplacingDraft: () -> Void = {}
    let offer: IOSPromptOffer
    private var sendAction: VaporActionLabel { offer.label }
    let voiceAvailable: Bool
    let onVoice: (Bool) -> Void
    let onDispatch: (IOSPromptOffer) -> Void

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: IOSPromptEditor
        weak var editor: UITextView?
        let promptUndo = PromptEditorUndo()
        let shimmer = TranscriptShimmer()
        let composition = UUID()
        var pendingEdit: NSRange?
        private var isInstalling = false
        let dispatch = UIButton(type: .system)
        let voice = UIButton(type: .system)
        private var displayedKey: IOSPromptOffer.Key?
        private(set) var sendCommandID = UUID().uuidString
        private var heldVoice: ((Bool) -> Void)?

        init(_ parent: IOSPromptEditor) { self.parent = parent }

        func textViewDidBeginEditing(_ textView: UITextView) {
            observeHistory(in: textView)
            #if DEBUG && targetEnvironment(simulator)
            promptBurst(in: textView)
            #endif
        }

        #if DEBUG && targetEnvironment(simulator)
        private static var promptBurstStarted = false

        // Exercise the real editor in one main-actor turn, independent of how
        // quickly XCTest can deliver keyboard events. Never refill a lost draft.
        private func promptBurst(in textView: UITextView) {
            guard let text = IOSPreviewScenario.promptBurst, !Self.promptBurstStarted else { return }
            Self.promptBurstStarted = true
            Task { @MainActor [weak self, weak textView] in
                guard let self, let textView, editor === textView, textView.isFirstResponder,
                      textView.text.isEmpty, parent.text.isEmpty else { return }
                var prefix = ""
                for key in text {
                    prefix.append(key)
                    textView.insertText(String(key))
                    guard textView.text == prefix, parent.text == prefix else { return }
                }
            }
        }
        #endif

        private func observeHistory(in editor: UITextView) {
            promptUndo.observeSystemManager(editor.undoManager) { [weak self, weak editor] displayed in
                // Leave in-progress keyboard edits and marked text to UIKit.
                guard let self, let editor, !self.isInstalling,
                      SessionIdentity.same(editor.text, displayed) else { return }
                self.updateText(in: editor)
            }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if isInstalling { return true }
            pendingEdit = range
            if textView.textStorage.length > 0, range == NSRange(location: 0, length: textView.textStorage.length),
               !SessionIdentity.same(text, textView.text) { parent.beforeReplacingDraft() }
            if textView.markedTextRange == nil,
               let edit = promptUndo.pendingEdit(textView.text, replacing: range, with: text, in: parent.draft,
                                                 manager: textView.undoManager) {
                pendingEdit = nil
                shimmer.clear()
                install(parent.text, in: textView)
                textView.selectedRange = edit.caret
                registerUndo(edit.before, dictation: nil, in: textView)
                return false
            }
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            if isInstalling { return }
            shimmer.clear()
            promptUndo.nativeEdit(textView.text, replacing: pendingEdit, in: parent.draft, manager: textView.undoManager)
            if textView.markedTextRange == nil, !SessionIdentity.same(textView.text, parent.text) {
                let before = PromptEditorUndo.Snapshot(textView.text, selection: textView.selectedRange)
                _ = promptUndo.prepare(before, draft: parent.draft, manager: textView.undoManager)
                install(parent.text, in: textView)
                textView.selectedRange = before.selection(afterApplying: parent.text)
            }
            pendingEdit = nil
            parent.draft.compositionChanged(composition, active: textView.markedTextRange != nil)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            parent.selection.range = textView.selectedRange
            if textView.markedTextRange != nil { parent.draft.compositionChanged(composition, active: true) }
            else if parent.draft.hasMarkedText, SessionIdentity.same(textView.text, parent.text) { parent.draft.compositionChanged(composition, active: false) }
        }

        @objc func undoEdit() { commandManager?.undo() }
        @objc func redoEdit() { commandManager?.redo() }

        private var commandManager: UndoManager? {
            guard let editor = activeEditor,
                  let manager = editor.undoManager, !manager.isUndoing, !manager.isRedoing else { return nil }
            // Install any words that arrived before the next SwiftUI update.
            // UIKit's own manager holds the keyboard's native typing groups.
            updateText(in: editor)
            return manager
        }

        func updateText(in editor: UITextView) {
            guard !isInstalling, editor.markedTextRange == nil else { return }
            observeHistory(in: editor)
            let before = PromptEditorUndo.Snapshot(editor.text, selection: editor.selectedRange)
            let changed = !SessionIdentity.same(before.text, parent.text)
            if changed, promptUndo.hasUncommittedChange(before.text, in: parent.draft) { return }
            let outgoing = promptUndo.prepare(before, draft: parent.draft, manager: editor.undoManager)
            guard changed else { return }
            pendingEdit = nil
            install(parent.text, in: editor)
            editor.selectedRange = (outgoing ?? before).selection(afterApplying: parent.text)
            // This update can observe the new text before SwiftUI rebuilds the parent.
            if let outgoing { registerUndo(outgoing, dictation: parent.draft.lastDictation, in: editor) }
        }

        /// A direct text storage write clears UIKit's earlier undo actions.
        /// Use the text input API and let the draft register this change once.
        private func install(_ text: String, in view: UITextView) {
            let edit = PromptTextEdit.characterEdit(from: view.text, to: text, replacing: nil)
            let manager = view.undoManager
            let suspend = manager?.isUndoRegistrationEnabled == true
            if suspend { manager?.disableUndoRegistration() }
            isInstalling = true
            defer {
                isInstalling = false
                if suspend, manager?.isUndoRegistrationEnabled == false { manager?.enableUndoRegistration() }
            }
            if let start = view.position(from: view.beginningOfDocument, offset: edit.old.location),
               let end = view.position(from: start, offset: edit.old.length),
               let range = view.textRange(from: start, to: end) {
                view.replace(range, withText: (text as NSString).substring(with: edit.new))
            } else if let document = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument) {
                view.replace(document, withText: text)
            }
        }

        private func registerUndo(_ outgoing: PromptEditorUndo.Snapshot, dictation: UUID?, in editor: UITextView) {
            promptUndo.record(outgoing, dictation: dictation, manager: editor.undoManager) { [weak self, weak editor] saved, expected in
                guard let self, let editor, editor.markedTextRange == nil else { return nil }
                let current = PromptEditorUndo.Snapshot(editor.text, selection: editor.selectedRange)
                guard let inverse = self.promptUndo.restore(saved, replacing: expected, editor: current, draft: self.parent.draft) else { return nil }
                self.install(saved.text, in: editor)
                editor.selectedRange = saved.selection
                return inverse
            }
        }
        // spec[impl ui.focus.prompt]
        func focusIfRequested() {
            guard parent.requestFocus else { return }
            Task { @MainActor [weak self] in
                guard let self, parent.requestFocus, let editor, editor.window != nil,
                      editor.delegate === self else { return }
                parent.requestFocus = false
                editor.becomeFirstResponder()
            }
        }

        @objc func pressEscape() {
            (editor as? PromptTextView)?.invokeCommand(input: UIKeyCommand.inputEscape, modifiers: [])
        }

        func dismissKeyboard() {
            guard !parent.dismissOverlay(), let editor, editor.isFirstResponder,
                  editor.resignFirstResponder() else { return }
            parent.didLeaveEditor()
        }
        @objc func up() { move(.up) }
        @objc func down() { move(.down) }
        // UIKit can keep the accessory alive during a focus handoff. It
        // must still own the visible, committed draft when a tap arrives.
        private var activeEditor: UITextView? {
            guard let editor, editor.isFirstResponder, editor.isEditable, editor.delegate === self,
                  !isInstalling, editor.markedTextRange == nil, !parent.draft.hasMarkedText else { return nil }
            return editor
        }
        @objc func send() {
            guard let activeEditor, parent.offer.accepts(parent.draft),
                  SessionIdentity.same(activeEditor.text, parent.text) else { return }
            parent.onDispatch(parent.offer)
        }
        @objc func beginVoice() {
            guard activeEditor != nil, parent.voiceAvailable, heldVoice == nil else { return }
            heldVoice = parent.onVoice
            heldVoice?(true)
        }

        @objc func endVoice() {
            let release = heldVoice
            heldVoice = nil
            release?(false)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if textView === editor { endVoice() }
        }

        private func move(_ direction: UITextLayoutDirection) {
            guard let editor = activeEditor, let selection = editor.selectedTextRange else { return }
            let edge = direction == .up ? selection.start : selection.end
            guard let point = editor.position(from: edge, in: direction, offset: 1) else { return }
            editor.selectedTextRange = editor.textRange(from: point, to: point)
            editor.scrollRangeToVisible(editor.selectedRange)
        }

        func syncDispatch() {
            let action = parent.sendAction
            let key = parent.offer.key
            // A model or destination change can leave the label saying Send.
            // Cancel the held tap. Refresh cached physical shortcuts on a change
            // of intent, while keeping them usable across ordinary keystrokes.
            if let previous = displayedKey, previous != key {
                if dispatch.isTracking { dispatch.cancelTracking(with: nil) }
                if previous.target != key.target || previous.draft != key.draft
                    || previous.action != key.action || previous.sharing != key.sharing
                    || previous.unconfirmed != key.unconfirmed {
                    sendCommandID = UUID().uuidString
                    UIMenuSystem.main.setNeedsRebuild()
                }
            }
            displayedKey = key
            if dispatch.title(for: .normal) != action.action.style.label {
                dispatch.setTitle(action.action.style.label, for: .normal)
            }
            dispatch.accessibilityLabel = action.name
            dispatch.accessibilityValue = parent.offer.destinationLabel
            dispatch.accessibilityHint = action.hint
            dispatch.toolTip = action.tooltip
            dispatch.isEnabled = action.isEnabled
        }

        func accessory() -> UIView {
            let row = UIStackView()
            row.frame = CGRect(x: 0, y: 0, width: 320, height: IOSMetric.touch)
            row.autoresizingMask = [.flexibleWidth]
            row.backgroundColor = UIColor(VaporTheme.panelBg)
            row.axis = .horizontal
            row.distribution = .fillEqually
            for (button, title, label, handler) in [
                (UIButton(type: .system), VaporShortcut.escape.symbols, "Hide keyboard", #selector(pressEscape)),
                (UIButton(type: .system), "Undo", "Undo edit", #selector(undoEdit)),
                (UIButton(type: .system), "Redo", "Redo edit", #selector(redoEdit)),
                (UIButton(type: .system), "↑", "Move up one line", #selector(up)),
                (UIButton(type: .system), "↓", "Move down one line", #selector(down)),
                (voice, "Voice", "Hold to dictate", #selector(beginVoice)),
                (dispatch, parent.sendAction.action.style.label, parent.sendAction.name, #selector(send)),
            ] {
                let symbol: String? = switch title {
                case VaporShortcut.escape.symbols: "keyboard.chevron.compact.down"
                case "Voice": "mic"
                case "Undo": "arrow.uturn.backward"
                case "Redo": "arrow.uturn.forward"
                case "↑": "arrow.up"
                case "↓": "arrow.down"
                default: nil
                }
                if let symbol, let icon = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18)) {
                    button.setImage(icon, for: .normal)
                } else {
                    button.setTitle(title, for: .normal)
                }
                button.accessibilityLabel = label
                button.toolTip = label
                button.tintColor = UIColor(VaporTheme.ink)
                button.titleLabel?.font = UIFont(name: VaporAppearanceModel.shared.interfaceFontName, size: IOSHomeStyle.label)
                    ?? .systemFont(ofSize: IOSHomeStyle.label, weight: .semibold)
                button.addTarget(self, action: handler, for: button === voice ? .touchDown : .touchUpInside)
                row.addArrangedSubview(button)
            }
            dispatch.accessibilityIdentifier = "ios.prompt.keyboardAction"
            dispatch.titleLabel?.adjustsFontSizeToFitWidth = true
            dispatch.titleLabel?.minimumScaleFactor = 0.82
            syncDispatch()
            voice.addTarget(self, action: #selector(endVoice), for: [.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel])
            return row
        }
    }

    @MainActor
    final class PromptTextView: UITextView {
        override var keyCommands: [UIKeyCommand]? {
            // UIKit can build the command list during the responder handoff.
            // Recheck focus and composition at dispatch, including for cached commands.
            guard isEditable, markedTextRange == nil, let coordinator = delegate as? Coordinator else { return super.keyCommands }
            let undo = UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(replayEdit(_:)))
            let redo = UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(replayEdit(_:)))
            undo.discoverabilityTitle = "Undo edit"
            redo.discoverabilityTitle = "Redo edit"
            undo.wantsPriorityOverSystemBehavior = true
            redo.wantsPriorityOverSystemBehavior = true
            let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(leavePrompt(_:)))
            escape.discoverabilityTitle = "Hide keyboard"
            escape.wantsPriorityOverSystemBehavior = true
            let select = UIKeyCommand(input: "a", modifierFlags: .command, action: #selector(selectPrompt(_:)))
            select.discoverabilityTitle = "Select all"
            select.wantsPriorityOverSystemBehavior = true
            let send = UIKeyCommand(title: coordinator.parent.sendAction.name, action: #selector(sendPrompt(_:)),
                                    input: "\r", modifierFlags: .command, propertyList: coordinator.sendCommandID,
                                    discoverabilityTitle: coordinator.parent.sendAction.name)
            return [escape, select, send, undo, redo] + (super.keyCommands ?? [])
        }

        private var canHandleCommand: Bool {
            isFirstResponder && isEditable && markedTextRange == nil && delegate is Coordinator
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            switch action {
            case #selector(sendPrompt(_:)):
                return canHandleCommand && (delegate as? Coordinator)?.parent.sendAction.isEnabled == true
            case #selector(leavePrompt(_:)), #selector(selectPrompt(_:)), #selector(replayEdit(_:)):
                return canHandleCommand
            default:
                return super.canPerformAction(action, withSender: sender)
            }
        }

        // Use the same responder commands for the accessory and physical key
        // presses UIKit delivers to the text view without matching a shortcut.
        @discardableResult
        func invokeCommand(input: String, modifiers: UIKeyModifierFlags) -> Bool {
            guard canHandleCommand,
                  let command = keyCommands?.first(where: { $0.input == input && $0.modifierFlags == modifiers }),
                  let action = command.action, canPerformAction(action, withSender: command) else { return false }
            return UIApplication.shared.sendAction(action, to: self, from: command, for: nil)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.count == 1, let key = presses.first?.key {
                let modifiers = key.modifierFlags.intersection([.command, .control, .alternate, .shift])
                if key.keyCode == .keyboardEscape, modifiers.isEmpty,
                   invokeCommand(input: UIKeyCommand.inputEscape, modifiers: []) { return }
                if key.charactersIgnoringModifiers.lowercased() == "a", modifiers == .command,
                   invokeCommand(input: "a", modifiers: .command) { return }
            }
            super.pressesBegan(presses, with: event)
        }

        @objc private func selectPrompt(_ command: UIKeyCommand) {
            guard canHandleCommand, isSelectable else { return }
            // Keep the next replacement on UIKit's native typing and undo path.
            selectedTextRange = textRange(from: beginningOfDocument, to: endOfDocument)
        }

        @objc private func leavePrompt(_ command: UIKeyCommand) {
            guard canHandleCommand else { return }
            (delegate as? Coordinator)?.dismissKeyboard()
        }

        override func accessibilityPerformEscape() -> Bool {
            invokeCommand(input: UIKeyCommand.inputEscape, modifiers: []) || super.accessibilityPerformEscape()
        }

        @objc private func sendPrompt(_ command: UIKeyCommand) {
            guard canHandleCommand else { return }
            guard let coordinator = delegate as? Coordinator,
                  command.propertyList as? String == coordinator.sendCommandID,
                  command.discoverabilityTitle == coordinator.parent.sendAction.name else { return }
            coordinator.send()
        }

        @objc private func replayEdit(_ command: UIKeyCommand) {
            guard canHandleCommand, let coordinator = delegate as? Coordinator else { return }
            if command.modifierFlags.contains(.shift) { coordinator.redoEdit() }
            else { coordinator.undoEdit() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            (delegate as? Coordinator)?.focusIfRequested()
            #if DEBUG
            if IOSPreviewScenario.current == .composerKeyboard {
                Task { @MainActor in
                    if becomeFirstResponder() { IOSPreview.focusedEditor = self }
                }
            }
            #endif
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func dismantleUIView(_ editor: UITextView, coordinator: Coordinator) {
        coordinator.endVoice()
        coordinator.parent.selection.range = nil
        coordinator.promptUndo.observeSystemManager(nil)
        coordinator.shimmer.clear()
        editor.delegate = nil
        coordinator.parent.draft.compositionChanged(coordinator.composition, active: false)
    }

    func makeUIView(context: Context) -> UITextView {
        let editor = PromptTextView(usingTextLayoutManager: false)
        editor.delegate = context.coordinator
        context.coordinator.editor = editor
        editor.inputAccessoryView = context.coordinator.accessory()
        editor.backgroundColor = UIColor(VaporTheme.fieldBg)
        editor.textColor = UIColor(VaporTheme.ink)
        editor.tintColor = UIColor(VaporTheme.accent)
        // Keep flags, snippets and quoted filenames literal. UIKit still
        // provides dictation, selection, paste, Undo and the return key.
        editor.smartDashesType = .no
        editor.smartQuotesType = .no
        editor.smartInsertDeleteType = .no
        editor.accessibilityIdentifier = "vapor.compose.prompt"
        editor.accessibilityLabel = "Prompt"
        return editor
    }

    func updateUIView(_ editor: UITextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.focusIfRequested()
        // UIKit and the surrounding SwiftUI editor use the same Dynamic Type
        // size. Avoid restyling an unfinished input-method composition.
        if editor.markedTextRange == nil, editor.font != font { editor.font = font }
        context.coordinator.syncDispatch()
        context.coordinator.voice.isEnabled = voiceAvailable
        context.coordinator.updateText(in: editor)
        context.coordinator.shimmer.update(draft.transcriptChange, in: editor)
    }
}
