// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// Where spoken text goes in the composer's text and how it joins the text around it.
// Offsets count UTF-16 code units, as `NSTextView` ranges do, so the app passes its ranges
// through unchanged.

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

/// One replacement in the text: the whole of an insertion, applied as one undo step.
public struct SpeechEdit: Sendable, Equatable {
    public var range: SpeechTextRange
    public var replacement: String

    public init(range: SpeechTextRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }

    /// The text after the edit, as `NSTextView.insertText(_:replacementRange:)` leaves it.
    public func apply(to text: String) -> String {
        let units = Array(text.utf16)
        let start = min(range.location, units.count)
        let end = min(range.end, units.count)
        let result = Array(units[..<start]) + Array(replacement.utf16) + Array(units[end...])
        return String(decoding: result, as: UTF16.self)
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
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .nothing }
        if let markedRange, markedRange.length > 0 { return .waitForComposition }

        let units = Array(text.utf16)
        let start = min(anchor.range.location, units.count)
        let end = min(anchor.range.end, units.count)
        let before = String(decoding: units[..<start], as: UTF16.self)
        let after = String(decoding: units[end...], as: UTF16.self)
        let replacement = join(before: before, transcript: transcript, after: after)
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

    /// The transcript as it should read between `before` and `after`.
    ///
    /// - Exactly one space separates it from a neighbouring word, none sits before closing
    ///   punctuation or after an opening bracket, and none is put between characters of
    ///   scripts written without spaces (Chinese, Japanese, Thai, and the like).
    /// - A capital starts it only at a sentence start. Mid-sentence, the recogniser's
    ///   capital on an ordinary word is lowered, and a full stop it added is dropped when
    ///   the sentence continues after the insertion.
    public static func join(before: String, transcript: String, after: String) -> String {
        var words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return "" }
        let previous = before.unicodeScalars.last
        let next = after.unicodeScalars.first

        // A capital is added at a sentence start, never removed: the recogniser's capitals
        // mark names ("Python") as often as sentence starts.
        if startsSentence(before) {
            words = capitalizingFirst(words)
        }
        // The sentence goes on after the insertion when the next word on the same line
        // starts with a small letter.
        let following = after.unicodeScalars.prefix { $0 == " " || $0 == "\t" || !isSpace($0) }
        if let nextWord = following.first(where: { !isSpace($0) }),
           CharacterSet.lowercaseLetters.contains(nextWord),
           words.hasSuffix("."), !words.hasSuffix(".."), !endsWithAbbreviation(words)
        {
            words.removeLast()
        }

        var result = words
        if let previous, let first = words.unicodeScalars.first,
           !isSpace(previous), !isOpening(previous), !isClosing(first),
           !(isSpaceless(previous) || isSpaceless(first))
        {
            result = " " + result
        }
        if let next, let last = words.unicodeScalars.last,
           !isSpace(next), !isClosing(next), !isOpening(last),
           !(isSpaceless(last) || isSpaceless(next))
        {
            result += " "
        }
        return result
    }

    /// Joins two transcripts that wait for the same composer, so neither is lost.
    public static func merged(_ first: String, _ second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        guard let last = a.unicodeScalars.last, let first = b.unicodeScalars.first else { return a + b }
        return isSpaceless(last) || isSpaceless(first) || isClosing(first) ? a + b : a + " " + b
    }

    /// When the composer that started the recording is gone, the text goes at the end, as
    /// one space-separated addition.
    public static func appended(_ transcript: String, to text: String) -> String {
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return text }
        guard let left = text.unicodeScalars.last, let right = words.unicodeScalars.first else { return text + words }
        let needsSpace = !isSpace(left) && !isOpening(left) && !isClosing(right) && !isSpaceless(left) && !isSpaceless(right)
        return text + (needsSpace ? " " : "") + words
    }

    // MARK: Characters

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static let closingScalars = Set(".,;:!?)]}”’»、。，．！？：；）」』】〕〉》".unicodeScalars)
    private static let openingScalars = Set("([{“‘«「『【〔〈《".unicodeScalars)

    private static func isClosing(_ scalar: Unicode.Scalar) -> Bool {
        closingScalars.contains(scalar)
    }

    private static func isOpening(_ scalar: Unicode.Scalar) -> Bool {
        openingScalars.contains(scalar)
    }

    /// Scripts written without spaces between words.
    static func isSpaceless(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF,     // Thai, Lao
             0x1000...0x109F,     // Myanmar
             0x1780...0x17FF,     // Khmer
             0x2E80...0x2FDF,     // CJK radicals
             0x3000...0x303F,     // CJK symbols and punctuation
             0x3040...0x30FF,     // Hiragana, Katakana
             0x31F0...0x31FF,     // Katakana extensions
             0x3400...0x4DBF,     // CJK extension A
             0x4E00...0x9FFF,     // CJK unified ideographs
             0xF900...0xFAFF,     // CJK compatibility ideographs
             0xFF00...0xFFEF,     // Halfwidth and fullwidth forms
             0x20000...0x3FFFF:   // CJK extensions B and later
            return true
        default:
            return false
        }
    }

    /// The insertion point starts a sentence: nothing before it, a line break, or a
    /// sentence-ending mark followed by a space.
    private static func startsSentence(_ before: String) -> Bool {
        let scalars = Array(before.unicodeScalars)
        guard let last = scalars.last else { return true }
        if CharacterSet.newlines.contains(last) { return true }
        var index = scalars.count - 1
        while index >= 0, scalars[index] == " " || scalars[index] == "\t" { index -= 1 }
        guard index >= 0 else { return true }
        if CharacterSet.newlines.contains(scalars[index]) { return true }
        guard ".!?".unicodeScalars.contains(scalars[index]) else { return false }
        // "e.g.", "etc." and initials end with a full stop but not a sentence.
        return scalars[index] != "." || !endsWithAbbreviation(String(String.UnicodeScalarView(scalars[...index])))
    }

    private static let abbreviations: Set<String> = [
        "e.g.", "i.e.", "etc.", "vs.", "cf.", "approx.", "incl.", "mr.", "mrs.", "ms.", "dr.", "st.", "no.",
    ]

    /// The text ends with a known abbreviation or with initials such as "J." or "U.S.".
    static func endsWithAbbreviation(_ text: String) -> Bool {
        let token = String(text.split(whereSeparator: { $0.isWhitespace }).last ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "([{\"'“‘"))
        guard token.hasSuffix(".") else { return false }
        if abbreviations.contains(token.lowercased()) { return true }
        // Initials: one letter and a full stop, once or more.
        let parts = token.dropLast().split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { $0.count == 1 && $0.first?.isLetter == true }
    }

    private static func capitalizingFirst(_ words: String) -> String {
        guard let first = words.first else { return words }
        return first.uppercased() + words.dropFirst()
    }
}

/// The recognizer emits cumulative confirmed segments. Each delivery adds only the
/// previously unseen text to the draft as it is at delivery, including any edits.
public struct ConfirmedSpeechDraft: Sendable {
    public let id: UUID
    private var committed = ""
    public init(id: UUID = UUID()) { self.id = id }

    public mutating func receiving(_ cumulative: String, in draft: String) -> String {
        SpeechInsertion.appended(takeNewWords(from: cumulative), to: draft)
    }

    public mutating func takeNewWords(from cumulative: String) -> String {
        guard !cumulative.isEmpty, cumulative != committed, cumulative.hasPrefix(committed) else { return "" }
        let extra = String(cumulative.dropFirst(committed.count))
        committed = cumulative
        return extra
    }
}
