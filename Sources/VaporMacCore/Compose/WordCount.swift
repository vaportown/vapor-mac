import Foundation

// The word count of a writing's body, by one rule on every surface. Other implementations
// match the shared fixture (`word-count.json`), not a segmentation library's defaults.
//
// - The text is normalised to its composed form (NFC) first.
// - A word is a run of letters, marks, and digits, joined by an apostrophe or a hyphen between
//   two of them. A zero-width space separates words; zero-width joiners stay inside a word.
// - Each Han ideograph and each Hiragana or Katakana letter counts as one word. Korean is
//   counted by its spaces, like other scripts.
// - Thai, Lao, Khmer, and Burmese are written without spaces: each unbroken run counts as one
//   word. This is an approximation chosen so that every implementation agrees without a
//   dictionary.
// - Chips, link destinations, fence lines, list markers and numbers, and a checkbox are not
//   counted: they are markup.

public enum WordCount {
    /// The number of words in `body`, a writing's Markdown or the editor's text with chips as
    /// object replacement characters.
    public static func count(_ body: String) -> Int {
        var total = 0
        var state = MarkdownLineState.start
        let units = Array(body.utf16)
        for line in ComposeUnits.lines(units) {
            let text = units[line.content]
            let (style, next) = MarkdownLineStyler.style(text, state: state)
            state = next
            if style.block == .fenceOpen || style.block == .fenceClose { continue }
            var kept: [UInt16] = []
            var copied = 0
            let removed = style.spans.filter {
                [.chip, .linkDestination, .listMarker, .checkbox].contains($0.kind)
            }.map(\.range).sorted { $0.lowerBound < $1.lowerBound }
            let lineUnits = Array(text)
            for range in removed where range.lowerBound >= copied {
                kept += lineUnits[copied..<range.lowerBound]
                kept.append(ComposeUnits.space)
                copied = range.upperBound
            }
            kept += lineUnits[copied...]
            let normalised = String(decoding: kept, as: UTF16.self).precomposedStringWithCanonicalMapping
            total += count(scalars: normalised.unicodeScalars)
        }
        return total
    }

    private enum Class: Equatable {
        /// A letter, mark, or digit of a word.
        case word
        /// Han, Hiragana, or Katakana: one word each.
        case ideograph
        /// A mark, a zero-width joiner, or a variation selector: continues a word, starts none.
        case extend
        /// An apostrophe or hyphen: joins two word characters.
        case joiner
        case other
    }

    private static func classify(_ scalar: Unicode.Scalar) -> Class {
        let value = scalar.value
        switch value {
        case 0x27, 0x2019, 0x2D, 0x2010, 0x2011: return .joiner
        case 0x200C, 0x200D, 0xFE00...0xFE0F, 0xE0100...0xE01EF: return .extend
        case 0x200B: return .other
        case 0x3099, 0x309A, 0xFF9E, 0xFF9F: return .extend
        case 0x30FB, 0x309B, 0x309C, 0x30A0, 0xFF65: return .other
        default: break
        }
        if isIdeograph(value) {
            return scalar.properties.isAlphabetic || scalar.properties.generalCategory == .modifierLetter ? .ideograph : .other
        }
        switch scalar.properties.generalCategory {
        case .decimalNumber: return .word
        case .nonspacingMark, .spacingMark, .enclosingMark: return .extend
        default: break
        }
        return scalar.properties.isAlphabetic ? .word : .other
    }

    /// Han, Hiragana, and Katakana, by block.
    private static func isIdeograph(_ value: UInt32) -> Bool {
        switch value {
        case 0x2E80...0x2FDF, 0x3005...0x3007, 0x3021...0x3029, 0x3031...0x3035, 0x3038...0x303C,
             0x3041...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xF900...0xFAFF, 0xFF66...0xFF9D, 0x1B000...0x1B16F, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    private static func count(scalars: String.UnicodeScalarView) -> Int {
        let classes = scalars.map(classify)
        var words = 0
        var inWord = false
        var index = 0
        while index < classes.count {
            switch classes[index] {
            case .word:
                if !inWord { words += 1; inWord = true }
            case .ideograph:
                // Marks after an ideograph (a voicing mark) belong to it.
                words += 1
                inWord = false
                while index + 1 < classes.count, classes[index + 1] == .extend { index += 1 }
            case .extend:
                break
            case .joiner:
                var next = index + 1
                while next < classes.count, classes[next] == .extend { next += 1 }
                let joins = inWord && next < classes.count && classes[next] == .word
                if !joins { inWord = false }
            case .other:
                inWord = false
            }
            index += 1
        }
        return words
    }
}
