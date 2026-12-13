// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The composer's Markdown styler: which ranges of a line to draw as what, with every character
// of markup left in place. Styling never edits text; the editor sets attributes from these ranges.
//
// A line is styled from its own characters (without its line ending) and a small state carried
// from the line before: whether a fenced block is open (and with which fence), the open list
// levels, whether the line before was blank, and whether it was paragraph text. Styling a line costs time linear in its length, so a document costs
// time linear in its length. After an edit, only the edited lines are restyled, then the lines
// after them until a line starts in the same state as before.

/// What kind of block a line is.
public enum MarkdownBlockKind: String, Sendable, Codable {
    case blank
    case paragraph
    case heading
    case fenceOpen = "fence-open"
    case fenceClose = "fence-close"
    /// A line inside a fenced block.
    case code
    case bulletItem = "bullet-item"
    case orderedItem = "ordered-item"
    case checkboxItem = "checkbox-item"
}

/// What a styled range is drawn as.
public enum MarkdownSpanKind: String, Sendable, Codable {
    /// Characters of markup (`#`, `**`, backticks, brackets, fences, quote markers): dimmed, never hidden.
    case markup
    case heading
    case strong
    case emphasis
    case inlineCode = "inline-code"
    /// A whole line of a fenced block, fences included.
    case codeBlock = "code-block"
    case listMarker = "list-marker"
    case checkbox
    /// The text of a block quote line after its markers.
    case quote
    case link
    case linkText = "link-text"
    case linkDestination = "link-destination"
    /// A chip: a chip's Markdown link, or one object replacement character standing for a chip.
    case chip
}

/// One styled range of a line, in UTF-16 code units from the line's start.
public struct MarkdownSpan: Sendable, Equatable, Hashable {
    public var kind: MarkdownSpanKind
    public var range: Range<Int>

    public init(_ kind: MarkdownSpanKind, _ range: Range<Int>) {
        self.kind = kind
        self.range = range
    }
}

/// The state a line starts in: all the styler needs from the lines before it.
public struct MarkdownLineState: Sendable, Equatable, Hashable {
    struct Fence: Sendable, Equatable, Hashable {
        var marker: UInt16
        var length: Int
        var quoteDepth: Int
    }

    struct ListLevel: Sendable, Equatable, Hashable {
        var markerColumn: Int
        var contentColumn: Int
        /// The bullet character, or the delimiter of a numbered list: items of one list share it.
        var signature: UInt16
    }

    var fence: Fence?
    var lists: [ListLevel] = []
    var afterBlank = true
    /// The quote depth of the paragraph the line before was text of, or nil.
    var paragraph: Int?

    /// The state of a document's first line.
    public static let start = MarkdownLineState()

    /// Whether the line is inside a fenced block.
    public var inFence: Bool { fence != nil }
}

/// How one line is styled.
public struct MarkdownLineStyle: Sendable, Equatable, Hashable {
    public var block: MarkdownBlockKind
    /// For a heading, its level from 1 to 6; for a list item, its depth from 0.
    public var level: Int
    /// How many block quote markers start the line.
    public var quoteDepth: Int
    /// Ranges ordered by start, longer first, then by kind. Any two are disjoint or one holds the other.
    public var spans: [MarkdownSpan]
}

public enum MarkdownLineStyler {
    /// Styles one line (without its line feed) that starts in `state`, and returns the state
    /// the next line starts in.
    public static func style(_ line: String, state: MarkdownLineState) -> (MarkdownLineStyle, MarkdownLineState) {
        style(Array(line.utf16)[...], state: state)
    }

    /// Styles every line of `text`.
    public static func style(text: String) -> [MarkdownLineStyle] {
        var state = MarkdownLineState.start
        let units = Array(text.utf16)
        return ComposeUnits.lines(units).map { line in
            let (style, next) = style(units[line.content], state: state)
            state = next
            return style
        }
    }

