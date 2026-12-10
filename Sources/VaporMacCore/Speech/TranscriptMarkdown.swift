// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// The Markdown form of a recording's transcript: YAML front matter for machines, then speaker
// turns headed `**Name** · 0:31`, each followed by its paragraphs. A prompt shows speakers
// only when two or more each hold 15 percent of the words; otherwise it is plain paragraphs
// with no times. A pause in the recording, or 2 s of silence between words, ends a
// paragraph. Where the app's going paused the recording, a note block says so, as a Markdown
// quote (`> Vapor quit unexpectedly at 14:02:11; recording paused.`); a paragraph never starts
// with `>` unescaped, so the note reads back apart from the words, and the composer's insertion
// leaves it out. The same document always renders to the same bytes.

/// A line the transcript shows between the words: where the app's going paused the recording.
public struct TranscriptNote: Sendable, Equatable {
    /// The speech time at which it stands.
    public var atMs: Int64
    /// The wall-clock milliseconds since 1970 of the pause.
    public var wallMs: Int64
    public var reason: RecordingPauseReason

    public init(atMs: Int64, wallMs: Int64, reason: RecordingPauseReason) {
        self.atMs = atMs
        self.wallMs = wallMs
        self.reason = reason
    }

    /// The note's words, with the time of day at `utcOffsetSeconds` from UTC; nil for a pause
    /// that gets no note.
    public func text(utcOffsetSeconds: Int) -> String? {
        let day = Int64(86_400)
        let seconds = ((wallMs / 1000 + Int64(utcOffsetSeconds)) % day + day) % day
        func two(_ value: Int64) -> String { value < 10 ? "0\(value)" : "\(value)" }
        let time = "\(two(seconds / 3600)):\(two(seconds % 3600 / 60)):\(two(seconds % 60))"
        switch reason {
        case .vaporQuitUnexpectedly: return "Vapor quit unexpectedly at \(time); recording paused."
        case .vaporQuit: return "Vapor quit at \(time); recording paused."
        case .serviceStopped: return "Vapor's speech service was stopped at \(time); recording paused."
        case .sessionSwitched: return "You switched to another user at \(time); recording paused."
        default: return nil
        }
    }

    /// The notes a manifest's entries give: one for each pause the app's going or a user switch
    /// caused, at the speech time of the pieces before it.
    public static func notes(in entries: [ManifestEntry]) -> [TranscriptNote] {
        var samples: Int64 = 0
        var rate: Int64 = 0
        var notes: [TranscriptNote] = []
        for entry in entries {
            switch entry {
            case .piece(_, let range, _, let pieceRate, _):
                samples = max(samples, Int64(range.to))
                rate = pieceRate
            case .begin(let header):
                if rate == 0 { rate = header.rate }
            case .event(.pause(let reason), let atMs) where [.vaporQuit, .vaporQuitUnexpectedly, .serviceStopped, .sessionSwitched].contains(reason):
                notes.append(TranscriptNote(atMs: rate > 0 ? samples * 1000 / rate : 0, wallMs: atMs, reason: reason))
            default:
                break
            }
        }
        return notes
    }
}

/// What a transcript renders from.
public struct TranscriptDocument: Sendable, Equatable {
    public var recordingId: String
    public var mode: RecordingMode
    /// Wall-clock milliseconds since 1970 when the recording began.
    public var startedAtMs: Int64
    /// Speech time: captured samples in milliseconds.
    public var speechMs: Int64
    /// The words, in time order, after the overlap merge.
    public var words: [SpokenWord]
    /// Speech milliseconds at which the recording paused.
    public var pausesMs: [Int64]
    /// Names the person gave speakers, by key. Others are "Speaker N" in order of first speech.
    public var speakerNames: [String: String]
    /// Changes the fixing pass made, if it ran.
    public var fixedChanges: Int?
    /// The person's title for the recording, if any.
    public var title: String?
    /// Notes between the words, by speech time.
    public var notes: [TranscriptNote]
    /// The offset from UTC of the time of day the notes show, so the same document always
    /// renders the same.
    public var utcOffsetSeconds: Int

