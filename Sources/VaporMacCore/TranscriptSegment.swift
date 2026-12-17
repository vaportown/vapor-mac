// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public enum TranscriptAction: String, Codable, Sendable {
    case cleanUp, summarize
}

extension String {
    /// A saved UTF-16 offset must fall between complete characters. Foundation
    /// can accept a range that begins at the second unit of a surrogate pair.
    func recordingRange(_ span: NSRange) -> Range<Index>? {
        let units = utf16
        guard span.location >= 0, span.length >= 0, span.location <= units.count,
              span.length <= units.count - span.location else { return nil }
        let start = units.index(units.startIndex, offsetBy: span.location)
        let end = units.index(start, offsetBy: span.length)
        guard let lower = start.samePosition(in: self), let upper = end.samePosition(in: self) else { return nil }
        return lower..<upper
    }
}

/// The document stays ordinary text. Only the local draft stores recording boundaries and
/// the original words for Restore. Offsets match the UTF-16 ranges in both native editors.
public struct TranscriptSegment: Equatable, Codable, Identifiable, Sendable {
    public let id: UUID
    public internal(set) var range: NSRange
    public internal(set) var action: TranscriptAction?
    var original: String?

    public func text(in document: String) -> String? {
        guard range.length > 0, let slice = document.recordingRange(range) else { return nil }
        return String(document[slice])
    }

    /// Keep a recording editable after a correction, but discard the old Restore target.
    /// An edit that straddles a boundary removes the affected annotation, never the writing.
    mutating func follow(_ edit: PromptTextEdit) -> Bool {
        if NSMaxRange(edit.old) <= range.location {
            range.location += edit.delta
        } else if edit.old.location < NSMaxRange(range) {
            guard range.location <= edit.old.location, NSMaxRange(range) >= NSMaxRange(edit.old) else { return false }
            range.length += edit.delta
            action = nil
            original = nil
        }
        return range.length > 0
    }
}

public struct TranscriptChange: Equatable, Sendable {
    public let id = UUID()
    public let completed = Date()
    public let range: NSRange
}

/// Use the editor's actual replacement when available. For changes from outside the
/// editor, compute the part of the edit that moves positions within the old text.
public struct PromptTextEdit: Sendable, Equatable {
    public let old: NSRange
    public let new: NSRange
    public var delta: Int { new.length - old.length }
    public var reversed: Self { Self(old: new, new: old) }

    private init(old: NSRange, new: NSRange) {
        self.old = old
        self.new = new
    }

    public static func replacing(_ range: NSRange, in text: String, with words: String) -> String? {
        guard let span = text.recordingRange(range) else { return nil }
        return text.replacingCharacters(in: span, with: words)
    }

    /// Return one replacement that reproduces the entire change, even when text
    /// wraps the previous draft or a keyboard adds a combining mark to a letter.
    public static func characterEdit(from a: String, to b: String, replacing hint: NSRange?) -> Self {
        let edit = Self(from: a, to: b, replacing: hint ?? NSRange(location: NSNotFound, length: 0))
        if a.recordingRange(edit.old) != nil, b.recordingRange(edit.new) != nil { return edit }
        var before = a[...], after = b[...]
        // The last character in the verified prefix may absorb a combining
        // mark. Resume at its start only if both strings share that boundary.
        if edit.old.location > 0, let prefix = a.recordingRange(NSRange(location: 0, length: edit.old.location)) {
            let start = a.index(before: prefix.upperBound)
            let offset = start.utf16Offset(in: a)
            if let other = b.recordingRange(NSRange(location: offset, length: 0)) {
                before = a[start...]
                after = b[other.lowerBound...]
            }
        }
        while let left = before.first, let right = after.first, String(left).utf8.elementsEqual(String(right).utf8) {
            before.removeFirst()
            after.removeFirst()
        }
        while let left = before.last, let right = after.last, String(left).utf8.elementsEqual(String(right).utf8) {
            before.removeLast()
            after.removeLast()
        }
        return Self(old: NSRange(before.startIndex..<before.endIndex, in: a),
                    new: NSRange(after.startIndex..<after.endIndex, in: b))
    }

    /// Count the matching UTF-16 units at either end if storage permits.
    static func contiguousEdges(_ a: String, _ b: String) -> (Int, Int)? {
        guard a.isContiguousUTF8, b.isContiguousUTF8 else { return SessionIdentity.foundationUTF16Edges(a, b) }
        // Compare complete scalars first. Two different scalars can also share
        // one UTF-16 surrogate, so finish each edge with a unit check.
        var source = a, target = b
        var prefix = 0, suffix = 0
        source.withUTF8 { x in
            target.withUTF8 { y in
                let count = min(x.count, y.count)
                while prefix < count, x[prefix] == y[prefix] { prefix += 1 }
                // A shared partial byte sequence cannot contribute a whole scalar.
                while prefix > 0, prefix < x.count, x[prefix] & 0xc0 == 0x80 { prefix -= 1 }
                while suffix < count, x[x.count - suffix - 1] == y[y.count - suffix - 1] { suffix += 1 }
                while suffix > 0, x[x.count - suffix] & 0xc0 == 0x80 { suffix -= 1 }
            }
        }
        let left = a.utf8.index(a.startIndex, offsetBy: prefix)
        let right = a.utf8.index(a.endIndex, offsetBy: -suffix)
        var start = a[..<left].utf16.count, end = a[right...].utf16.count
        let otherLeft = b.utf8.index(b.startIndex, offsetBy: prefix)
        let otherRight = b.utf8.index(b.endIndex, offsetBy: -suffix)
        if left < a.endIndex, otherLeft < b.endIndex, a.utf16[left] == b.utf16[otherLeft] { start += 1 }
        if right > a.startIndex, otherRight > b.startIndex,
           a.utf16[a.utf16.index(before: right)] == b.utf16[b.utf16.index(before: otherRight)] { end += 1 }
        return (start, end)
    }