    /// Styles one line. With `emphasis` false, emphasis spans are left out (the composer's
    /// document needs only blocks, code, and links to find chips).
    static func style(_ line: ArraySlice<UInt16>, state: MarkdownLineState,
                      emphasis: Bool = true) -> (MarkdownLineStyle, MarkdownLineState) {
        let units = Array(line)[...]
        var next = state
        var spans: [MarkdownSpan] = []
        if let fence = state.fence {
            let prefix = MarkdownLinePrefix.parse(units, quoteLimit: fence.quoteDepth, lists: false)
            spans += prefix.quoteMarkers.map { MarkdownSpan(.markup, $0..<($0 + 1)) }
            let body = prefix.quoteEnd..<units.count
            if !body.isEmpty { spans.append(MarkdownSpan(.codeBlock, body)) }
            if let run = closingFence(units, from: prefix.indentEnd, fence: fence) {
                spans.append(MarkdownSpan(.markup, run))
                next.fence = nil
                next.afterBlank = false
                next.paragraph = nil
                return (finish(.fenceClose, 0, prefix.quoteMarkers.count, spans), next)
            }
            return (finish(.code, 0, prefix.quoteMarkers.count, spans), next)
        }
        let prefix = MarkdownLinePrefix.parse(units)
        let quoteDepth = prefix.quoteMarkers.count
        spans += prefix.quoteMarkers.map { MarkdownSpan(.markup, $0..<($0 + 1)) }
        if quoteDepth > 0, prefix.quoteEnd < units.count {
            spans.append(MarkdownSpan(.quote, prefix.quoteEnd..<units.count))
        }
        let rest = prefix.indentEnd
        if units[rest...].allSatisfy(ComposeUnits.isWhitespace) {
            next.afterBlank = true
            next.paragraph = nil
            return (finish(.blank, 0, quoteDepth, spans), next)
        }
        next.afterBlank = false
        next.paragraph = nil
        if prefix.indentColumns < 4 || !state.lists.isEmpty, let run = openingFence(units, at: rest) {
            spans.append(MarkdownSpan(.codeBlock, rest..<units.count))
            spans.append(MarkdownSpan(.markup, run))
            next.fence = MarkdownLineState.Fence(marker: units[rest], length: run.count, quoteDepth: quoteDepth)
            closeLists(&next, indent: prefix.indentColumns, afterBlank: state.afterBlank)
            return (finish(.fenceOpen, 0, quoteDepth, spans), next)
        }
        if let marker = prefix.marker, startsItem(prefix, marker: marker, units: units, state: state, quoteDepth: quoteDepth) {
            spans.append(MarkdownSpan(.listMarker, rest..<prefix.markerEnd))
            var kind: MarkdownBlockKind
            switch marker {
            case .bullet: kind = .bulletItem
            case .ordered: kind = .orderedItem
            }
            if let box = prefix.checkbox {
                kind = .checkboxItem
                spans.append(MarkdownSpan(.checkbox, box.range))
            }
            while let top = next.lists.last, top.contentColumn > prefix.indentColumns { next.lists.removeLast() }
            next.lists.append(.init(markerColumn: prefix.indentColumns, contentColumn: prefix.contentColumn,
                                    signature: marker.signature))
            spans += MarkdownInline.spans(units, from: prefix.contentStart, emphasis: emphasis)
            if !units[prefix.contentStart...].allSatisfy(ComposeUnits.isWhitespace) { next.paragraph = quoteDepth }
            return (finish(kind, next.lists.count - 1, quoteDepth, spans), next)
        }
        closeLists(&next, indent: prefix.indentColumns, afterBlank: state.afterBlank)
        if prefix.indentColumns < 4, let level = headingLevel(units, at: rest) {
            spans.append(MarkdownSpan(.heading, rest..<units.count))
            spans.append(MarkdownSpan(.markup, rest..<(rest + level)))
            spans += MarkdownInline.spans(units, from: rest + level, emphasis: emphasis)
            return (finish(.heading, level, quoteDepth, spans), next)
        }
        spans += MarkdownInline.spans(units, from: rest, emphasis: emphasis)
        next.paragraph = quoteDepth
        return (finish(.paragraph, 0, quoteDepth, spans), next)
    }

