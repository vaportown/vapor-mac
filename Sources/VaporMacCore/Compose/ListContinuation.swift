// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// What Return, Tab, and Shift-Tab do in a list or a block quote, as pure edits of the text.
//
// - Return in an item with text continues the list: a new item with the same bullet, the next
//   number, or an unchecked box, and the text after the caret moves into it. Following items
//   numbered in sequence after this one are renumbered by one.
// - Return in an empty nested item moves it out one level; in an empty top-level item it ends
//   the list by removing the marker.
// - Tab nests an item under the item before it; Shift-Tab moves it out one level.
//
// Edits only add or remove list markup (quote markers, indentation, bullets, numbers, and
// checkboxes) and add a line ending; no other character is removed or moved. A line that only
// looks like a marker (`1984.` after a sentence, `-` under a title) is text, and its keys are
// the editor's. Nil means the key is not the list's: the editor does what it does elsewhere.

public enum ListKey: Sendable, Equatable {
    case `return`
    case tab
    case shiftTab
}

/// An edit made by a list key: its replacements (at least one), in the coordinates of the text
/// before the edit, applied together as one undo step (`ComposerDocument.apply(_:)` takes it
/// as one batch), and the selection after it.
public struct ListEdit: Sendable, Equatable {
    public var replacements: [ComposeReplacement]
    public var selection: ComposeTextRange

    public func apply(to text: String) -> String { ComposeReplacement.apply(replacements, to: text) }
}

/// One line as the list keys read it.
struct ListLine {
    var text: ArraySlice<UInt16>
    var terminator: [UInt16]
    var state: MarkdownLineState
    var style: MarkdownLineStyle

    var isItem: Bool {
        [.bulletItem, .orderedItem, .checkboxItem].contains(style.block)
    }
}

extension MarkdownStyledText {
    var listLines: [ListLine] {
        lines.map { ListLine(text: $0.text[...], terminator: $0.terminator, state: $0.state, style: $0.style) }
    }
}

public enum ListContinuation {
    /// The edit for `key` in a plain text.
    public static func edit(text: String, selection: ComposeTextRange, key: ListKey) -> ListEdit? {
        edit(lines: MarkdownStyledText(text).listLines, selection: selection, key: key)
    }

    /// The edit for `key` in a document's editing text, read from the document's lines.
    public static func edit(document: ComposerDocument, selection: ComposeTextRange, key: ListKey) -> ListEdit? {
        edit(lines: document.listLines, selection: selection, key: key)
    }

    static func edit(lines: [ListLine], selection: ComposeTextRange, key: ListKey) -> ListEdit? {
        guard selection.length == 0 else { return nil }
        let caret = selection.location
        var lineStart = 0
        var number = -1
        for (index, line) in lines.enumerated() {
            if caret >= lineStart, caret <= lineStart + line.text.count { number = index; break }
            lineStart += line.text.count + line.terminator.count
        }
        guard number >= 0 else { return nil }
        let line = lines[number]
        guard !line.state.inFence, line.style.block != .code, line.style.block != .fenceClose,
              line.style.block != .fenceOpen else { return nil }
        let text = Array(line.text)[...]
        let prefix = MarkdownLinePrefix.parse(text)
        let column = caret - lineStart
        switch key {
        case .return:
            return continueLine(text, prefix: prefix, lineStart: lineStart, column: column, lines: lines, number: number)
        case .tab, .shiftTab:
            guard line.isItem else { return nil }
            return indent(text, prefix: prefix, lineStart: lineStart, caret: caret, outdent: key == .shiftTab,
                          lines: lines, number: number)
        }
    }

    private static func continueLine(_ line: ArraySlice<UInt16>, prefix: MarkdownLinePrefix, lineStart: Int,
                                     column: Int, lines: [ListLine], number: Int) -> ListEdit? {
        let isItem = lines[number].isItem
        guard isItem || !prefix.quoteMarkers.isEmpty else { return nil }
        let marker = isItem ? prefix.marker : nil
        let contentStart = isItem ? prefix.contentStart : prefix.quoteEnd
        guard column >= contentStart else { return nil }
        let content = line[min(contentStart, line.count)...]
        if content.allSatisfy(ComposeUnits.isWhitespace) {
            guard isItem else {
                // An empty quote line: remove its markers and end the quote.
                let range = ComposeTextRange(location: lineStart, length: line.count)
                return ListEdit(replacements: [ComposeReplacement(range: range, text: "")],
                                selection: ComposeTextRange(location: lineStart))
            }
            if lines[number].style.level > 0 {
                // An empty nested item moves out one level.
                return indent(line, prefix: prefix, lineStart: lineStart, caret: lineStart + column, outdent: true,
                              lines: lines, number: number)
            }
            // A number is removed only when it is 1 or follows the item before it: `1984.` stays.
            if case .ordered(let value, _, _)? = marker, value != 1 {
                guard case .ordered(let previous, _, _)? = neighbours(of: number, prefix: prefix, lines: lines).sibling?.marker,
                      value == previous + 1 else { return nil }
            }
            let range = ComposeTextRange(location: lineStart + prefix.quoteEnd, length: line.count - prefix.quoteEnd)
            return ListEdit(replacements: [ComposeReplacement(range: range, text: "")],
                            selection: ComposeTextRange(location: lineStart + prefix.quoteEnd))
        }
        var inserted = lineEnding(lines, number) + Array(line[..<prefix.quoteEnd])
        var renumbered: [ComposeReplacement] = []
        if let marker {
            inserted += line[prefix.quoteEnd..<prefix.indentEnd]
            switch marker {
            case .bullet(let bullet):
                inserted.append(bullet)
            case .ordered(let value, let digits, let delimiter):
                inserted += Array(numberText(value + 1, width: digits, padded: line[prefix.indentEnd] == 0x30).utf16)
                inserted.append(delimiter)
                renumbered = renumber(after: number, from: value + 1, prefix: prefix, lineStart: lineStart, lines: lines)
            }
            let spacingEnd = prefix.checkbox?.range.lowerBound ?? prefix.contentStart
            var spacing = Array(line[prefix.markerEnd..<min(spacingEnd, line.count)])
            if spacing.isEmpty { spacing = [ComposeUnits.space] }
            inserted += spacing
            if let box = prefix.checkbox {
                inserted += [0x5B, ComposeUnits.space, 0x5D]
                let after = Array(line[box.range.upperBound..<prefix.contentStart])
                inserted += after.isEmpty ? [ComposeUnits.space] : after
            }
        }
        let caret = lineStart + column
        let insertion = ComposeReplacement(range: ComposeTextRange(location: caret),
                                           text: String(decoding: inserted, as: UTF16.self))
        return ListEdit(replacements: [insertion] + renumbered,
                        selection: ComposeTextRange(location: caret + inserted.count))
    }

