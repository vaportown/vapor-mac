// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// A writing's body as the composer holds it: the Markdown the person wrote, byte for byte, and
// the editing text the text view shows, where each chip is one object replacement character
// (U+FFFC) carrying the chip.
//
// The body is the truth. Projecting it to the editing text and serializing the editing text
// back gives the same bytes for every body. Edits are made to the editing text; the document
// applies each one to the body, with a chip as one unit. The document keeps the body as lines
// with their styling state, so an edit costs time for the lines it touches (and the lines after
// them whose state it changes), not for the whole body.

/// A chip at its place in the editing text.
public struct PlacedChip: Sendable, Equatable, Hashable {
    /// The UTF-16 offset of the chip's object replacement character in the editing text.
    public var offset: Int
    public var chip: ComposerChip

    public init(offset: Int, chip: ComposerChip) {
        self.offset = offset
        self.chip = chip
    }
}

/// The editing text and the chips in it.
public struct ComposerProjection: Sendable, Equatable, Hashable {
    public var editingText: String
    /// Ordered by offset.
    public var chips: [PlacedChip]

    public init(editingText: String, chips: [PlacedChip]) {
        self.editingText = editingText
        self.chips = chips
    }
}

/// One piece of an edit's replacement: text, or a chip.
public enum ComposerPiece: Sendable, Equatable, Hashable {
    case text(String)
    case chip(ComposerChip)
}

/// An edit of the editing text: `range` (UTF-16 code units) replaced by `replacement`.
public struct ComposerEdit: Sendable, Equatable, Hashable {
    public var range: ComposeTextRange
    public var replacement: [ComposerPiece]

    public init(range: ComposeTextRange, replacement: [ComposerPiece]) {
        self.range = range
        self.replacement = replacement
    }

    public init(range: ComposeTextRange, text: String) {
        self.init(range: range, replacement: text.isEmpty ? [] : [.text(text)])
    }
}

public struct ComposerDocument: Sendable, Equatable {
    struct Chip: Sendable, Equatable {
        /// Offset of the placeholder in the line's editing text.
        var offset: Int
        /// Length of the chip's Markdown in the body.
        var length: Int
        var chip: ComposerChip
    }

    struct Line: Sendable, Equatable {
        var body: [UInt16]
        var terminator: [UInt16]
        var state: MarkdownLineState
        /// The line's blocks, code, and links; emphasis is not needed to find chips.
        var style: MarkdownLineStyle
        var editing: [UInt16]
        var chips: [Chip]
        var next: MarkdownLineState

        init(body: [UInt16], terminator: [UInt16], state: MarkdownLineState) {
            self.body = body
            self.terminator = terminator
            self.state = state
            let (style, next) = MarkdownLineStyler.style(body[...], state: state, emphasis: false)
            self.style = style
            self.next = next
            var editing: [UInt16] = []
            var chips: [Chip] = []
            var copied = 0
            for span in style.spans where span.kind == .chip && span.range.count > 1 {
                guard let chip = ComposerChip.parse(ComposeUnits.string(body[span.range])) else { continue }
                editing += body[copied..<span.range.lowerBound]
                chips.append(Chip(offset: editing.count, length: span.range.count, chip: chip))
                editing.append(ComposeUnits.objectReplacement)
                copied = span.range.upperBound
            }
            editing += body[copied...]
            self.editing = editing
            self.chips = chips
        }

        var editingLength: Int { editing.count + terminator.count }

        /// The body offset in this line of an editing offset in this line.
        func bodyOffset(_ offset: Int) -> Int {
            var shift = 0
            for chip in chips {
                guard chip.offset < offset else { break }
                shift += chip.length - 1
            }
            return offset + shift
        }
    }

    private(set) var lines: [Line]

    public init(body: String) {
        lines = Self.lines(Array(body.utf16), from: .start)
    }