    /// Whether a line with a list marker starts a list item. Right after paragraph text, a
    /// marker that is not a sibling of an open item starts one only when its number (if any) is
    /// 1 and it has text or sits in an open list; otherwise the line is paragraph text. So
    /// `1984.` after a sentence, or a `-` under a title, is text and never markup.
    private static func startsItem(_ prefix: MarkdownLinePrefix, marker: MarkdownLinePrefix.Marker,
                                   units: ArraySlice<UInt16>, state: MarkdownLineState, quoteDepth: Int) -> Bool {
        guard let paragraph = state.paragraph, paragraph == quoteDepth else { return true }
        if case .ordered(let number, _, _) = marker, number != 1 {
            // Content columns increase with nesting. The first one past the
            // indent is the possible sibling. A rejected marker at the left
            // edge can stop there without copying and popping every level.
            guard let sibling = state.lists.first(where: { $0.contentColumn > prefix.indentColumns }) else { return false }
            return sibling.markerColumn <= prefix.indentColumns && sibling.signature == marker.signature
        }
        // Inside an open list, an empty item is the start of a nested list being written.
        return !state.lists.isEmpty || !units[prefix.markerEnd...].allSatisfy(ComposeUnits.isWhitespace)
    }

    /// After a blank line, a line indented less than an open item's text ends that item.
    private static func closeLists(_ state: inout MarkdownLineState, indent: Int, afterBlank: Bool) {
        guard afterBlank else { return }
        while let top = state.lists.last, top.contentColumn > indent { state.lists.removeLast() }
    }

    private static func finish(_ block: MarkdownBlockKind, _ level: Int, _ quoteDepth: Int,
                               _ spans: [MarkdownSpan]) -> MarkdownLineStyle {
        let ordered = spans.filter { !$0.range.isEmpty }.sorted {
            if $0.range.lowerBound != $1.range.lowerBound { return $0.range.lowerBound < $1.range.lowerBound }
            if $0.range.upperBound != $1.range.upperBound { return $0.range.upperBound > $1.range.upperBound }
            return $0.kind.rawValue < $1.kind.rawValue
        }
        return MarkdownLineStyle(block: block, level: level, quoteDepth: quoteDepth, spans: ordered)
    }

    /// `#` to `######` followed by a space, a tab, or the end of the line.
    private static func headingLevel(_ units: ArraySlice<UInt16>, at start: Int) -> Int? {
        var end = start
        while end < units.endIndex, units[end] == 0x23, end - start < 7 { end += 1 }
        let level = end - start
        guard (1...6).contains(level) else { return nil }
        guard end == units.endIndex || units[end] == ComposeUnits.space || units[end] == ComposeUnits.tab else { return nil }
        return level
    }

    /// Three or more backticks or tildes; a backtick fence's info string holds no backtick.
    private static func openingFence(_ units: ArraySlice<UInt16>, at start: Int) -> Range<Int>? {
        guard start < units.endIndex, units[start] == 0x60 || units[start] == 0x7E else { return nil }
        let marker = units[start]
        var end = start
        while end < units.endIndex, units[end] == marker { end += 1 }
        guard end - start >= 3 else { return nil }
        if marker == 0x60, units[end...].contains(0x60) { return nil }
        return start..<end
    }

    /// The same fence character, at least as many, and nothing after but spaces and tabs.
    private static func closingFence(_ units: ArraySlice<UInt16>, from start: Int,
                                     fence: MarkdownLineState.Fence) -> Range<Int>? {
        var end = start
        while end < units.endIndex, units[end] == fence.marker { end += 1 }
        guard end - start >= fence.length else { return nil }
        guard units[end...].allSatisfy({ $0 == ComposeUnits.space || $0 == ComposeUnits.tab }) else { return nil }
        return start..<end
    }
}

