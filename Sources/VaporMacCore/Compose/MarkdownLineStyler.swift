// The composer's Markdown styler: which ranges of a line to draw as what, with every character
// of markup left in place. Styling never edits text; the editor sets attributes from these ranges.
//
// A line is styled from its own characters and a small state carried from the line before:
// whether a fenced block is open (and with which fence), the open list levels, and whether the
// line before was blank. Styling a line costs time linear in its length, so a document costs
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
    }

    var fence: Fence?
    var lists: [ListLevel] = []
    var afterBlank = true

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
        return ComposeUnits.lines(Array(text.utf16)).map { line in
            let (style, next) = style(line, state: state)
            state = next
            return style
        }
    }

    static func style(_ line: ArraySlice<UInt16>, state: MarkdownLineState) -> (MarkdownLineStyle, MarkdownLineState) {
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
            return (finish(.blank, 0, quoteDepth, spans), next)
        }
        defer { next.afterBlank = false }
        if prefix.indentColumns < 4 || !state.lists.isEmpty, let run = openingFence(units, at: rest) {
            spans.append(MarkdownSpan(.codeBlock, rest..<units.count))
            spans.append(MarkdownSpan(.markup, run))
            next.fence = MarkdownLineState.Fence(marker: units[rest], length: run.count, quoteDepth: quoteDepth)
            closeLists(&next, indent: prefix.indentColumns, afterBlank: state.afterBlank)
            return (finish(.fenceOpen, 0, quoteDepth, spans), next)
        }
        if let marker = prefix.marker {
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
            next.lists.append(.init(markerColumn: prefix.indentColumns, contentColumn: prefix.contentColumn))
            spans += MarkdownInline.spans(units, from: prefix.contentStart)
            return (finish(kind, next.lists.count - 1, quoteDepth, spans), next)
        }
        closeLists(&next, indent: prefix.indentColumns, afterBlank: state.afterBlank)
        if prefix.indentColumns < 4, let level = headingLevel(units, at: rest) {
            spans.append(MarkdownSpan(.heading, rest..<units.count))
            spans.append(MarkdownSpan(.markup, rest..<(rest + level)))
            spans += MarkdownInline.spans(units, from: rest + level)
            return (finish(.heading, level, quoteDepth, spans), next)
        }
        spans += MarkdownInline.spans(units, from: rest)
        return (finish(.paragraph, 0, quoteDepth, spans), next)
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

    /// Whether `label` can be a chip's label: one line, and every `[`, `]`, and backtick escaped.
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
            index += 1
        }
        return true
    }

    /// The spans of the text of `units` from `start` to the end of the line.
    static func spans(_ units: ArraySlice<UInt16>, from start: Int) -> [MarkdownSpan] {
        guard start < units.endIndex else { return [] }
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
            index += 1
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
            spans += emphasis(units, in: found.text, opaque: inner, escaped: escaped, base: start)
        }
        spans += emphasis(units, in: start..<units.endIndex, opaque: opaque, escaped: escaped, base: start)
        return spans
    }

    /// `escaped[i - base]` is true when the character at `i` follows a backslash that escapes it.
    private static func escapes(_ units: ArraySlice<UInt16>, from start: Int) -> [Bool] {
        var escaped = [Bool](repeating: false, count: units.endIndex - start)
        var index = start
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
            guard units[index] == 0x60 else { index += 1; continue }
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
            found.chip = ComposerChip(isImage: isImage, label: ComposeUnits.string(units[text]), target: target)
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
        public let text: [UInt16]
        public let state: MarkdownLineState
        public let style: MarkdownLineStyle
    }

    public private(set) var lines: [Line]

    public init(_ text: String) {
        lines = []
        var state = MarkdownLineState.start
        for line in ComposeUnits.lines(Array(text.utf16)) {
            let (style, next) = MarkdownLineStyler.style(line, state: state)
            lines.append(Line(text: Array(line), state: state, style: style))
            state = next
        }
    }

    public var text: String {
        String(decoding: Array(lines.map(\.text).joined(separator: [ComposeUnits.lineFeed])), as: UTF16.self)
    }

    public var styles: [MarkdownLineStyle] { lines.map(\.style) }

    /// Replaces `range` (UTF-16 code units of the current text, clamped to it) with `replacement`
    /// and restyles what the edit can change: the edited lines, then each following line whose
    /// starting state changed. Returns the indices of the restyled lines in the new text.
    @discardableResult
    public mutating func replace(_ range: ComposeTextRange, with replacement: String) -> Range<Int> {
        var offset = 0
        var first = lines.count - 1
        var firstStart = 0
        var last = lines.count - 1
        var lastStart = 0
        var foundFirst = false
        for index in lines.indices {
            let end = offset + lines[index].text.count
            if !foundFirst, range.location <= end {
                first = index
                firstStart = offset
                foundFirst = true
            }
            if range.end <= end {
                last = index
                lastStart = offset
                break
            }
            lastStart = offset
            offset = end + 1
        }
        if !foundFirst { firstStart = lastStart }
        last = max(last, first)
        let head = lines[first].text
        let tail = lines[last].text
        let headCut = min(max(0, range.location - firstStart), head.count)
        var tailCut = min(max(0, range.end - lastStart), tail.count)
        if first == last { tailCut = max(tailCut, headCut) }
        var middle = Array(head[..<headCut])
        middle += Array(replacement.utf16)
        middle += Array(tail[tailCut...])
        let newTexts = ComposeUnits.lines(middle)
        var state = lines[first].state
        var replaced: [Line] = []
        for text in newTexts {
            let (style, next) = MarkdownLineStyler.style(text, state: state)
            replaced.append(Line(text: Array(text), state: state, style: style))
            state = next
        }
        lines.replaceSubrange(first...last, with: replaced)
        var index = first + replaced.count
        while index < lines.count, lines[index].state != state {
            let (style, next) = MarkdownLineStyler.style(lines[index].text[...], state: state)
            lines[index] = Line(text: lines[index].text, state: state, style: style)
            state = next
            index += 1
        }
        return first..<index
    }
}
