// A writing's body as the composer holds it: the Markdown the person wrote, byte for byte, and
// the editing text the text view shows, where each chip is one object replacement character
// (U+FFFC) carrying the chip.
//
// The body is the truth. Projecting it to the editing text and serializing the editing text
// back gives the same bytes for every body. Edits are made to the editing text; the document
// applies each one to the body, with a chip as one unit.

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
    /// The Markdown as stored.
    public private(set) var body: String
    public private(set) var projection: ComposerProjection

    public init(body: String) {
        self.body = body
        projection = Self.project(body)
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

    /// The body as stored: its UTF-8 bytes.
    public var storedUTF8: [UInt8] { Array(body.utf8) }

    /// The editing text for `body`: each chip replaced by one object replacement character.
    /// A chip is recognized only where the styler sees a link: not in a fenced block or a code span.
    public static func project(_ body: String) -> ComposerProjection {
        var units: [UInt16] = []
        units.reserveCapacity(body.utf16.count)
        var chips: [PlacedChip] = []
        var state = MarkdownLineState.start
        let lines = ComposeUnits.lines(Array(body.utf16))
        for (number, line) in lines.enumerated() {
            if number > 0 { units.append(ComposeUnits.lineFeed) }
            let text = Array(line)[...]
            let (style, next) = MarkdownLineStyler.style(text, state: state)
            state = next
            var copied = 0
            for span in style.spans where span.kind == .chip && span.range.count > 1 {
                guard let chip = ComposerChip.parse(ComposeUnits.string(text[span.range])) else { continue }
                units += text[copied..<span.range.lowerBound]
                chips.append(PlacedChip(offset: units.count, chip: chip))
                units.append(ComposeUnits.objectReplacement)
                copied = span.range.upperBound
            }
            units += text[copied...]
        }
        return ComposerProjection(editingText: String(decoding: units, as: UTF16.self), chips: chips)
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
        /// The edit as applied, its range moved to whole Unicode scalars within the text.
        public var applied: ComposeTextRange
        /// A further change the editor must make to its text after applying the edit, when the
        /// edited body projects differently from the edited text: typing can complete a chip's
        /// link, and opening a fence turns the chips after it into text. Nil when none is needed.
        public var followUp: ComposeReplacement?
    }

    /// Applies an edit of the editing text to the body. The range is clamped to the text and
    /// widened to whole scalars (an insertion inside a surrogate pair moves before it); a chip is one unit of the editing text, so an edit removes or
    /// keeps a chip whole.
    @discardableResult
    public mutating func apply(_ edit: ComposerEdit) -> EditResult {
        let editing = Array(projection.editingText.utf16)
        let start = ComposeUnits.boundary(editing, atOrBefore: edit.range.location)
        // An insertion stays an insertion; a replaced range widens to whole scalars.
        let end = edit.range.length == 0 ? start : max(start, ComposeUnits.boundary(editing, atOrAfter: edit.range.end))
        var bodyUnits = Array(body.utf16)
        var insertedEditing: [UInt16] = []
        var insertedBody: [UInt16] = []
        for piece in edit.replacement {
            switch piece {
            case .text(let text):
                insertedEditing += Array(text.utf16)
                insertedBody += Array(text.utf16)
            case .chip(let chip):
                insertedEditing.append(ComposeUnits.objectReplacement)
                insertedBody += Array(chip.source.utf16)
            }
        }
        let bodyStart = bodyOffset(start)
        let bodyEnd = bodyOffset(end)
        bodyUnits.replaceSubrange(bodyStart..<bodyEnd, with: insertedBody)
        body = String(decoding: bodyUnits, as: UTF16.self)
        var expected = editing
        expected.replaceSubrange(start..<end, with: insertedEditing)
        projection = Self.project(body)
        let actual = Array(projection.editingText.utf16)
        return EditResult(applied: ComposeTextRange(location: start, length: end - start),
                          followUp: Self.difference(from: expected, to: actual))
    }

    /// The body offset of an editing-text offset.
    private func bodyOffset(_ offset: Int) -> Int {
        var shift = 0
        for placed in projection.chips {
            guard placed.offset < offset else { break }
            shift += placed.chip.source.utf16.count - 1
        }
        return offset + shift
    }

    /// The one replacement that turns `old` into `new`, or nil when they are equal.
    static func difference(from old: [UInt16], to new: [UInt16]) -> ComposeReplacement? {
        guard old != new else { return nil }
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        // Never split a surrogate pair: the replacement holds whole scalars.
        if prefix > 0, prefix < old.count, UTF16.isTrailSurrogate(old[prefix]) { prefix -= 1 }
        func splits(_ units: [UInt16], _ cut: Int) -> Bool {
            cut > 0 && cut < units.count && UTF16.isTrailSurrogate(units[cut]) && UTF16.isLeadSurrogate(units[cut - 1])
        }
        while suffix > 0, splits(old, old.count - suffix) || splits(new, new.count - suffix) { suffix -= 1 }
        return ComposeReplacement(range: ComposeTextRange(location: prefix, length: old.count - prefix - suffix),
                                  text: String(decoding: new[prefix..<(new.count - suffix)], as: UTF16.self))
    }
}