/// Inline styling of one line's text: code spans, links and chips, then emphasis.
enum MarkdownInline {
    struct Link {
        var range: Range<Int>
        var text: Range<Int>
        var destination: Range<Int>
        var isImage: Bool
        var chip: ComposerChip?
    }

    /// Characters that end a link destination without closing the link.
    static func endsDestination(_ unit: UInt16) -> Bool {
        ComposeUnits.isWhitespace(unit) || unit == 0x28 || unit == 0x5B || unit == 0x5D || unit == 0x3C
            || unit == 0x3E
    }

    /// Whether `label` can be a chip's label: one line; every `[`, `]`, and backtick escaped; no
    /// unescaped `&` before a letter or `#` (a character reference); and no hidden character
    /// (`isHiddenFormat`), except a zero-width joiner between two emoji.
    static func isChipLabel(_ label: ArraySlice<UInt16>) -> Bool {
        var index = label.startIndex
        while index < label.endIndex {
            let unit = label[index]
            if unit == 0x5C, index + 1 < label.endIndex, ComposeUnits.isASCIIPunctuation(label[index + 1]) {
                index += 2
                continue
            }
            if unit == ComposeUnits.lineFeed || unit == ComposeUnits.carriageReturn || unit == 0x5B || unit == 0x5D
                || unit == 0x60 {
                return false
            }
            if isHiddenFormat(UInt32(unit)), !(unit == 0x200D && joinsEmoji(label, at: index)) { return false }
            if unit == 0x26, index + 1 < label.endIndex {
                let next = label[index + 1]
                if next == 0x23 || (0x41...0x5A).contains(next) || (0x61...0x7A).contains(next) { return false }
            }
            index += 1
        }
        return true
    }

    /// Bidirectional controls, zero-width characters, Hangul fillers, and the soft hyphen: they
    /// change how text reads, or read as nothing, without showing.
    static func isHiddenFormat(_ value: UInt32) -> Bool {
        switch value {
        case 0x00AD, 0x061C, 0x115F, 0x1160, 0x180E, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064,
             0x2066...0x2069, 0x3164, 0xFEFF, 0xFFA0: true
        default: false
        }
    }

    /// Whether the zero-width joiner at `index` sits between two emoji (an emoji sequence such
    /// as a person and a laptop). A variation selector or skin tone before it belongs to the
    /// emoji before.
    static func joinsEmoji(_ units: ArraySlice<UInt16>, at index: Int) -> Bool {
        func isEmoji(_ scalar: Unicode.Scalar?) -> Bool {
            guard let scalar, !scalar.isASCII else { return false }
            return scalar.properties.isEmoji
        }
        var before = index
        while let scalar = ComposeUnits.scalar(units, before: before),
              scalar.value == 0xFE0F || (0x1F3FB...0x1F3FF).contains(scalar.value) {
            before -= scalar.utf16.count
        }
        let after = index + 1
        guard after < units.endIndex else { return false }
        return isEmoji(ComposeUnits.scalar(units, before: before)) && isEmoji(ComposeUnits.scalar(units, at: after))
    }