    public init(recordingId: String, mode: RecordingMode, startedAtMs: Int64, speechMs: Int64, words: [SpokenWord],
                pausesMs: [Int64] = [], speakerNames: [String: String] = [:], fixedChanges: Int? = nil, title: String? = nil,
                notes: [TranscriptNote] = [], utcOffsetSeconds: Int = 0) {
        self.title = title
        self.notes = notes
        self.utcOffsetSeconds = utcOffsetSeconds
        self.recordingId = recordingId
        self.mode = mode
        self.startedAtMs = startedAtMs
        self.speechMs = speechMs
        self.words = words
        self.pausesMs = pausesMs
        self.speakerNames = speakerNames
        self.fixedChanges = fixedChanges
    }
}

public enum TranscriptMarkdown {
    /// A speaker turn as the Markdown shows it.
    public struct Turn: Sendable, Equatable {
        /// Nil when the transcript has no speaker lines.
        public var speaker: String?
        /// Seconds from the start, shown on the speaker line.
        public var atSeconds: Int64
        public var paragraphs: [String]
    }

    /// The layout a document renders to: the shown speakers in order of first speech, and the
    /// turns. Rendering writes it; `parse` reads it back.
    public struct Layout: Sendable, Equatable {
        public var speakers: [String]
        public var languages: [String]
        public var turns: [Turn]
        /// Notes, each before the paragraph of this index counted across all turns (the count
        /// of paragraphs puts it at the end).
        public var notes: [(beforeParagraph: Int, text: String)] = []

        public static func == (a: Layout, b: Layout) -> Bool {
            a.speakers == b.speakers && a.languages == b.languages && a.turns == b.turns
                && a.notes.map(\.beforeParagraph) == b.notes.map(\.beforeParagraph) && a.notes.map(\.text) == b.notes.map(\.text)
        }
    }

    /// The share of words a language needs to be listed: 5 percent.
    public static let languageShare = 0.05
    /// The share of words each of two speakers needs before a prompt shows speakers.
    public static let promptSpeakerShare = 0.15
    /// Silence between two words that ends a paragraph, in milliseconds.
    public static let paragraphSilenceMs: Int64 = 2000