    /// Loads a stored body. Nil when the bytes are not UTF-8: the document never replaces a
    /// byte it cannot read.
    public init?<Bytes: Collection>(storedUTF8 bytes: Bytes) where Bytes.Element == UInt8 {
        var scalars = String.UnicodeScalarView()
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        decodeLoop: while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): scalars.append(scalar)
            case .emptyInput: break decodeLoop
            case .error: return nil
            }
        }
        self.init(body: String(scalars))
    }

    private static func lines(_ units: [UInt16], from start: MarkdownLineState) -> [Line] {
        var state = start
        return ComposeUnits.lines(units).map { line in
            let made = Line(body: Array(units[line.content]), terminator: Array(units[line.terminator]), state: state)
            state = made.next
            return made
        }
    }

    /// The Markdown as stored.
    public var body: String {
        var units: [UInt16] = []
        for line in lines { units += line.body; units += line.terminator }
        return String(decoding: units, as: UTF16.self)
    }

    /// The body as stored: its UTF-8 bytes.
    public var storedUTF8: [UInt8] { Array(body.utf8) }

    /// The editing text and its chips.
    public var projection: ComposerProjection {
        var units: [UInt16] = []
        var chips: [PlacedChip] = []
        for line in lines {
            for chip in line.chips { chips.append(PlacedChip(offset: units.count + chip.offset, chip: chip.chip)) }
            units += line.editing
            units += line.terminator
        }
        return ComposerProjection(editingText: String(decoding: units, as: UTF16.self), chips: chips)
    }

    /// The lines as the list keys read them: editing text, ending, state, and style.
    var listLines: [ListLine] {
        lines.map { ListLine(text: $0.editing[...], terminator: $0.terminator, state: $0.state, style: $0.style) }
    }

    /// The editing text for `body`: each chip replaced by one object replacement character.
    /// A chip is recognized only where the styler sees a link: not in a fenced block or a code span.
    public static func project(_ body: String) -> ComposerProjection {
        ComposerDocument(body: body).projection
    }

    /// The body for an editing text and its chips. A chip whose offset does not hold an object
    /// replacement character is dropped; every character of the editing text is kept.
    public static func serialize(_ projection: ComposerProjection) -> String {
        let units = Array(projection.editingText.utf16)
        var result: [UInt16] = []
        result.reserveCapacity(units.count)
        var copied = 0
        for placed in projection.chips where placed.offset >= copied && placed.offset < units.count {
            guard units[placed.offset] == ComposeUnits.objectReplacement else { continue }
            result += units[copied..<placed.offset]
            result += Array(placed.chip.source.utf16)
            copied = placed.offset + 1
        }
        result += units[copied...]
        return String(decoding: result, as: UTF16.self)
    }

    /// The result of an edit.
    public struct EditResult: Sendable, Equatable {
        /// The ranges as applied to the body's editing text, moved out to whole Unicode scalars.
        public var applied: [ComposeTextRange]
        /// A further change the editor makes to its own text, after it has made the edits as it
        /// asked for them, to match the document: when an edit cut a character in two, typing
        /// completed a chip's link, or opening a fence turned the chips after it into text.
        /// Nil when none is needed.
        public var followUp: ComposeReplacement?
        /// When to apply the follow-up: now, or after an open input method composition ends.
        /// Advice only: the document already includes the change, and the editor holds the
        /// replacement until the composition ends.
        public var followUpTiming: InputMethodDecision
    }

    /// Applies one edit of the editing text. See `apply(_:hasMarkedText:)` for a batch.
    @discardableResult
    public mutating func apply(_ edit: ComposerEdit, hasMarkedText: Bool = false) -> EditResult {
        apply([edit], hasMarkedText: hasMarkedText)
    }

    /// Applies a list key's edit as one batch.
    @discardableResult
    public mutating func apply(_ edit: ListEdit, hasMarkedText: Bool = false) -> EditResult {
        apply(edit.replacements.map { ComposerEdit(range: $0.range, text: $0.text) }, hasMarkedText: hasMarkedText)
    }

    /// Applies edits of the editing text together, as one change with one re-projection. Ranges
    /// are in the coordinates of the text before the edits, clamped to it; an edit overlapping
    /// an earlier one is dropped. On the body each range is widened to whole scalars (an
    /// insertion inside a surrogate pair moves before it); a chip is one unit of the editing
    /// text, so an edit removes or keeps a chip whole.
    @discardableResult
    public mutating func apply(_ edits: [ComposerEdit], hasMarkedText: Bool = false) -> EditResult {
        var starts: [Int] = []
        starts.reserveCapacity(lines.count)
        var total = 0
        for line in lines {
            starts.append(total)
            total += line.editingLength
        }
        // Raw ranges as the editor makes them, and the same widened to whole scalars.
        var raw: [(range: Range<Int>, editing: [UInt16], body: [UInt16])] = []
        var lastEnd = 0
        for edit in edits.sorted(by: { $0.range.location < $1.range.location }) {
            let start = min(max(0, edit.range.location), total)
            let end = min(max(edit.range.end, start), total)
            guard start >= lastEnd else { continue }
            var editing: [UInt16] = []
            var body: [UInt16] = []
            for piece in edit.replacement {
                switch piece {
                case .text(let text):
                    editing += Array(text.utf16)
                    body += Array(text.utf16)
                case .chip(let chip):
                    editing.append(ComposeUnits.objectReplacement)
                    body += Array(chip.source.utf16)
                }
            }
            raw.append((start..<end, editing, body))
            lastEnd = end
        }
        guard let firstEdit = raw.first, let lastEdit = raw.last else {
            return EditResult(applied: [], followUp: nil, followUpTiming: .run)
        }
        let isCR = { (index: Int) in self.lines[index].terminator == [ComposeUnits.carriageReturn] }
        // Widening to whole scalars moves an edit at most one unit each way: find the edited
        // lines from the widened span, so a CR the widened edit joins to a LF is in the segment.
        let low = max(0, firstEdit.range.lowerBound - 1)
        let high = min(total, lastEdit.range.upperBound + 1)
        let first = MarkdownStyledText.edited(location: low, end: low, starts: starts, endsWithCarriageReturn: isCR).first
        let last = MarkdownStyledText.edited(location: high, end: high, starts: starts, endsWithCarriageReturn: isCR).last
        let base = starts[first]
        var segmentEditing: [UInt16] = []
        var segmentBody: [UInt16] = []
        var bodyStarts: [Int] = []
        for line in lines[first...last] {
            bodyStarts.append(segmentBody.count)
            segmentEditing += line.editing
            segmentEditing += line.terminator
            segmentBody += line.body
            segmentBody += line.terminator
        }
        let segmentStarts = Array(starts[first...last])
        func bodyOffset(_ offset: Int) -> Int {
            let index = MarkdownStyledText.line(containing: offset, starts: segmentStarts) + first
            let line = lines[index]
            let within = offset - starts[index]
            let body = within <= line.editing.count ? line.bodyOffset(within)
                : line.body.count + (within - line.editing.count)
            return bodyStarts[index - first] + body
        }
        // The editor's text after it makes the edits as it asked for them.
        var expected: [UInt16] = []
        expected.reserveCapacity(segmentEditing.count)
        var copied = 0
        for edit in raw {
            expected += segmentEditing[copied..<(edit.range.lowerBound - base)]
            expected += edit.editing
            copied = edit.range.upperBound - base
        }
        expected += segmentEditing[copied...]
        var applied: [ComposeTextRange] = []
        var lastWide = 0
        var widened: [(Range<Int>, [UInt16])] = []
        for edit in raw {
            let start = ComposeUnits.boundary(segmentEditing, atOrBefore: edit.range.lowerBound - base)
            let end = edit.range.isEmpty ? start
                : max(start, ComposeUnits.boundary(segmentEditing, atOrAfter: edit.range.upperBound - base))
            guard start >= lastWide else { continue }
            widened.append((start..<end, edit.body))
            applied.append(ComposeTextRange(location: base + start, length: end - start))
            lastWide = end
        }
        var newBody: [UInt16] = []
        newBody.reserveCapacity(segmentBody.count)
        copied = 0
        for (range, body) in widened {
            let start = bodyOffset(base + range.lowerBound)
            newBody += segmentBody[copied..<start]
            newBody += body
            copied = max(start, bodyOffset(base + range.upperBound))
        }
        newBody += segmentBody[copied...]
        segmentBody = newBody
        var replaced = Self.lines(segmentBody, from: lines[first].state)
        var state: MarkdownLineState
        if last < lines.count - 1, replaced.count > 1, replaced.last?.body.isEmpty == true,
           replaced.last?.terminator.isEmpty == true {
            state = replaced.removeLast().state
        } else {
            state = replaced[replaced.count - 1].next
        }
        // Lines after the edited ones are re-projected until one starts in the same state.
        var index = last + 1
        var following: [Line] = []
        while index < lines.count, lines[index].state != state {
            expected += lines[index].editing
            expected += lines[index].terminator
            let line = Line(body: lines[index].body, terminator: lines[index].terminator, state: state)
            following.append(line)
            state = line.next
            index += 1
        }
        replaced += following
        var actual: [UInt16] = []
        for line in replaced { actual += line.editing; actual += line.terminator }
        lines.replaceSubrange(first..<index, with: replaced)
        var followUp = Self.difference(from: expected, to: actual)
        followUp?.range.location += base
        let timing = followUp == nil ? InputMethodDecision.run
            : InputMethodGuard.decide(.applyFollowUp, hasMarkedText: hasMarkedText)
        return EditResult(applied: applied, followUp: followUp, followUpTiming: timing)
    }

    /// The one replacement that turns `old` into `new`, or nil when they are equal. It never
    /// cuts a surrogate pair of `new`, and covers any half pair of `old` next to a change.
    static func difference(from old: [UInt16], to new: [UInt16]) -> ComposeReplacement? {
        guard old != new else { return nil }
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        func splits(_ units: [UInt16], _ cut: Int) -> Bool {
            cut > 0 && cut < units.count && UTF16.isTrailSurrogate(units[cut]) && UTF16.isLeadSurrogate(units[cut - 1])
        }
        while prefix > 0, splits(old, prefix) || splits(new, prefix) { prefix -= 1 }
        while suffix > 0, splits(old, old.count - suffix) || splits(new, new.count - suffix) { suffix -= 1 }
        return ComposeReplacement(range: ComposeTextRange(location: prefix, length: old.count - prefix - suffix),
                                  text: String(decoding: new[prefix..<(new.count - suffix)], as: UTF16.self))
    }
}