    /// The spans of the text of `units` from `start` to the end of the line.
    static func spans(_ units: ArraySlice<UInt16>, from start: Int, emphasis withEmphasis: Bool = true) -> [MarkdownSpan] {
        guard start < units.endIndex else { return [] }
        // Plain text needs no escape table, code runs, or delimiter stacks.
        // Every link and image contains an opening bracket.
        guard ComposeUnits.next(units, from: start, 0x5B, 0x60, ComposeUnits.objectReplacement) < units.endIndex
            || (withEmphasis && ComposeUnits.next(units, from: start, 0x2A, 0x5F) < units.endIndex) else { return [] }
        let escaped = escapes(units, from: start)
        var spans: [MarkdownSpan] = []
        let code = codeSpans(units, from: start, escaped: escaped)
        for span in code {
            spans.append(MarkdownSpan(.inlineCode, span.range))
            spans.append(MarkdownSpan(.markup, span.open))
            spans.append(MarkdownSpan(.markup, span.close))
        }
        // Positions inside a code span, a link, or a chip are opaque to what follows.
        var opaque = code.map(\.range)
        var links: [Link] = []
        var codeIndex = 0
        var index = start
        while index < units.endIndex {
            while codeIndex < code.count, code[codeIndex].range.upperBound <= index { codeIndex += 1 }
            if codeIndex < code.count, code[codeIndex].range.contains(index) {
                index = code[codeIndex].range.upperBound
                continue
            }
            let unit = units[index]
            if unit == ComposeUnits.objectReplacement {
                spans.append(MarkdownSpan(.chip, index..<(index + 1)))
                opaque.append(index..<(index + 1))
                index += 1
                continue
            }
            if (unit == 0x5B || unit == 0x21) && !escaped[index - start],
               let found = link(in: units, at: index, code: code, codeStart: codeIndex, escaped: escaped, base: start) {
                links.append(found)
                opaque.append(found.range)
                index = found.range.upperBound
                continue
            }
            index = ComposeUnits.next(units, from: index + 1, 0x5B, 0x21, ComposeUnits.objectReplacement)
        }
        opaque.sort { $0.lowerBound < $1.lowerBound }
        var innerIndex = 0
        for found in links {
            if found.chip != nil {
                spans.append(MarkdownSpan(.chip, found.range))
                continue
            }
            spans.append(MarkdownSpan(.link, found.range))
            for position in found.text where units[position] == ComposeUnits.objectReplacement {
                spans.append(MarkdownSpan(.chip, position..<(position + 1)))
            }
            spans.append(MarkdownSpan(.markup, found.range.lowerBound..<found.text.lowerBound))
            spans.append(MarkdownSpan(.linkText, found.text))
            spans.append(MarkdownSpan(.markup, found.text.upperBound..<found.destination.lowerBound))
            spans.append(MarkdownSpan(.linkDestination, found.destination))
            spans.append(MarkdownSpan(.markup, found.destination.upperBound..<found.range.upperBound))
            // Links are in order, so the code spans inside each link's text follow on.
            while innerIndex < code.count, code[innerIndex].range.lowerBound < found.text.lowerBound { innerIndex += 1 }
            var inner: [Range<Int>] = []
            while innerIndex < code.count, code[innerIndex].range.upperBound <= found.text.upperBound {
                inner.append(code[innerIndex].range)
                innerIndex += 1
            }
            if withEmphasis { spans += emphasis(units, in: found.text, opaque: inner, escaped: escaped, base: start) }
        }
        if withEmphasis { spans += emphasis(units, in: start..<units.endIndex, opaque: opaque, escaped: escaped, base: start) }
        return spans
    }

    /// `escaped[i - base]` is true when the character at `i` follows a backslash that escapes it.
    private static func escapes(_ units: ArraySlice<UInt16>, from start: Int) -> [Bool] {
        var escaped = [Bool](repeating: false, count: units.endIndex - start)
        var index = ComposeUnits.next(units, from: start, 0x5C)
        while index < units.endIndex {
            if units[index] == 0x5C, index + 1 < units.endIndex, ComposeUnits.isASCIIPunctuation(units[index + 1]) {
                escaped[index + 1 - start] = true
                index += 2
            } else {
                index += 1
            }
        }
        return escaped
    }

    struct CodeSpan {
        var range: Range<Int>
        var open: Range<Int>
        var close: Range<Int>
    }