    /// Whether `name` may be shown for a speaker. A name the generated labels could take
    /// ("Speaker 3") is refused, so two speakers never share a label; the speaker keeps its
    /// generated one.
    /// Characters that show nothing (zero-width spaces and joiners, and other default-ignorable
    /// code points) are ignored in that comparison, so "Speaker\u{200B} 2" is refused too.
    public static func acceptsName(_ name: String) -> Bool {
        let cleaned = clean(name)
        let visible = String(String.UnicodeScalarView(cleaned.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }))
        guard !visible.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let parts = visible.lowercased().split(separator: " ")
        return !(parts.count == 2 && parts[0] == "speaker" && parts[1].allSatisfy(\.isNumber))
    }

    public static func layout(_ document: TranscriptDocument) -> Layout {
        // A word with no speaker takes the speaker before it, or after it at the start.
        let firstKnown = document.words.first { $0.speaker != nil }?.speaker
        var keys: [String?] = []
        var current = firstKnown
        for word in document.words {
            if let speaker = word.speaker { current = speaker }
            keys.append(current)
        }
        var order: [String] = []
        for case let key? in keys where !order.contains(key) { order.append(key) }
        let names = Dictionary(uniqueKeysWithValues: order.enumerated().map { index, key in
            (key, document.speakerNames[key].flatMap { acceptsName($0) ? clean($0) : nil } ?? "Speaker \(index + 1)")
        })
        let showsSpeakers: Bool
        if document.mode == .meeting {
            showsSpeakers = !order.isEmpty
        } else {
            var counts: [String: Int] = [:]
            for case let key? in keys { counts[key, default: 0] += 1 }
            let total = Double(keys.count)
            showsSpeakers = counts.values.filter { Double($0) >= promptSpeakerShare * total }.count >= 2
        }

        let pauses = document.pausesMs.sorted()
        let notes = document.notes.sorted { $0.atMs < $1.atMs }.compactMap { note in
            note.text(utcOffsetSeconds: document.utcOffsetSeconds).map { (atMs: note.atMs, text: $0) }
        }
        var placed: [(beforeParagraph: Int, text: String)] = []
        var paragraphsSoFar = 0
        var turns: [Turn] = []
        var paragraph: [String] = []
        var lastKey: String?? = nil
        var lastPauses = -1
        var lastEndMs: Int64?
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            turns[turns.count - 1].paragraphs.append(paragraph.joined(separator: " "))
            paragraph = []
            paragraphsSoFar += 1
        }
        for (word, key) in zip(document.words, keys) {
            let text = clean(word.text)
            if text.isEmpty { continue }
            // A note ends the paragraph before it and stands before the next.
            while placed.count < notes.count, notes[placed.count].atMs <= word.startMs {
                flushParagraph()
                placed.append((paragraphsSoFar, notes[placed.count].text))
            }
            let pausesBefore = pauses.prefix { $0 <= word.startMs }.count
            let newTurn = turns.isEmpty || (showsSpeakers && lastKey != .some(key))
            if newTurn {
                flushParagraph()
                turns.append(Turn(speaker: showsSpeakers ? key.flatMap { names[$0] } ?? "Speaker 1" : nil,
                                  atSeconds: max(0, word.startMs) / 1000, paragraphs: []))
            } else if pausesBefore != lastPauses || lastEndMs.map({ word.startMs - $0 >= paragraphSilenceMs }) == true {
                flushParagraph()
            }
            paragraph.append(text)
            lastKey = .some(key)
            lastPauses = pausesBefore
            lastEndMs = word.endMs
        }
        flushParagraph()
        while placed.count < notes.count { placed.append((paragraphsSoFar, notes[placed.count].text)) }
        if !showsSpeakers, turns.count == 1 { turns[0].atSeconds = 0 }
        return Layout(speakers: showsSpeakers ? order.compactMap { names[$0] } : [],
                      languages: languages(document.words), turns: turns, notes: placed)
    }

    /// Languages with at least `languageShare` of the words, most words first.
    public static func languages(_ words: [SpokenWord]) -> [String] {
        var counts: [String: Int] = [:]
        for word in words { if let language = word.language { counts[language, default: 0] += 1 } }
        let total = counts.values.reduce(0, +)
        return counts.filter { Double($0.value) >= languageShare * Double(total) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map(\.key)
    }

    /// `transcript.md`: front matter, then the body.
    public static func render(_ document: TranscriptDocument) -> String {
        let layout = layout(document)
        var lines = ["---", "recording: \(yaml(document.recordingId))"]
        if let title = document.title.map(clean), !title.isEmpty { lines.append("title: \(yaml(title))") }
        lines += ["mode: \(document.mode.rawValue)", "started: \(iso8601(document.startedAtMs))",
                  "duration: \(yaml(clock(seconds: document.speechMs / 1000)))"]
        if !layout.languages.isEmpty { lines.append("languages: [\(layout.languages.map { yaml(clean($0)) }.joined(separator: ", "))]") }
        if !layout.speakers.isEmpty { lines.append("speakers: [\(layout.speakers.map(yaml).joined(separator: ", "))]") }
        if let fixed = document.fixedChanges, fixed > 0 {
            lines.append("fixed: \(fixed) change\(fixed == 1 ? "" : "s") (show changes in Vapor)")
        }
        lines.append("---")
        let body = renderBody(layout)
        return lines.joined(separator: "\n") + "\n" + (body.isEmpty ? "" : "\n" + body)
    }

    /// The Markdown body of `transcript.md`, without front matter.
    public static func renderMarkdownBody(_ document: TranscriptDocument) -> String {
        renderBody(layout(document))
    }

    /// What the composer inserts: the same turns and words as plain text, not escaped at
    /// all, since the composer is not a Markdown renderer and a person reads it as written.
    /// A speaker line is `Name · 0:31`. The words are the spoken text with only control and
    /// bidirectional formatting characters removed and runs of white space made one space.
    public static func renderInsertion(_ document: TranscriptDocument) -> String {
        var blocks: [String] = []
        for turn in layout(document).turns {
            if let speaker = turn.speaker, let first = turn.paragraphs.first {
                blocks.append("\(speaker) · \(clock(seconds: turn.atSeconds))\n\(first)")
                blocks.append(contentsOf: turn.paragraphs.dropFirst())
            } else {
                blocks.append(contentsOf: turn.paragraphs)
            }
        }
        return blocks.isEmpty ? "" : blocks.joined(separator: "\n\n") + "\n"
    }

    static func renderBody(_ layout: Layout) -> String {
        var blocks: [String] = []
        var paragraphIndex = 0
        var notes = layout.notes[...]
        func notesBefore(_ index: Int) {
            while let note = notes.first, note.beforeParagraph <= index {
                blocks.append(noteBlock(note.text))
                notes = notes.dropFirst()
            }
        }
        for turn in layout.turns {
            var block: [String] = []
            if let speaker = turn.speaker {
                block.append("**\(escapeName(speaker))** · \(clock(seconds: turn.atSeconds))")
            }
            let paragraphs = turn.paragraphs.map(escape)
            if turn.speaker != nil, let first = paragraphs.first {
                notesBefore(paragraphIndex)
                blocks.append((block + [first]).joined(separator: "\n"))
                paragraphIndex += 1
                for paragraph in paragraphs.dropFirst() {
                    notesBefore(paragraphIndex)
                    blocks.append(paragraph)
                    paragraphIndex += 1
                }
            } else {
                for paragraph in paragraphs {
                    notesBefore(paragraphIndex)
                    blocks.append(paragraph)
                    paragraphIndex += 1
                }
            }
        }
        notesBefore(Int.max)
        return blocks.isEmpty ? "" : blocks.joined(separator: "\n\n") + "\n"
    }

    /// A note as a Markdown quote. Its words are this file's own, never spoken text.
    static func noteBlock(_ text: String) -> String { "> " + text }

    /// The notes of a rendered body, in order.
    public static func parseNotes(_ body: String) -> [String] {
        body.components(separatedBy: "\n\n").compactMap { block in
            block.hasPrefix("> ") ? String(block.dropFirst(2)).trimmingCharacters(in: .newlines) : nil
        }
    }

    /// Reads a rendered body back into turns. Paragraphs that follow a turn's speaker line
    /// belong to it until the next speaker line.
    public static func parseBody(_ body: String, hasSpeakers: Bool) -> [Turn] {
        var turns: [Turn] = []
        // A note is not a paragraph: a paragraph never starts with an unescaped `>`.
        for block in body.components(separatedBy: "\n\n") where !block.isEmpty && !block.hasPrefix("> ") {
            var lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.last == "" { lines.removeLast() }
            if hasSpeakers, let header = lines.first, let (name, seconds) = speakerLine(header) {
                turns.append(Turn(speaker: name, atSeconds: seconds, paragraphs: []))
                lines.removeFirst()
            } else if turns.isEmpty {
                turns.append(Turn(speaker: nil, atSeconds: 0, paragraphs: []))
            }
            if !lines.isEmpty { turns[turns.count - 1].paragraphs.append(unescape(lines.joined(separator: "\n"))) }
        }
        return turns
    }

    // MARK: Pieces

    /// `0:04`, `12:31`, then `1:02:13` past the first hour.
    public static func clock(seconds: Int64) -> String {
        let total = max(0, seconds)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        func two(_ value: Int64) -> String { value < 10 ? "0\(value)" : "\(value)" }
        return h > 0 ? "\(h):\(two(m)):\(two(s))" : "\(m):\(two(s))"
    }

    /// `2026-12-08T21:04:11Z`, computed without a calendar so every platform agrees.
    public static func iso8601(_ ms: Int64) -> String {
        let seconds = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
        let secondOfDay = seconds - days * 86_400
        // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        func pad(_ value: Int64, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(secondOfDay / 3600, 2)):\(pad(secondOfDay % 3600 / 60, 2)):\(pad(secondOfDay % 60, 2))Z"
    }

    /// Text as one line: control characters, C1 controls, bidirectional marks, overrides, and
    /// isolates, and noncharacters (U+FFFE, U+FFFF, and the like) removed, runs of white
    /// space made one space.
    static func clean(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: return true  // white space, collapsed below
            case 0x00..<0x20, 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return false
            case 0xFDD0...0xFDEF: return false  // noncharacters, which YAML does not allow
            default: return scalar.value & 0xFFFE != 0xFFFE
            }
        }
        return String(String.UnicodeScalarView(kept)).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// YAML 1.1 and 1.2 words a plain scalar would turn into a boolean or null.
    private static let yamlKeywords: Set<String> = ["y", "n", "yes", "no", "true", "false", "on", "off", "null"]

    /// A front matter value, valid YAML in a block mapping or a flow sequence: plain when it
    /// is letters, digits, spaces, and `_ . ' -`, starts with a letter, does not end in a
    /// space or `.`, and is not a YAML keyword; otherwise double-quoted with `\\`, `\"`, and
    /// `\uXXXX` or `\UXXXXXXXX` escapes (also for characters that show nothing, so a reader
    /// sees them). A plain value can therefore never be a number, date, or boolean.
    static func yaml(_ value: String) -> String {
        let scalars = value.unicodeScalars
        let plain = scalars.first.map { $0.properties.isAlphabetic } == true
            && scalars.allSatisfy { $0.properties.isAlphabetic || ("0"..."9").contains($0) || " _.'-".unicodeScalars.contains($0) }
            && !value.hasSuffix(" ") && !value.hasSuffix(".") && !yamlKeywords.contains(value.lowercased())
        guard !plain else { return value }
        var out = "\""
        for scalar in scalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            default:
                if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || scalar.properties.isDefaultIgnorableCodePoint {
                    let hex = String(scalar.value, radix: 16)
                    let width = scalar.value > 0xFFFF ? 8 : 4
                    out += (width == 8 ? "\\U" : "\\u") + String(repeating: "0", count: width - hex.count) + hex
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// Characters a renderer could read as structure inside a speaker's name. A name is
    /// short, so each of them is escaped wherever it is.
    static let escapedInNames: Set<Character> = ["\\", "*", "_", "`", "[", "]", "<", ">", "!", "&", "~", "|", "@", "$", "%", "=", "#", ":"]

    /// A name inside `**…**` on a speaker line: every character of `escapedInNames`
    /// escaped.
    static func escapeName(_ name: String) -> String {
        var out = ""
        for character in name {
            if escapedInNames.contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    /// The escaping rule for a paragraph of spoken text in `transcript.md`. A backslash goes
    /// only where a construct could start, so most text is stored as said:
    ///
    /// - before `\` when ASCII punctuation follows it or it ends the text;
    /// - at the start of the paragraph, before `#`, `-`, `+`, `=`, `>`, `*`, `|`, or `:`
    ///   (headings, lists, rules, quotes, tables), and before the `.` or `)` after leading
    ///   digits (an ordered list);
    /// - before every `*`, `` ` ``, `~`, or `$` when the paragraph has two or more of it,
    ///   and before every `_` that is not between two letters or digits when it has two or
    ///   more such (emphasis, code and fences, strikethrough, math: one alone cannot pair);
    /// - before every `[` and `]` when the paragraph has both (links, images, footnotes,
    ///   reference definitions, wiki links);
    /// - before `<` followed by an ASCII letter, `/`, `!`, or `?` (HTML, comments, autolinks);
    /// - before `&` that begins an entity or a numeric character reference;
    /// - before `@` between an e-mail address's characters, the `:` of `://`, and the `.`
    ///   of `www.` at a word's start (autolinks);
    /// - before a `%` or `=` next to another of itself (`%%` comments, `==` highlights).
    ///
    /// So `R&D`, `5 > 3`, `Q&A`, a single `*`, and `!` stay as written. CommonMark lets any
    /// ASCII punctuation be escaped this way, so the escaped text shows unchanged.
    static func escape(_ text: String) -> String {
        let characters = Array(text)
        let count = characters.count
        func isWordCharacter(_ index: Int) -> Bool {
            index >= 0 && index < count && (characters[index].isLetter || characters[index].isNumber)
        }
        func isFreeUnderscore(_ index: Int) -> Bool {
            characters[index] == "_" && !(isWordCharacter(index - 1) && isWordCharacter(index + 1))
        }
        var tally: [Character: Int] = [:]
        for (index, character) in characters.enumerated() where "*`~$[]".contains(character) || isFreeUnderscore(index) {
            tally[character, default: 0] += 1
        }
        let brackets = (tally["["] ?? 0) > 0 && (tally["]"] ?? 0) > 0
        let leadingDigits = characters.prefix { $0.isASCII && $0.isNumber }.count
        var out = ""
        for (index, character) in characters.enumerated() {
            let next: Character? = index + 1 < count ? characters[index + 1] : nil
            var escapes = false
            switch character {
            case "\\":
                escapes = next.map { $0.isASCII && $0.isMarkdownPunctuation } ?? true
            case "*", "`", "~", "$":
                escapes = (tally[character] ?? 0) >= 2
            case "_":
                escapes = isFreeUnderscore(index) && (tally["_"] ?? 0) >= 2
            case "[", "]":
                escapes = brackets
            case "<":
                escapes = next.map { ($0.isASCII && $0.isLetter) || "/!?".contains($0) } ?? false
            case "&":
                escapes = startsReference(characters[(index + 1)...])
            case "@":
                escapes = index > 0 && (isWordCharacter(index - 1) || ".+-_".contains(characters[index - 1])) && isWordCharacter(index + 1)
            case ":":
                escapes = characters[(index + 1)...].starts(with: ["/", "/"])
            case ".":
                escapes = index >= 3 && characters[(index - 3)..<index].map { $0.lowercased() }.joined() == "www"
                    && (index == 3 || !isWordCharacter(index - 4))
            case "%", "=":
                escapes = next == character || (index > 0 && characters[index - 1] == character)
            default:
                break
            }
            if index == 0, "#-+=>*|:".contains(character) { escapes = true }
            if index == leadingDigits, index > 0, ".)".contains(character) { escapes = true }
            if escapes { out.append("\\") }
            out.append(character)
        }
        return out
    }

    /// Whether `rest` (what follows an `&`) makes it an entity or character reference.
    private static func startsReference(_ rest: ArraySlice<Character>) -> Bool {
        guard let semicolon = rest.prefix(33).firstIndex(of: ";"), semicolon > rest.startIndex else { return false }
        let name = rest[rest.startIndex..<semicolon]
        if name.first == "#" {
            let digits = name.dropFirst()
            if let first = digits.first, first == "x" || first == "X" {
                return (1...6).contains(digits.count - 1) && digits.dropFirst().allSatisfy { $0.isHexDigit }
            }
            return (1...7).contains(digits.count) && digits.allSatisfy { $0.isASCII && $0.isNumber }
        }
        return name.first.map { $0.isASCII && $0.isLetter } == true && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Removes the backslashes `escape` and `escapeName` add: one before any ASCII
    /// punctuation. A backslash before anything else is text.
    static func unescape(_ text: String) -> String {
        var out = ""
        var pending = false
        for character in text {
            if pending {
                pending = false
                if !(character.isASCII && character.isMarkdownPunctuation) { out.append("\\") }
                out.append(character)
            } else if character == "\\" {
                pending = true
            } else {
                out.append(character)
            }
        }
        if pending { out.append("\\") }
        return out
    }

    private static func speakerLine(_ line: String) -> (String, Int64)? {
        guard line.hasPrefix("**"), let close = line.range(of: "** · ", options: .backwards) else { return nil }
        let name = String(line[line.index(line.startIndex, offsetBy: 2)..<close.lowerBound])
        let time = line[close.upperBound...].split(separator: ":").compactMap { Int64($0) }
        guard (2...3).contains(time.count) else { return nil }
        let seconds = time.reduce(0) { $0 * 60 + $1 }
        return (unescape(name), seconds)
    }
}

extension Character {
    /// CommonMark's ASCII punctuation: the characters a backslash can escape.
    var isMarkdownPunctuation: Bool {
        isASCII && "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~".contains(self)
    }
}
