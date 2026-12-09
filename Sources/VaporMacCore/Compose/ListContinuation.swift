// What Return, Tab, and Shift-Tab do in a list or a block quote, as pure edits of the text.
//
// - Return in an item with text continues the list: a new item with the same bullet, the next
//   number, or an unchecked box, and the text after the caret moves into it. Following items
//   numbered in sequence after this one are renumbered by one.
// - Return in an empty item ends the list: the empty item's marker is removed.
// - Tab nests an item under the item before it; Shift-Tab moves it out one level.
//
// Edits change only markup (markers, numbers, and indentation) and insert a line feed; the
// person's text is never changed. Nil means the key is not the list's: the editor does what it
// does elsewhere.

public enum ListKey: Sendable, Equatable {
    case `return`
    case tab
    case shiftTab
}

/// An edit made by a list key: its replacements, in the coordinates of the text before the
/// edit, applied together as one undo step, and the selection after it.
public struct ListEdit: Sendable, Equatable {
    public var replacements: [ComposeReplacement]
    public var selection: ComposeTextRange

    public func apply(to text: String) -> String { ComposeReplacement.apply(replacements, to: text) }
}

public enum ListContinuation {
    public static func edit(text: String, selection: ComposeTextRange, key: ListKey) -> ListEdit? {
        guard selection.length == 0 else { return nil }
        let units = Array(text.utf16)
        let caret = selection.location
        guard caret <= units.count else { return nil }
        let lines = ComposeUnits.lines(units)
        // The caret's line, and the state each line starts in, to skip fenced blocks.
        var starts: [Int] = []
        var states: [MarkdownLineState] = []
        var state = MarkdownLineState.start
        var caretLine = 0
        var offset = 0
        for (number, line) in lines.enumerated() {
            starts.append(offset)
            states.append(state)
            if caret >= offset, caret <= offset + line.count { caretLine = number }
            state = MarkdownLineStyler.style(line, state: state).1
            offset += line.count + 1
        }
        guard !states[caretLine].inFence else { return nil }
        let line = Array(lines[caretLine])[...]
        let lineStart = starts[caretLine]
        let prefix = MarkdownLinePrefix.parse(line)
        let column = caret - lineStart
        switch key {
        case .return:
            return continueLine(line, prefix: prefix, lineStart: lineStart, column: column, lines: lines,
                                starts: starts, states: states, lineNumber: caretLine)
        case .tab, .shiftTab:
            guard prefix.marker != nil else { return nil }
            return indent(line, prefix: prefix, lineStart: lineStart, caret: caret, outdent: key == .shiftTab,
                          lines: lines, states: states, lineNumber: caretLine)
        }
    }

    private static func continueLine(_ line: ArraySlice<UInt16>, prefix: MarkdownLinePrefix, lineStart: Int,
                                     column: Int, lines: [ArraySlice<UInt16>], starts: [Int],
                                     states: [MarkdownLineState], lineNumber: Int) -> ListEdit? {
        guard prefix.marker != nil || !prefix.quoteMarkers.isEmpty else { return nil }
        let contentStart = prefix.marker == nil ? prefix.quoteEnd : prefix.contentStart
        guard column >= contentStart else { return nil }
        let content = line[min(contentStart, line.count)...]
        if content.allSatisfy(ComposeUnits.isWhitespace) {
            // An empty item or quote line: remove its marker and end the list or quote.
            let removeFrom = prefix.marker == nil ? 0 : prefix.quoteEnd
            let range = ComposeTextRange(location: lineStart + removeFrom, length: line.count - removeFrom)
            return ListEdit(replacements: [ComposeReplacement(range: range, text: "")],
                            selection: ComposeTextRange(location: lineStart + removeFrom))
        }
        var inserted = Array(line[..<prefix.quoteEnd])
        var renumbered: [ComposeReplacement] = []
        if let marker = prefix.marker {
            inserted += line[prefix.quoteEnd..<prefix.indentEnd]
            switch marker {
            case .bullet(let bullet):
                inserted.append(bullet)
            case .ordered(let number, let digits, let delimiter):
                inserted += Array(numberText(number + 1, width: digits, padded: line[prefix.indentEnd] == 0x30).utf16)
                inserted.append(delimiter)
                renumbered = renumber(after: lineNumber, from: number + 1, prefix: prefix, lines: lines,
                                      starts: starts, states: states)
            }
            let markerEnd = prefix.markerEnd
            let spacingEnd = prefix.checkbox?.range.lowerBound ?? prefix.contentStart
            var spacing = Array(line[markerEnd..<min(spacingEnd, line.count)])
            if spacing.isEmpty { spacing = [ComposeUnits.space] }
            inserted += spacing
            if let box = prefix.checkbox {
                inserted += [0x5B, ComposeUnits.space, 0x5D]
                let after = Array(line[box.range.upperBound..<prefix.contentStart])
                inserted += after.isEmpty ? [ComposeUnits.space] : after
            }
        }
        let caret = lineStart + column
        let text = [ComposeUnits.lineFeed] + inserted
        let insertion = ComposeReplacement(range: ComposeTextRange(location: caret), text: String(decoding: text, as: UTF16.self))
        return ListEdit(replacements: [insertion] + renumbered,
                        selection: ComposeTextRange(location: caret + text.count))
    }