    /// Code spans: a run of backticks closed by the next run of the same length.
    private static func codeSpans(_ units: ArraySlice<UInt16>, from start: Int, escaped: [Bool]) -> [CodeSpan] {
        var runs: [Range<Int>] = []
        var index = start
        while index < units.endIndex {
            guard units[index] == 0x60 else { index = ComposeUnits.next(units, from: index + 1, 0x60); continue }
            var end = index
            while end < units.endIndex, units[end] == 0x60 { end += 1 }
            // An escaped first backtick is text; the run starts after it.
            let runStart = escaped[index - start] ? index + 1 : index
            if runStart < end { runs.append(runStart..<end) }
            index = end
        }
        // For each run, the next run of the same length.
        var nextSame = [Int?](repeating: nil, count: runs.count)
        var lastByLength: [Int: Int] = [:]
        for position in runs.indices.reversed() {
            nextSame[position] = lastByLength[runs[position].count]
            lastByLength[runs[position].count] = position
        }
        var spans: [CodeSpan] = []
        var position = 0
        while position < runs.count {
            if let close = nextSame[position] {
                spans.append(CodeSpan(range: runs[position].lowerBound..<runs[close].upperBound,
                                      open: runs[position], close: runs[close]))
                position = close + 1
            } else {
                position += 1
            }
        }
        return spans
    }

    /// The link or image starting at `index`, if one does: `[text](destination)` on one line.
    /// The text holds no unescaped bracket; code spans inside it are skipped whole.
    static func link(in units: ArraySlice<UInt16>, at index: Int, code: [CodeSpan] = [], codeStart: Int = 0,
                     escaped: [Bool]? = nil, base: Int? = nil) -> Link? {
        guard index >= units.startIndex, index < units.endIndex else { return nil }
        let base = base ?? units.startIndex
        let escaped = escaped ?? escapes(units, from: base)
        var open = index
        let isImage = units[index] == 0x21
        if isImage {
            open += 1
            guard open < units.endIndex, units[open] == 0x5B, !escaped[open - base] else { return nil }
        } else if units[index] != 0x5B {
            return nil
        }
        var cursor = open + 1
        var codeIndex = codeStart
        var close: Int?
        while cursor < units.endIndex {
            while codeIndex < code.count, code[codeIndex].range.upperBound <= cursor { codeIndex += 1 }
            if codeIndex < code.count, code[codeIndex].range.contains(cursor) {
                cursor = code[codeIndex].range.upperBound
                continue
            }
            let unit = units[cursor]
            if !escaped[cursor - base] {
                if unit == 0x5D { close = cursor; break }
                if unit == 0x5B { return nil }
            }
            cursor += 1
        }
        guard let close, close + 1 < units.endIndex, units[close + 1] == 0x28 else { return nil }
        var end = close + 2
        while codeIndex < code.count, code[codeIndex].range.upperBound <= end { codeIndex += 1 }
        while end < units.endIndex, units[end] != 0x29 {
            // A code span starting inside the destination would cross the link: no link.
            if endsDestination(units[end]) || (codeIndex < code.count && code[codeIndex].range.contains(end)) {
                return nil
            }
            end += 1
        }
        if codeIndex < code.count, code[codeIndex].range.contains(end) { return nil }
        guard end < units.endIndex else { return nil }
        let text = (open + 1)..<close
        let destination = (close + 2)..<end
        var found = Link(range: index..<(end + 1), text: text, destination: destination, isImage: isImage)
        if isChipLabel(units[text]), let target = ComposerChipTarget.parse(ComposeUnits.string(units[destination])) {
            found.chip = ComposerChip.found(isImage: isImage, label: ComposeUnits.string(units[text]), target: target)
        }
        return found
    }

    private struct Delimiter {
        var marker: UInt16
        var start: Int
        var length: Int
        /// Characters used from the left, by closing earlier openers.
        var usedLeft = 0
        /// Characters used from the right, by closers after it.
        var usedRight = 0
        var remaining: Int { length - usedLeft - usedRight }
        var canOpen: Bool
        var canClose: Bool
    }

    private enum CharacterClass { case whitespace, punctuation, other }

    private static func characterClass(_ units: ArraySlice<UInt16>, before index: Int) -> CharacterClass {
        guard index > units.startIndex, let scalar = ComposeUnits.scalar(units, before: index) else { return .whitespace }
        return classify(scalar)
    }

