// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Shared text helpers for the composer's pure core.
//
// Every offset here counts UTF-16 code units, as `NSTextView` ranges do, so the editor passes
// its ranges through unchanged. A line ends at a line feed, a carriage return, or a carriage
// return and line feed. The ending is kept byte for byte and is not part of the line's text,
// so styling, fences, and list keys read the same line whatever the ending.

/// A range of UTF-16 code units in a text.
public struct ComposeTextRange: Sendable, Equatable, Hashable, Codable {
    public var location: Int
    public var length: Int

    public init(location: Int, length: Int = 0) {
        self.location = max(0, location)
        self.length = max(0, length)
    }

    public var end: Int { location + length }
}

/// One replacement of a range of UTF-16 code units by a string.
public struct ComposeReplacement: Sendable, Equatable, Hashable {
    public var range: ComposeTextRange
    public var text: String

    public init(range: ComposeTextRange, text: String) {
        self.range = range
        self.text = text
    }
}

extension ComposeReplacement {
    /// Applies replacements given in the coordinates of `text`, in any order, as one edit.
    /// Ranges are clamped to the text; overlapping replacements after the first are dropped.
    public static func apply(_ replacements: [ComposeReplacement], to text: String) -> String {
        var units = Array(text.utf16)
        var lastStart = Int.max
        for replacement in replacements.sorted(by: { $0.range.location > $1.range.location }) {
            let start = min(replacement.range.location, units.count)
            let end = min(replacement.range.end, units.count)
            guard end <= lastStart else { continue }
            units.replaceSubrange(start..<end, with: Array(replacement.text.utf16))
            lastStart = start
        }
        return String(decoding: units, as: UTF16.self)
    }
}

enum ComposeUnits {
    static let lineFeed: UInt16 = 0x0A
    static let carriageReturn: UInt16 = 0x0D
    static let space: UInt16 = 0x20
    static let tab: UInt16 = 0x09
    static let objectReplacement: UInt16 = 0xFFFC

    /// One line: its text and its ending (empty for the last line).
    struct Line: Equatable {
        var content: Range<Int>
        var terminator: Range<Int>
    }

    /// The lines of `units`. A text of n line endings has n + 1 lines.
    static func lines(_ units: [UInt16]) -> [Line] {
        units.withUnsafeBufferPointer { buffer in
            var result: [Line] = []
            var start = 0
            var index = 0
            let count = buffer.count
            while index < count {
                let unit = buffer[index]
                if unit == lineFeed || unit == carriageReturn {
                    var end = index + 1
                    if unit == carriageReturn, end < count, buffer[end] == lineFeed { end += 1 }
                    result.append(Line(content: start..<index, terminator: index..<end))
                    start = end
                    index = end
                } else {
                    index += 1
                }
            }
            result.append(Line(content: start..<count, terminator: count..<count))
            return result
        }
    }

    /// The first index at or after `start` holding `a`, `b`, or `c`, or the end of `units`.
    static func next(_ units: ArraySlice<UInt16>, from start: Int, _ a: UInt16, _ b: UInt16? = nil,
                     _ c: UInt16? = nil) -> Int {
        let b = b ?? a
        let c = c ?? a
        return units.withUnsafeBufferPointer { buffer in
            var offset = max(0, start - units.startIndex)
            while offset < buffer.count {
                let unit = buffer[offset]
                if unit == a || unit == b || unit == c { break }
                offset += 1
            }
            return units.startIndex + offset
        }
    }

    /// The Unicode scalar starting at `index`, or nil at a lone surrogate.
    static func scalar(_ units: ArraySlice<UInt16>, at index: Int) -> Unicode.Scalar? {
        let unit = units[index]
        if UTF16.isLeadSurrogate(unit) {
            let next = index + 1
            guard next < units.endIndex, UTF16.isTrailSurrogate(units[next]) else { return nil }
            return Unicode.Scalar(UInt32(0x10000) + (UInt32(unit - 0xD800) << 10) + UInt32(units[next] - 0xDC00))
        }
        if UTF16.isTrailSurrogate(unit) { return nil }
        return Unicode.Scalar(unit)
    }