    /// The items after `lineNumber` at the same depth, numbered `from`, `from + 1`, and so on,
    /// renumbered one higher. Stops at the first item out of sequence or the end of the list.
    private static func renumber(after lineNumber: Int, from: Int, prefix: MarkdownLinePrefix,
                                 lines: [ArraySlice<UInt16>], starts: [Int],
                                 states: [MarkdownLineState]) -> [ComposeReplacement] {
        guard case .ordered(_, _, let delimiter) = prefix.marker else { return [] }
        var result: [ComposeReplacement] = []
        var expected = from
        for number in (lineNumber + 1)..<lines.count {
            guard !states[number].inFence else { break }
            let line = lines[number]
            let other = MarkdownLinePrefix.parse(line)
            if line.allSatisfy(ComposeUnits.isWhitespace) { continue }
            if other.quoteMarkers.count != prefix.quoteMarkers.count { break }
            if other.indentColumns > prefix.indentColumns { continue }
            guard other.indentColumns == prefix.indentColumns,
                  case .ordered(let value, let digits, let otherDelimiter) = other.marker,
                  otherDelimiter == delimiter, value == expected else { break }
            let start = starts[number] + other.indentEnd
            let padded = line[line.startIndex + other.indentEnd] == 0x30
            result.append(ComposeReplacement(range: ComposeTextRange(location: start, length: digits),
                                             text: numberText(value + 1, width: digits, padded: padded)))
            expected += 1
        }
        return result
    }

    private static func numberText(_ number: Int, width: Int, padded: Bool) -> String {
        let digits = String(min(number, 999_999_999))
        guard padded, digits.count < width else { return digits }
        return String(repeating: "0", count: width - digits.count) + digits
    }

    private static func indent(_ line: ArraySlice<UInt16>, prefix: MarkdownLinePrefix, lineStart: Int, caret: Int,
                               outdent: Bool, lines: [ArraySlice<UInt16>], states: [MarkdownLineState],
                               lineNumber: Int) -> ListEdit {
        // The items above, at this quote depth, until the list ends.
        var sibling: MarkdownLinePrefix?
        var parent: MarkdownLinePrefix?
        var number = lineNumber - 1
        while number >= 0, sibling == nil, parent == nil {
            defer { number -= 1 }
            if states[number].inFence { continue }
            let other = MarkdownLinePrefix.parse(lines[number])
            if lines[number].allSatisfy(ComposeUnits.isWhitespace) { continue }
            if other.quoteMarkers.count != prefix.quoteMarkers.count { break }
            guard other.marker != nil else {
                if other.indentColumns == 0 && states[number].afterBlank { break }
                continue
            }
            if other.indentColumns == prefix.indentColumns { sibling = other }
            if other.indentColumns < prefix.indentColumns { parent = other }
        }
        let target: Int
        if outdent {
            target = parent?.indentColumns ?? 0
        } else {
            target = sibling?.contentColumn ?? prefix.indentColumns
        }
        guard target != prefix.indentColumns else { return ListEdit(replacements: [], selection: ComposeTextRange(location: caret)) }
        // Columns after each character of the indentation.
        let indentation = line[(line.startIndex + prefix.quoteEnd)..<(line.startIndex + prefix.indentEnd)]
        var columns = [0]
        for unit in indentation {
            let previous = columns.last ?? 0
            columns.append(unit == ComposeUnits.tab ? (previous / 4 + 1) * 4 : previous + 1)
        }
        let keep = columns.lastIndex { $0 <= target } ?? 0
        let removeStart = lineStart + prefix.quoteEnd + keep
        let removed = prefix.indentEnd - prefix.quoteEnd - keep
        let added = target - columns[keep]
        let replacement = ComposeReplacement(range: ComposeTextRange(location: removeStart, length: removed),
                                             text: String(repeating: " ", count: max(0, added)))
        let shift = max(0, added) - removed
        let selection = caret >= removeStart + removed ? caret + shift : min(caret, removeStart + max(0, added))
        return ListEdit(replacements: [replacement], selection: ComposeTextRange(location: max(lineStart, selection)))
    }
}
