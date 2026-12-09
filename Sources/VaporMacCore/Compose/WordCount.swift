// The word count of a writing's body, by one rule on every surface:
//
// - Words are word segments (Unicode Standard Annex #29) that hold a letter or a digit.
// - Chips, link destinations, and fence lines are not counted; a link's text is.
// - Each Han, Hiragana, Katakana, or Hangul character counts as one word.
//
// The segmentation follows the annex's rules for letters, digits, marks, joiners, and the
// characters allowed between letters (`can't`, `e.g`) or between digits (`3.14`, `1,000`).
// Scripts written without spaces outside those four (Thai, Lao, Khmer, Burmese) need a
// dictionary to split; without one a run of their letters is one segment, as in the annex.

public enum WordCount {
    /// The number of words in `body`, a writing's Markdown or the editor's text with chips as
    /// object replacement characters.
    public static func count(_ body: String) -> Int {
        var total = 0
        var state = MarkdownLineState.start
        for line in ComposeUnits.lines(Array(body.utf16)) {
            let units = Array(line)[...]
            let (style, next) = MarkdownLineStyler.style(units, state: state)
            state = next
            if style.block == .fenceOpen || style.block == .fenceClose { continue }
            var removed: [Range<Int>] = []
            for span in style.spans where span.kind == .chip || span.kind == .linkDestination {
                removed.append(span.range)
            }
            total += count(units, skipping: removed.sorted { $0.lowerBound < $1.lowerBound })
        }
        return total
    }

    private enum Class: Equatable {
        case letter, digit, joiner, ideograph
        /// Allowed between two letters.
        case midLetter
        /// Allowed between two digits.
        case midNumber
        /// Allowed between two letters or two digits.
        case midBoth
        /// Combining marks, format characters, and joiners: part of the character before.
        case extend
        case other
    }

    private static func classify(_ scalar: Unicode.Scalar) -> Class {
        let value = scalar.value
        if isIdeograph(value) { return .ideograph }
        switch value {
        case 0x3A, 0xB7, 0x387, 0x55F, 0x5F4, 0x2027, 0xFE13, 0xFE55, 0xFF1A: return .midLetter
        case 0x2C, 0x3B, 0x37E, 0x589, 0x60C, 0x60D, 0x66C, 0x7F8, 0x2044, 0xFE10, 0xFE14, 0xFE50, 0xFE54,
             0xFF0C, 0xFF1B: return .midNumber
        case 0x27, 0x2E, 0x2018, 0x2019, 0x2024, 0xFE52, 0xFF07, 0xFF0E: return .midBoth
        case 0x200D, 0x200C: return .extend
        default: break
        }
        let properties = scalar.properties
        switch properties.generalCategory {
        case .decimalNumber: return .digit
        case .nonspacingMark, .spacingMark, .enclosingMark, .format: return .extend
        case .connectorPunctuation: return .joiner
        default: break
        }
        return properties.isAlphabetic ? .letter : .other
    }

    /// Han, Hiragana, Katakana, and Hangul, by block.
    private static func isIdeograph(_ value: UInt32) -> Bool {
        switch value {
        case 0x1100...0x11FF, 0x2E80...0x2FDF, 0x3005...0x3007, 0x3021...0x3029, 0x3031...0x3035,
             0x3038...0x303C, 0x3041...0x309F, 0x30A0...0x30FF, 0x3130...0x318F, 0x31A0...0x31BF,
             0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA960...0xA97F, 0xAC00...0xD7FF,
             0xF900...0xFAFF, 0xFF66...0xFF9F, 0xFFA0...0xFFDC, 0x1B000...0x1B16F, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    /// Words in `units`, treating each range in `skipping` as a break.
    private static func count(_ units: ArraySlice<UInt16>, skipping: [Range<Int>]) -> Int {
        var scalars: [(Class, Int)] = []
        var index = units.startIndex
        var skip = 0
        while index < units.endIndex {
            while skip < skipping.count, skipping[skip].upperBound <= index { skip += 1 }
            if skip < skipping.count, skipping[skip].contains(index) {
                scalars.append((.other, index))
                index = skipping[skip].upperBound
                continue
            }
            if let scalar = ComposeUnits.scalar(units, at: index) {
                scalars.append((classify(scalar), index))
                index += scalar.value > 0xFFFF ? 2 : 1
            } else {
                scalars.append((.other, index))
                index += 1
            }
        }
        var words = 0
        // The class of the last letter, digit, or joiner of the open segment, and whether it holds a letter or digit.
        var last: Class?
        var counted = false
        var position = 0
        func next(after start: Int) -> Class? {
            var probe = start + 1
            while probe < scalars.count, scalars[probe].0 == .extend { probe += 1 }
            return probe < scalars.count ? scalars[probe].0 : nil
        }
        while position < scalars.count {
            let current = scalars[position].0
            switch current {
            case .extend:
                break
            case .ideograph:
                words += 1
                last = nil
                counted = false
            case .letter, .digit:
                if last == nil { counted = false }
                if !counted { words += 1; counted = true }
                last = current
            case .joiner:
                last = .joiner
            case .midLetter, .midNumber, .midBoth:
                let following = next(after: position)
                let joinsLetters = current != .midNumber && last == .letter && following == .letter
                let joinsDigits = current != .midLetter && last == .digit && following == .digit
                if !(joinsLetters || joinsDigits) {
                    last = nil
                    counted = false
                }
            case .other:
                last = nil
                counted = false
            }
            position += 1
        }
        return words
    }
}
