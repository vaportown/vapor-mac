import Foundation

// The Markdown form of a recording's transcript: YAML front matter for machines, then speaker
// turns headed `**Name** · 0:31`, each followed by its paragraphs. A prompt shows speakers
// only when two or more each hold 15 percent of the words; otherwise it is plain paragraphs
// with no times. A pause in the recording, or 2 s of silence between words, ends a
// paragraph. The same document always renders to the same bytes.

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

    public init(recordingId: String, mode: RecordingMode, startedAtMs: Int64, speechMs: Int64, words: [SpokenWord],
                pausesMs: [Int64] = [], speakerNames: [String: String] = [:], fixedChanges: Int? = nil, title: String? = nil) {
        self.title = title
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
    public static func acceptsName(_ name: String) -> Bool {
        let cleaned = clean(name)
        guard !cleaned.isEmpty else { return false }
        let parts = cleaned.lowercased().split(separator: " ")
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
        var turns: [Turn] = []
        var paragraph: [String] = []
        var lastKey: String?? = nil
        var lastPauses = -1
        var lastEndMs: Int64?
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            turns[turns.count - 1].paragraphs.append(paragraph.joined(separator: " "))
            paragraph = []
        }
        for (word, key) in zip(document.words, keys) {
            let text = clean(word.text)
            if text.isEmpty { continue }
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
        if !showsSpeakers, turns.count == 1 { turns[0].atSeconds = 0 }
        return Layout(speakers: showsSpeakers ? order.compactMap { names[$0] } : [],
                      languages: languages(document.words), turns: turns)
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

    /// What the composer inserts: the body without front matter.
    public static func renderInsertion(_ document: TranscriptDocument) -> String {
        renderBody(layout(document))
    }

    static func renderBody(_ layout: Layout) -> String {
        var blocks: [String] = []
        for turn in layout.turns {
            var block: [String] = []
            if let speaker = turn.speaker {
                block.append("**\(escape(speaker, atLineStart: false))** · \(clock(seconds: turn.atSeconds))")
            }
            let paragraphs = turn.paragraphs.map { escape($0, atLineStart: true) }
            if turn.speaker != nil, let first = paragraphs.first {
                blocks.append((block + [first]).joined(separator: "\n"))
                blocks.append(contentsOf: paragraphs.dropFirst())
            } else {
                blocks.append(contentsOf: paragraphs)
            }
        }
        return blocks.isEmpty ? "" : blocks.joined(separator: "\n\n") + "\n"
    }

    /// Reads a rendered body back into turns. Paragraphs that follow a turn's speaker line
    /// belong to it until the next speaker line.
    public static func parseBody(_ body: String, hasSpeakers: Bool) -> [Turn] {
        var turns: [Turn] = []
        for block in body.components(separatedBy: "\n\n") where !block.isEmpty {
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

    /// Text as one line: control characters, C1 controls, and bidirectional overrides and
    /// isolates removed, runs of white space made one space.
    static func clean(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: return true  // white space, collapsed below
            case 0x00..<0x20, 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return false
            default: return true
            }
        }
        return String(String.UnicodeScalarView(kept)).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// YAML 1.1 and 1.2 words a plain scalar would turn into a boolean or null.
    private static let yamlKeywords: Set<String> = ["y", "n", "yes", "no", "true", "false", "on", "off", "null"]

    /// A front matter value, valid YAML in a block mapping or a flow sequence: plain when it
    /// is letters, digits, spaces, and `_ . ' -`, starts with a letter, does not end in a
    /// space or `.`, and is not a YAML keyword; otherwise double-quoted with `\\`, `\"`, and
    /// `\uXXXX` escapes. A plain value can therefore never be a number, date, or boolean.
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
                if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) {
                    let hex = String(scalar.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// Characters escaped wherever they are: emphasis, code, links and images, reference
    /// definitions and footnotes, HTML and comments, entities, strikethrough, tables, and
    /// e-mail autolinks.
    static let escapedEverywhere: Set<Character> = ["\\", "*", "_", "`", "[", "]", "<", ">", "!", "&", "~", "|", "@"]
    /// Characters escaped at the start of a paragraph: headings, quotes, lists, rules, and
    /// setext underlines.
    static let escapedAtStart: Set<Character> = ["#", "-", "+", "="]

    /// The escaping rule for spoken text, so a word can never become structure: a backslash
    /// goes before every character of `escapedEverywhere`; before a character of
    /// `escapedAtStart` at the start of a paragraph; before the `.` or `)` that follows a run
    /// of digits at the start of a paragraph (an ordered list); before the `:` of `://` and
    /// the `.` of a leading `www.` (web autolinks). CommonMark lets any ASCII punctuation be
    /// escaped this way, so the text shows unchanged and nothing else in it has meaning.
    static func escape(_ text: String, atLineStart: Bool) -> String {
        var out = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            var escapes = escapedEverywhere.contains(character)
            if atLineStart, index == 0, escapedAtStart.contains(character) { escapes = true }
            if atLineStart, index > 0, ".)".contains(character), characters[..<index].allSatisfy(\.isNumber) { escapes = true }
            if character == ":", characters[(index + 1)...].starts(with: ["/", "/"]) { escapes = true }
            if character == ".", index >= 3, characters[(index - 3)..<index].map({ $0.lowercased() }).joined() == "www",
               index == 3 || !(characters[index - 4].isLetter || characters[index - 4].isNumber) {
                escapes = true
            }
            if escapes { out.append("\\") }
            out.append(character)
        }
        return out
    }

    static func unescape(_ text: String) -> String {
        var out = ""
        var escaped = false
        for character in text {
            if !escaped, character == "\\" { escaped = true; continue }
            escaped = false
            out.append(character)
        }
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