    public init(from a: String, to b: String, replacing hint: NSRange? = nil) {
        let before = a.utf16, after = b.utf16
        let m = before.count, n = after.count
        if let hint, hint.location == 0, hint.length == m {
            old = hint
            new = NSRange(location: 0, length: n)
            return
        }
        let edges = Self.contiguousEdges(a, b)
        if let hint, hint.location >= 0, hint.length >= 0, hint.location <= m,
           hint.length <= m - hint.location, hint.length + n >= m {
            // Repeated text can have overlapping common edges. Respect the
            // editor's offsets when both unaffected parts fit.
            let left = hint.location, right = m - NSMaxRange(hint)
            let matches: Bool
            if let (prefix, suffix) = edges {
                matches = left <= prefix && right <= suffix
            } else {
                matches = before.prefix(left).elementsEqual(after.prefix(left))
                    && before.suffix(right).elementsEqual(after.suffix(right))
            }
            if matches {
                old = hint
                new = NSRange(location: left, length: hint.length + n - m)
                return
            }
        }
        var start = 0, end = 0
        if let (prefix, suffix) = edges {
            start = prefix
            end = min(suffix, min(m, n) - start)
        } else {
            // Preserve native UTF-16 traversal for bridged editor strings.
            for (left, right) in zip(before, after) {
                guard left == right else { break }
                start += 1
            }
            for (left, right) in zip(before.reversed(), after.reversed()) {
                guard start + end < min(m, n), left == right else { break }
                end += 1
            }
        }
        // A transform can wrap the entire document in one operation. Only a unique,
        // byte-identical document is an anchor. The suffix moves none of its ranges.
        if hint == nil, m > 0, n > m, start + end < m,
           let match = b.range(of: a, options: .literal),
           match == b.range(of: a, options: [.literal, .backwards]),
           b[match].utf8.elementsEqual(a.utf8) {
            old = NSRange(location: 0, length: 0)
            new = NSRange(location: 0, length: b[..<match.lowerBound].utf16.count)
            return
        }
        old = NSRange(location: start, length: m - start - end)
        new = NSRange(location: start, length: n - start - end)
    }

    public func moves(_ selection: NSRange) -> NSRange {
        func move(_ point: Int) -> Int {
            if point < old.location { return point }
            if point >= NSMaxRange(old) { return point + delta }
            return point == old.location ? point : NSMaxRange(new)
        }
        let start = move(selection.location)
        let end = NSMaxRange(selection) == old.location && selection.length > 0 ? old.location : move(NSMaxRange(selection))
        return NSRange(location: start, length: max(0, end - start))
    }
}

extension PromptDraftBody {
    mutating func checkRecordingRanges() {
        guard let segments else { return }
        var end = 0
        var seen = Set<UUID>()
        let valid = segments.filter {
            guard $0.range.location >= end, $0.text(in: text) != nil, seen.insert($0.id).inserted else { return false }
            end = NSMaxRange($0.range)
            return true
        }
        self.segments = valid.isEmpty ? nil : valid
    }

    /// A cumulative speech update adds a suffix. A hand-written gap breaks the stream into
    /// two segments so a later summary cannot take the words typed between the two.
    mutating func insertRecording(_ take: UUID, edit: PromptTextEdit, into segments: inout [TranscriptSegment]) {
        guard let added = text.recordingRange(edit.new) else { return }
        func words(_ slice: Substring) -> NSRange? {
            guard let first = slice.firstIndex(where: { !$0.isWhitespace }),
                  let last = slice.lastIndex(where: { !$0.isWhitespace }) else { return nil }
            return NSRange(first...last, in: text)
        }
        guard let range = words(text[added]) else { return }
        // A new take owns the entire replacement, including when the selection
        // starts or ends at the exact boundary of the previous recording.
        if let containing = segments.firstIndex(where: { $0.range.location <= edit.new.location && NSMaxRange($0.range) >= NSMaxRange(edit.new) }),
           let prior = text.recordingRange(segments[containing].range) {
            segments.remove(at: containing)
            for slice in [text[prior.lowerBound..<added.lowerBound], text[added.upperBound..<prior.upperBound]] {
                if let part = words(slice) { segments.append(TranscriptSegment(id: UUID(), range: part)) }
            }
        }
        if let index = segments.lastIndex(where: { $0.id == take }) {
            if NSMaxRange(segments[index].range) == edit.old.location, segments[index].action == nil {
                segments[index].range.length = NSMaxRange(range) - segments[index].range.location
                return
            }
            // Further fragments use the take's ID. Retire the earlier part under its own ID.
            let prior = segments[index]
            segments[index] = TranscriptSegment(id: UUID(), range: prior.range, action: prior.action, original: prior.original)
        }
        segments.append(TranscriptSegment(id: take, range: range))
        segments.sort { $0.range.location < $1.range.location }
    }
}
