// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit

/// Keep prompt text out of prediction and replacement services. Both input
/// clients edit locally even when the app has no Edit menu to route a shortcut.
extension NSTextView {
    func configurePromptEditing() {
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        smartInsertDeleteEnabled = false
        displaysLinkToolTips = false
        usesFindBar = false
        isIncrementalSearchingEnabled = false
        usesFontPanel = false
        usesRuler = false
        usesInspectorBar = false
        allowsDocumentBackgroundColorChange = false
        inlinePredictionType = .no
        if #available(macOS 15.0, *) {
            writingToolsBehavior = .none
        }
    }

    func handlePromptShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !hasMarkedText() else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard flags == [.command] || flags == [.command, .shift] else { return false }
        // `characters` follows layouts that switch to Latin letters while ⌘ is held.
        let typed = event.characters.flatMap { $0.isEmpty ? nil : $0 } ?? event.charactersIgnoringModifiers
        switch (typed?.lowercased(), flags.contains(.shift)) {
        case ("v", false):
            paste(nil)
        case ("c", false):
            copy(nil)
        case ("x", false):
            if isEditable { cut(nil) }
        case ("a", false):
            selectAll(nil)
        case ("z", false):
            if isEditable { undoManager?.undo() }
        case ("z", true):
            if isEditable { undoManager?.redo() }
        default:
            return false
        }
        return true
    }

    func insertPromptText(_ text: String) {
        guard isEditable, !hasMarkedText(), !text.isEmpty else { return }
        // The text input entry point keeps undo, the delegate and caret scrolling in step.
        insertText(Self.promptLineEndings(text), replacementRange: selectedRange())
    }

    nonisolated static func promptLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
}