    private static func characterClass(_ units: ArraySlice<UInt16>, at index: Int) -> CharacterClass {
        guard index < units.endIndex, let scalar = ComposeUnits.scalar(units, at: index) else { return .whitespace }
        return classify(scalar)
    }

    private static func classify(_ scalar: Unicode.Scalar) -> CharacterClass {
        if scalar.properties.isWhitespace { return .whitespace }
        if scalar.value == 0xFFFC { return .other }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return .punctuation
        default:
            return .other
        }
    }

    /// Strong and emphasis from runs of `*` and `_` in `scope`, outside `opaque` ranges.
    /// Each opener is matched with the nearest closer it can pair with, and openers between a
    /// matched pair are dropped, so the spans nest. Each delimiter is examined a bounded number
    /// of times, so this is linear in the scope's length.
    private static func emphasis(_ units: ArraySlice<UInt16>, in scope: Range<Int>, opaque: [Range<Int>],
                                 escaped: [Bool], base: Int) -> [MarkdownSpan] {
        var delimiters: [Delimiter] = []
        var opaqueIndex = 0
        var index = scope.lowerBound
        while index < scope.upperBound {
            while opaqueIndex < opaque.count, opaque[opaqueIndex].upperBound <= index { opaqueIndex += 1 }
            if opaqueIndex < opaque.count, opaque[opaqueIndex].contains(index) {
                index = opaque[opaqueIndex].upperBound
                continue
            }
            let unit = units[index]
            guard (unit == 0x2A || unit == 0x5F) && !escaped[index - base] else { index += 1; continue }
            var end = index
            while end < scope.upperBound, units[end] == unit, !escaped[end - base],
                  !(opaqueIndex < opaque.count && opaque[opaqueIndex].contains(end)) {
                end += 1
            }
            let before = characterClass(units, before: index)
            let after = end < scope.upperBound ? characterClass(units, at: end) : .whitespace
            let left = after != .whitespace && (after != .punctuation || before != .other)
            let right = before != .whitespace && (before != .punctuation || after != .other)
            let canOpen = unit == 0x2A ? left : left && (!right || before == .punctuation)
            let canClose = unit == 0x2A ? right : right && (!left || after == .punctuation)
            delimiters.append(Delimiter(marker: unit, start: index, length: end - index,
                                        canOpen: canOpen, canClose: canClose))
            index = end
        }
        var spans: [MarkdownSpan] = []
        var stack: [Int] = []
        // The stack height below which no opener for a marker can be found.
        var bottom: [UInt16: Int] = [0x2A: 0, 0x5F: 0]
        for position in delimiters.indices {
            var closer = delimiters[position]
            if closer.canClose {
                while closer.remaining > 0 {
                    let floor = min(bottom[closer.marker] ?? 0, stack.count)
                    var found: Int?
                    var depth = stack.count - 1
                    while depth >= floor {
                        if delimiters[stack[depth]].marker == closer.marker { found = depth; break }
                        depth -= 1
                    }
                    guard let found else {
                        bottom[closer.marker] = stack.count
                        break
                    }
                    let openerIndex = stack[found]
                    var opener = delimiters[openerIndex]
                    let used = opener.remaining >= 2 && closer.remaining >= 2 ? 2 : 1
                    let openEnd = opener.start + opener.length - opener.usedRight
                    let openMarks = (openEnd - used)..<openEnd
                    let closeStart = closer.start + closer.usedLeft
                    let closeMarks = closeStart..<(closeStart + used)
                    spans.append(MarkdownSpan(used == 2 ? .strong : .emphasis, openMarks.lowerBound..<closeMarks.upperBound))
                    spans.append(MarkdownSpan(.markup, openMarks))
                    spans.append(MarkdownSpan(.markup, closeMarks))
                    opener.usedRight += used
                    closer.usedLeft += used
                    delimiters[openerIndex] = opener
                    stack.removeSubrange((found + 1)...)
                    if opener.remaining == 0 { stack.removeLast() }
                    for key in bottom.keys { bottom[key] = min(bottom[key] ?? 0, stack.count) }
                }
            }
            delimiters[position] = closer
            if closer.canOpen, closer.remaining > 0 { stack.append(position) }
        }
        return spans
    }
}