    /// The Unicode scalar that ends just before `index`, or nil at a lone surrogate.
    static func scalar(_ units: ArraySlice<UInt16>, before index: Int) -> Unicode.Scalar? {
        let previous = index - 1
        guard previous >= units.startIndex else { return nil }
        if UTF16.isTrailSurrogate(units[previous]), previous - 1 >= units.startIndex,
           UTF16.isLeadSurrogate(units[previous - 1]) {
            return scalar(units, at: previous - 1)
        }
        return scalar(units, at: previous)
    }

    /// `offset` moved to the nearest scalar boundary at or before it, within the text.
    static func boundary(_ units: [UInt16], atOrBefore offset: Int) -> Int {
        let clamped = min(max(0, offset), units.count)
        if clamped > 0, clamped < units.count, UTF16.isTrailSurrogate(units[clamped]),
           UTF16.isLeadSurrogate(units[clamped - 1]) {
            return clamped - 1
        }
        return clamped
    }

    /// `offset` moved to the nearest scalar boundary at or after it, within the text.
    static func boundary(_ units: [UInt16], atOrAfter offset: Int) -> Int {
        let clamped = min(max(0, offset), units.count)
        if clamped > 0, clamped < units.count, UTF16.isTrailSurrogate(units[clamped]),
           UTF16.isLeadSurrogate(units[clamped - 1]) {
            return clamped + 1
        }
        return clamped
    }

    static func isWhitespace(_ unit: UInt16) -> Bool {
        unit == space || unit == tab || unit == lineFeed || unit == carriageReturn || unit == 0x0B || unit == 0x0C
    }

    static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (0x21...0x2F).contains(unit) || (0x3A...0x40).contains(unit) || (0x5B...0x60).contains(unit)
            || (0x7B...0x7E).contains(unit)
    }

    static func isDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }

    static func string(_ units: ArraySlice<UInt16>) -> String { String(decoding: units, as: UTF16.self) }
}

/// The markup at the start of one line: block quote markers, indentation, and a list marker.
/// The composer's styler, list keys, and word count read a line's structure from here alone.
struct MarkdownLinePrefix: Equatable {
    enum Marker: Equatable {
        /// `-`, `*`, or `+`.
        case bullet(UInt16)
        /// One to nine digits and `.` or `)`.
        case ordered(number: Int, digits: Int, delimiter: UInt16)

        /// What items of one list share: the bullet character or the number's delimiter.
        var signature: UInt16 {
            switch self {
            case .bullet(let bullet): bullet
            case .ordered(_, _, let delimiter): delimiter
            }
        }
    }

    /// Where each `>` marker of a block quote sits.
    var quoteMarkers: [Int] = []
    /// The end of the block quote markers and the single space after each.
    var quoteEnd: Int
    /// The end of the indentation after the quote markers.
    var indentEnd: Int
    /// The indentation in columns, with a tab advancing to the next multiple of four.
    var indentColumns: Int
    var marker: Marker?
    var markerEnd: Int = 0
    /// `[ ]`, `[x]`, or `[X]` after a bullet or number: its range and whether it is checked.
    var checkbox: (range: Range<Int>, checked: Bool)?
    /// Where the item's text starts (after the marker, its spacing, and a checkbox).
    var contentStart: Int
    /// The column where the item's text starts, used to nest the next item.
    var contentColumn: Int = 0

    static func == (lhs: MarkdownLinePrefix, rhs: MarkdownLinePrefix) -> Bool {
        lhs.quoteMarkers == rhs.quoteMarkers && lhs.quoteEnd == rhs.quoteEnd && lhs.indentEnd == rhs.indentEnd
            && lhs.marker == rhs.marker && lhs.markerEnd == rhs.markerEnd && lhs.contentStart == rhs.contentStart
            && lhs.checkbox?.range == rhs.checkbox?.range && lhs.checkbox?.checked == rhs.checkbox?.checked
    }

