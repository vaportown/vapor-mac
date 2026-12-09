import Foundation

// Where spoken text goes in the composer's text and how it gets there. Offsets count UTF-16
// code units, as `NSTextView` ranges do, so the app passes its ranges through unchanged.

/// A range of UTF-16 code units in the composer's text.
public struct SpeechTextRange: Sendable, Equatable {
    public var location: Int
    public var length: Int

    public init(location: Int, length: Int = 0) {
        self.location = max(0, location)
        self.length = max(0, length)
    }

    public var end: Int { location + length }
}

/// Where the next spoken text goes: the caret, or the selection it replaces, when listening
/// started. It moves with edits made elsewhere in the text until the text is inserted.
public struct SpeechAnchor: Sendable, Equatable {
    public private(set) var range: SpeechTextRange

    public init(selection: SpeechTextRange) {
        range = selection
    }

    /// Follows an edit that replaced `edited` with `replacementLength` code units.
    ///
    /// An edit wholly before the anchor shifts it. Text typed at the anchor's own caret lands
    /// after the spoken text, because typing pauses listening first. An edit that overlaps
    /// the selection removes what the spoken text would have replaced, so the anchor becomes a
    /// caret where the edit started.
    public mutating func follow(edit edited: SpeechTextRange, replacementLength: Int) {
        let delta = replacementLength - edited.length
        if edited.length == 0, edited.location == range.location {
            return
        }
        if edited.end <= range.location {
            range = SpeechTextRange(location: range.location + delta, length: range.length)
            return
        }
        if edited.location >= range.end {
            return
        }
        range = SpeechTextRange(location: min(range.location, edited.location), length: 0)
    }

    /// The whole text was replaced from outside the editor: the anchor goes to the end.
    public mutating func textReplaced(newLength: Int) {
        range = SpeechTextRange(location: newLength, length: 0)
    }
}

/// One replacement in the text: the whole of an insertion, so it undoes as one step.
public struct SpeechEdit: Sendable, Equatable {
    public var range: SpeechTextRange
    public var replacement: String

    public init(range: SpeechTextRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }

    public func apply(to text: String) -> String {
        let units = Array(text.utf16)
        let start = min(range.location, units.count)
        let end = min(range.end, units.count)
        let result = Array(units[..<start]) + Array(replacement.utf16) + Array(units[end...])
        return String(decoding: result, as: UTF16.self)
    }

    /// The edit that undoes this one on the text it was applied to.
    public func inverse(in original: String) -> SpeechEdit {
        let units = Array(original.utf16)
        let start = min(range.location, units.count)
        let end = min(range.end, units.count)
        let removed = String(decoding: units[start..<end], as: UTF16.self)
        return SpeechEdit(
            range: SpeechTextRange(location: start, length: replacement.utf16.count),
            replacement: removed
        )
    }
}

/// What to do with a transcript at a pause.
public enum SpeechInsertionPlan: Sendable, Equatable {
    /// Nothing was said.
    case nothing
    /// An input method is composing text. Insert when it commits, so the composition is not
    /// cut in two or committed under the person.
    case waitForComposition
    /// Apply the edit as one undo step, then put the caret at `caret`.
    case replace(SpeechEdit, caret: Int)
}

public enum SpeechInsertion {
    /// Plans the insertion of `transcript` at `anchor`.
    ///
    /// - Parameters:
    ///   - text: the composer's text as it is now.
    ///   - selection: the person's selection now, to keep when `movesCaret` is false.
    ///   - markedRange: the input method's composing range, if any.
    ///   - movesCaret: true when the caret goes after the inserted text. A pause by typing
    ///     leaves the caret where the keystroke put it.
    public static func plan(
        text: String,
        anchor: SpeechAnchor,
        transcript: String,
        selection: SpeechTextRange,
        markedRange: SpeechTextRange?,
        movesCaret: Bool
    ) -> SpeechInsertionPlan {
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return .nothing }
        if let markedRange, markedRange.length > 0 { return .waitForComposition }

        let units = Array(text.utf16)
        let start = min(anchor.range.location, units.count)
        let end = min(anchor.range.end, units.count)
        let before = start > 0 ? units[start - 1] : nil
        let after = end < units.count ? units[end] : nil

        var replacement = words
        if let before, !isSpace(before), !startsWithClosingPunctuation(words) {
            replacement = " " + replacement
        }
        if let after, !isSpace(after), !isClosingPunctuation(after) {
            replacement += " "
        }
        let edit = SpeechEdit(range: SpeechTextRange(location: start, length: end - start), replacement: replacement)
        let insertedEnd = start + replacement.utf16.count
        let caret: Int
        if movesCaret {
            caret = insertedEnd
        } else if selection.location >= end {
            caret = selection.location + replacement.utf16.count - (end - start)
        } else if selection.location <= start {
            caret = selection.location
        } else {
            caret = insertedEnd
        }
        return .replace(edit, caret: caret)
    }

    /// When the composer that started the recording is gone, the text goes at the end, as
    /// one space-separated addition.
    public static func appended(_ transcript: String, to text: String) -> String {
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return text }
        let kept = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? words : "\(kept) \(words)"
    }

    private static func isSpace(_ unit: UTF16.CodeUnit) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static let closing: Set<UTF16.CodeUnit> = Set(".,;:!?)]}".utf16)

    private static func isClosingPunctuation(_ unit: UTF16.CodeUnit) -> Bool {
        closing.contains(unit)
    }

    private static func startsWithClosingPunctuation(_ text: String) -> Bool {
        guard let first = text.utf16.first else { return false }
        return isClosingPunctuation(first)
    }
}
