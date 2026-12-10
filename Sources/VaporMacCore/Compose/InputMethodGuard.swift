// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// While an input method is composing (the text view has marked text), the keys and the text
// belong to it: a Return chooses a candidate, a Tab moves between candidates. The composer's
// own handling waits until the composition is committed or cancelled: what a key would do is
// left to the input method, and every other change to the text, its styling, or its saved copy
// waits until the composition ends.

/// What the composer does on its own, apart from inserting what the person types.
public enum ComposerAction: String, Sendable, CaseIterable {
    case send
    case continueList
    case indentList
    case outdentList
    case chooseMenuItem
    /// Wrapping the selection in `**`, `_`, or backticks.
    case wrapSelection
    case insertChip
    /// Setting style attributes on edited lines.
    case restyle
    /// Recounting words.
    case countWords
    /// Applying a document's follow-up replacement to the editor's text.
    case applyFollowUp
    /// Saving or pushing the body.
    case saveBody
    /// Inserting dictated text at the caret.
    case insertDictation
    /// Applying a change that arrived from another device.
    case applyRemoteChange
    /// Trim, quote, bullets, and other transforms of the text.
    case transformText
    /// Backspace right after a list marker, removing the marker.
    case deleteMarker
}

public enum InputMethodDecision: String, Sendable {
    /// Do it now.
    case run
    /// Do nothing: the key belongs to the input method.
    case leaveToInputMethod
    /// Do it once the composition is committed or cancelled.
    case afterComposition
}

public enum InputMethodGuard {
    public static func decide(_ action: ComposerAction, hasMarkedText: Bool) -> InputMethodDecision {
        guard hasMarkedText else { return .run }
        switch action {
        case .send, .continueList, .indentList, .outdentList, .chooseMenuItem, .wrapSelection, .deleteMarker:
            return .leaveToInputMethod
        case .insertChip, .restyle, .countWords, .applyFollowUp, .saveBody, .insertDictation, .applyRemoteChange,
             .transformText:
            return .afterComposition
        }
    }
}