    /// The ending for a new line: this line's, else the line before's, else a line feed.
    private static func lineEnding(_ lines: [ListLine], _ number: Int) -> [UInt16] {
        if !lines[number].terminator.isEmpty { return lines[number].terminator }
        if number > 0, !lines[number - 1].terminator.isEmpty { return lines[number - 1].terminator }
        return [ComposeUnits.lineFeed]
    }

    /// The items after `number` at the same depth, numbered `from`, `from + 1`, and so on,
    /// renumbered one higher. Stops at the first item out of sequence or the end of the list.
    private static func renumber(after number: Int, from: Int, prefix: MarkdownLinePrefix, lineStart: Int,
                                 lines: [ListLine]) -> [ComposeReplacement] {
        guard case .ordered(_, _, let delimiter) = prefix.marker else { return [] }
        var result: [ComposeReplacement] = []
        var expected = from
        var start = lineStart + lines[number].text.count + lines[number].terminator.count
        for index in (number + 1)..<lines.count {
            defer { start += lines[index].text.count + lines[index].terminator.count }
            let line = lines[index]
            guard !line.state.inFence else { break }
            if line.style.block == .blank { continue }
            let other = MarkdownLinePrefix.parse(line.text)
            if other.quoteMarkers.count != prefix.quoteMarkers.count { break }
            if other.indentColumns > prefix.indentColumns { continue }
            guard line.isItem, other.indentColumns == prefix.indentColumns,
                  case .ordered(let value, let digits, let otherDelimiter) = other.marker,
                  otherDelimiter == delimiter, value == expected else { break }
            let padded = line.text[line.text.startIndex + other.indentEnd] == 0x30
            result.append(ComposeReplacement(range: ComposeTextRange(location: start + other.indentEnd, length: digits),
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

    /// The nearest item above at the same indentation, and the nearest above with less, within
    /// the same list.
    private static func neighbours(of number: Int, prefix: MarkdownLinePrefix,
                                   lines: [ListLine]) -> (sibling: MarkdownLinePrefix?, parent: MarkdownLinePrefix?) {
        var index = number - 1
        while index >= 0 {
            defer { index -= 1 }
            let line = lines[index]
            if line.state.inFence || line.style.block == .blank { continue }
            let other = MarkdownLinePrefix.parse(line.text)
            if other.quoteMarkers.count != prefix.quoteMarkers.count { break }
            guard line.isItem else {
                if other.indentColumns == 0 && line.state.afterBlank { break }
                continue
            }
            if other.indentColumns == prefix.indentColumns { return (other, nil) }
            if other.indentColumns < prefix.indentColumns { return (nil, other) }
        }
        return (nil, nil)
    }

    private static func indent(_ line: ArraySlice<UInt16>, prefix: MarkdownLinePrefix, lineStart: Int, caret: Int,
                               outdent: Bool, lines: [ListLine], number: Int) -> ListEdit? {
        let (sibling, parent) = neighbours(of: number, prefix: prefix, lines: lines)
        let target = outdent ? (parent?.indentColumns ?? 0) : (sibling?.contentColumn ?? prefix.indentColumns)
        // Nothing to do: the key is the editor's, and no empty undo step is made.
        guard target != prefix.indentColumns else { return nil }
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
        let added = max(0, target - columns[keep])
        let replacement = ComposeReplacement(range: ComposeTextRange(location: removeStart, length: removed),
                                             text: String(repeating: " ", count: added))
        let selection = caret >= removeStart + removed ? caret + added - removed : min(caret, removeStart + added)
        return ListEdit(replacements: [replacement], selection: ComposeTextRange(location: max(lineStart, selection)))
    }
}