    /// Reads the prefix of `line`. With `quoteLimit`, at most that many quote markers are read
    /// (a fenced block opened inside a quote keeps reading the quote markers it opened with).
    static func parse(_ line: ArraySlice<UInt16>, quoteLimit: Int = .max, lists: Bool = true) -> MarkdownLinePrefix {
        let start = line.startIndex
        let end = line.endIndex
        var index = start
        var quotes: [Int] = []
        // Block quote markers: up to three spaces, `>`, and one optional space.
        while quotes.count < quoteLimit {
            var probe = index
            var spaces = 0
            while probe < end, line[probe] == ComposeUnits.space, spaces < 3 { probe += 1; spaces += 1 }
            guard probe < end, line[probe] == 0x3E else { break }
            quotes.append(probe - start)
            probe += 1
            if probe < end, line[probe] == ComposeUnits.space || line[probe] == ComposeUnits.tab { probe += 1 }
            index = probe
        }
        let quoteEnd = index - start
        var columns = 0
        while index < end, line[index] == ComposeUnits.space || line[index] == ComposeUnits.tab {
            columns = line[index] == ComposeUnits.tab ? (columns / 4 + 1) * 4 : columns + 1
            index += 1
        }
        var prefix = MarkdownLinePrefix(quoteMarkers: quotes, quoteEnd: quoteEnd, indentEnd: index - start,
                                        indentColumns: columns, contentStart: index - start)
        guard lists, index < end else { return prefix }
        var markerEnd = index
        var marker: Marker?
        let first = line[index]
        if first == 0x2D || first == 0x2A || first == 0x2B {
            marker = .bullet(first)
            markerEnd = index + 1
        } else if ComposeUnits.isDigit(first) {
            var probe = index
            var number = 0
            while probe < end, ComposeUnits.isDigit(line[probe]), probe - index < 9 {
                number = number * 10 + Int(line[probe] - 0x30)
                probe += 1
            }
            if probe < end, probe - index <= 9, line[probe] == 0x2E || line[probe] == 0x29 {
                marker = .ordered(number: number, digits: probe - index, delimiter: line[probe])
                markerEnd = probe + 1
            }
        }
        guard let marker else { return prefix }
        // A marker is followed by a space, a tab, or the end of the line.
        guard markerEnd == end || line[markerEnd] == ComposeUnits.space || line[markerEnd] == ComposeUnits.tab else {
            return prefix
        }
        var content = markerEnd
        var spacing = 0
        while content < end, line[content] == ComposeUnits.space || line[content] == ComposeUnits.tab, spacing < 4 {
            content += 1
            spacing += 1
        }
        // Five or more spaces after the marker start indented text: the item's text starts after one.
        if content < end, line[content] == ComposeUnits.space || line[content] == ComposeUnits.tab {
            content = markerEnd + 1
            spacing = 1
        }
        if markerEnd == end { spacing = 1 }
        let markerColumn = columns
        prefix.marker = marker
        prefix.markerEnd = markerEnd - start
        prefix.contentStart = content - start
        prefix.contentColumn = markerColumn + (markerEnd - index) + spacing
        // A checkbox: `[ ]`, `[x]`, or `[X]`, then a space or the end of the line.
        if content + 2 < end, line[content] == 0x5B, line[content + 2] == 0x5D,
           [ComposeUnits.space, 0x78, 0x58].contains(line[content + 1]),
           content + 3 == end || line[content + 3] == ComposeUnits.space || line[content + 3] == ComposeUnits.tab {
            prefix.checkbox = ((content - start)..<(content + 3 - start), line[content + 1] != ComposeUnits.space)
            var after = content + 3
            if after < end, line[after] == ComposeUnits.space || line[after] == ComposeUnits.tab { after += 1 }
            prefix.contentStart = after - start
        }
        return prefix
    }
}