/// A document's lines and their styles, kept up to date edit by edit.
public struct MarkdownStyledText: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        /// The line's text, without its ending.
        public let text: [UInt16]
        /// The line ending: line feed, carriage return, both, or nothing for the last line.
        public let terminator: [UInt16]
        public let state: MarkdownLineState
        public let style: MarkdownLineStyle
    }

    public private(set) var lines: [Line]

    public init(_ text: String) {
        lines = Self.styled(Array(text.utf16), from: .start).lines
    }

    public var text: String {
        var units: [UInt16] = []
        for line in lines { units += line.text; units += line.terminator }
        return String(decoding: units, as: UTF16.self)
    }

    public var styles: [MarkdownLineStyle] { lines.map(\.style) }

    static func styled(_ units: [UInt16], from start: MarkdownLineState) -> (lines: [Line], state: MarkdownLineState) {
        var state = start
        var result: [Line] = []
        for line in ComposeUnits.lines(units) {
            let (style, next) = MarkdownLineStyler.style(units[line.content], state: state)
            result.append(Line(text: Array(units[line.content]), terminator: Array(units[line.terminator]),
                               state: state, style: style))
            state = next
        }
        return (result, state)
    }

    /// Replaces `range` (UTF-16 code units of the current text, clamped to it) with `replacement`
    /// and restyles what the edit can change: the edited lines (and the line before, when the
    /// edit starts right after a lone carriage return it could join to a line feed), then each
    /// following line whose starting state changed. Returns the indices of the restyled lines in the new text.
    @discardableResult
    public mutating func replace(_ range: ComposeTextRange, with replacement: String) -> Range<Int> {
        var starts: [Int] = []
        starts.reserveCapacity(lines.count)
        var offset = 0
        for line in lines {
            starts.append(offset)
            offset += line.text.count + line.terminator.count
        }
        let location = min(range.location, offset)
        let end = min(max(range.end, location), offset)
        let (first, last) = Self.edited(location: location, end: end, starts: starts,
                                        endsWithCarriageReturn: { lines[$0].terminator == [ComposeUnits.carriageReturn] })
        var segment: [UInt16] = []
        for line in lines[first...last] { segment += line.text; segment += line.terminator }
        let base = starts[first]
        segment.replaceSubrange((location - base)..<(end - base), with: Array(replacement.utf16))
        // A segment that does not end the text ends with its last line's ending; drop the empty
        // line the split adds after it.
        var (replaced, state) = Self.styled(segment, from: lines[first].state)
        if last < lines.count - 1, replaced.count > 1, replaced.last?.text.isEmpty == true,
           replaced.last?.terminator.isEmpty == true {
            state = replaced.removeLast().state
        }
        lines.replaceSubrange(first...last, with: replaced)
        var index = first + replaced.count
        while index < lines.count, lines[index].state != state {
            let (style, next) = MarkdownLineStyler.style(lines[index].text[...], state: state)
            lines[index] = Line(text: lines[index].text, terminator: lines[index].terminator, state: state, style: style)
            state = next
            index += 1
        }
        return first..<index
    }

    /// The lines an edit of `location..<end` touches.
    static func edited(location: Int, end: Int, starts: [Int],
                       endsWithCarriageReturn: (Int) -> Bool) -> (first: Int, last: Int) {
        var first = line(containing: location, starts: starts)
        if first > 0, starts[first] == location, endsWithCarriageReturn(first - 1) { first -= 1 }
        return (first, max(first, line(containing: end, starts: starts)))
    }

    /// The last line whose start is at or before `offset`.
    static func line(containing offset: Int, starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }
}
