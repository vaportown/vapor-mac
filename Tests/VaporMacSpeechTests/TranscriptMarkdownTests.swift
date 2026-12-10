// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

final class TranscriptMarkdownTests: XCTestCase {
    /// Words from `text`, one every 300 ms from `atMs`.
    private func words(_ text: String, at atMs: Int64, speaker: String? = nil, language: String? = nil) -> [SpokenWord] {
        text.split(separator: " ").enumerated().map { index, word in
            SpokenWord(String(word), startMs: atMs + Int64(index) * 300, endMs: atMs + Int64(index) * 300 + 250,
                       speaker: speaker, language: language)
        }
    }

    // MARK: Worked examples

    func testRendersTheMeetingExample() {
        let document = TranscriptDocument(
            recordingId: "rec_01JEXAMPLE", mode: .meeting, startedAtMs: 1_796_763_851_000, speechMs: 4_324_000,
            words: words("So the plan is to land the parser first and then...", at: 4_200, speaker: "s1", language: "en")
                + words("Sí, pero el problema es...", at: 31_000, speaker: "s2", language: "es")
                + words("Okay.", at: 3_733_000, speaker: "s3", language: "en"),
            speakerNames: ["s1": "Ana", "s3": "Me"], fixedChanges: 41)
        XCTAssertEqual(TranscriptMarkdown.render(document), """
        ---
        recording: rec_01JEXAMPLE
        mode: meeting
        started: 2026-12-08T21:04:11Z
        duration: "1:12:04"
        languages: [en, es]
        speakers: [Ana, Speaker 2, Me]
        fixed: 41 changes (show changes in Vapor)
        ---

        **Ana** · 0:04
        So the plan is to land the parser first and then...

        **Speaker 2** · 0:31
        Sí, pero el problema es...

        **Me** · 1:02:13
        Okay.

        """)
    }

    func testAOneSpeakerPromptIsParagraphsBrokenAtPauses() {
        let document = TranscriptDocument(
            recordingId: "rec_01JPROMPT", mode: .prompt, startedAtMs: 0, speechMs: 95_000,
            words: words("Fix the login test.", at: 1_000, speaker: "s1") + words("Then open a pull request.", at: 40_000, speaker: "s1")
                + words("Use the merge queue.", at: 80_000),
            pausesMs: [30_000, 70_000])
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), """
        Fix the login test.

        Then open a pull request.

        Use the merge queue.

        """)
        XCTAssertEqual(TranscriptMarkdown.render(document), """
        ---
        recording: rec_01JPROMPT
        mode: prompt
        started: 1970-01-01T00:00:00Z
        duration: "1:35"
        ---

        Fix the login test.

        Then open a pull request.

        Use the merge queue.

        """)
    }

    func testAPromptWithTwoSpeakersShowsThem() {
        let document = TranscriptDocument(
            recordingId: "rec_1", mode: .prompt, startedAtMs: 0, speechMs: 10_000,
            words: words("Ship it", at: 0, speaker: "s1") + words("Not yet", at: 2_000, speaker: "s2") + words("why", at: 4_000))
        XCTAssertEqual(TranscriptMarkdown.renderMarkdownBody(document), """
        **Speaker 1** · 0:00
        Ship it

        **Speaker 2** · 0:02
        Not yet why

        """, "a word with no speaker takes the speaker before it")
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), """
        Speaker 1 · 0:00
        Ship it

        Speaker 2 · 0:02
        Not yet why

        """, "the composer gets the same turns as plain text")
    }

    func testEscapesWhatWouldChangeTheStructure() {
        let document = TranscriptDocument(
            recordingId: "rec_1", mode: .meeting, startedAtMs: 0, speechMs: 1_000,
            words: words("# not *a* heading", at: 0, speaker: "s1") + words("**Bob** · 0:31 1. - back\\slash", at: 1_000, speaker: "s2"),
            speakerNames: ["s1": "Ana, the *lead*", "s2": "Bob: \"B\""])
        let rendered = TranscriptMarkdown.render(document)
        XCTAssertTrue(rendered.contains(#"speakers: ["Ana, the *lead*", "Bob: \"B\""]"#), rendered)
        XCTAssertTrue(rendered.contains("**Ana, the \\*lead\\*** · 0:00\n\\# not \\*a\\* heading\n"), rendered)
        // A backslash before a letter is text and stays single.
        XCTAssertTrue(rendered.contains("\\*\\*Bob\\*\\* · 0:31 1. - back\\slash"), rendered)
        XCTAssertEqual(TranscriptMarkdown.parseBody(TranscriptMarkdown.renderMarkdownBody(document), hasSpeakers: true),
                       TranscriptMarkdown.layout(document).turns)
    }

    /// Text that cannot start a construct is stored as said, and the composer gets the words
    /// with no escaping at all.
    func testTextThatCannotBeStructureStaysAsWritten() {
        let said = "Great! R&D met at 5 > 3 and 2 < 4, email bob at example dot invalid, C++ and Q&A, 50% done, a_b_c, one * two, [aside, ~approx"
        let document = TranscriptDocument(recordingId: "rec_1", mode: .prompt, startedAtMs: 0, speechMs: 1_000,
                                          words: [SpokenWord(said, startMs: 0, endMs: 100)])
        XCTAssertEqual(TranscriptMarkdown.renderMarkdownBody(document), said + "\n")
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), said + "\n")
        let pairs = TranscriptDocument(recordingId: "rec_1", mode: .prompt, startedAtMs: 0, speechMs: 1_000,
                                       words: [SpokenWord("see [this](link) and *that* at bob@example.invalid or https://x.example &amp; $x$ %%", startMs: 0, endMs: 100)])
        XCTAssertEqual(TranscriptMarkdown.renderMarkdownBody(pairs),
                       #"see \[this\](link) and \*that\* at bob\@example.invalid or https\://x.example \&amp; \$x\$ \%\%"# + "\n")
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(pairs), pairs.words[0].text + "\n")
    }

    /// Names YAML would misread, as a person can check by eye.
    func testFrontMatterQuotesWhatYAMLWouldMisread() {
        let document = TranscriptDocument(
            recordingId: "rec_1", mode: .meeting, startedAtMs: 0, speechMs: 3_000,
            words: words("hi", at: 0, speaker: "a", language: "no") + words("hey", at: 500, speaker: "b", language: "en")
                + words("yo", at: 1_000, speaker: "c", language: "en") + words("ok", at: 1_500, speaker: "d", language: "en"),
            speakerNames: ["a": "No", "b": "Bob, Jr.", "c": "Ana: \"the\" lead\nnext", "d": "Dr.\u{FFFE} Ñ\u{FFFF}"],
            title: "Plan: [v2] #1")
        let front = TranscriptMarkdown.render(document).components(separatedBy: "\n---\n")[0]
        XCTAssertEqual(front, #"""
        ---
        recording: rec_1
        title: "Plan: [v2] #1"
        mode: meeting
        started: 1970-01-01T00:00:00Z
        duration: "0:03"
        languages: [en, "no"]
        speakers: ["No", "Bob, Jr.", "Ana: \"the\" lead next", Dr. Ñ]
        """#)
        let read = try? StrictFrontMatter.read(TranscriptMarkdown.render(document))
        XCTAssertEqual(read?["speakers"], .list(["No", "Bob, Jr.", "Ana: \"the\" lead next", "Dr. Ñ"]))
        XCTAssertEqual(read?["languages"], .list(["en", "no"]))
        XCTAssertEqual(read?["title"], .text("Plan: [v2] #1"))
    }

    /// A given name that a generated label could take is refused, so no two speakers share
    /// a label; the speaker keeps its generated one.
    func testANameLikeAGeneratedLabelIsRefused() {
        XCTAssertFalse(TranscriptMarkdown.acceptsName("Speaker 2"))
        XCTAssertFalse(TranscriptMarkdown.acceptsName("Speaker\u{200B} 2"), "a zero-width space shows nothing")
        XCTAssertFalse(TranscriptMarkdown.acceptsName("Speaker 2\u{200B}"))
        XCTAssertFalse(TranscriptMarkdown.acceptsName("\u{FEFF}Speaker 2\u{2060}"))
        XCTAssertFalse(TranscriptMarkdown.acceptsName(" speaker  12 "))
        XCTAssertFalse(TranscriptMarkdown.acceptsName("\u{202E}"))
        XCTAssertTrue(TranscriptMarkdown.acceptsName("Speaker Two"))
        let document = TranscriptDocument(
            recordingId: "rec_1", mode: .meeting, startedAtMs: 0, speechMs: 2_000,
            words: words("hi", at: 0, speaker: "a") + words("hey", at: 500, speaker: "b"), speakerNames: ["a": "Speaker 2"])
        XCTAssertEqual(TranscriptMarkdown.layout(document).speakers, ["Speaker 1", "Speaker 2"])
    }

    func testTwoSecondsOfSilenceEndsAParagraph() {
        let document = TranscriptDocument(
            recordingId: "rec_1", mode: .prompt, startedAtMs: 0, speechMs: 20_000,
            words: words("one two", at: 0) + words("three", at: 2_250) + words("four", at: 4_550))
        // "two" ends at 550: "three" starts 1,700 ms later; "three" ends at 2,500, "four" 2,050 later.
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), "one two three\n\nfour\n")
    }

    /// A prompt shows speakers only when two each hold 15 percent of the words.
    func testAPromptShowsSpeakersOnlyWhenTwoEachSayEnough() {
        let mostlyOne = TranscriptDocument(
            recordingId: "rec_1", mode: .prompt, startedAtMs: 0, speechMs: 10_000,
            words: words("a b c d e f g", at: 0, speaker: "s1") + words("h", at: 2_100, speaker: "s2"))
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(mostlyOne), "a b c d e f g h\n", "one word in eight is under 15 percent")
    }

    /// Each kind of hostile text, rendered: shown as said, and never structure.
    func testHostileTextStaysText() {
        let hostile = [
            "[a]: http://evil.example", "<img src=x onerror=alert(1)>", "<!-- hidden", "[here](http://x)", "![x](http://y.png)",
            "[^1]: note", "~~gone~~", "&amp; &#60;", "a\u{0}b", "\u{202E}evil", "https://x.example", "www.example.com",
            "me@example.com", "| a | b |", "```", "~~~", "    code", "1. item", "2) item", "- item", "+ item", "> quote", "# h",
            "===", "---", "***", "<https://x>", "\\", "trailing\\", "*emph*", "_emph_", "`code`", "a  ", "<div>",
        ]
        for text in hostile {
            let document = TranscriptDocument(recordingId: "rec_1", mode: .meeting, startedAtMs: 0, speechMs: 1_000,
                                              words: [SpokenWord(text, startMs: 0, endMs: 100, speaker: "s")],
                                              speakerNames: ["s": text])
            let body = TranscriptMarkdown.renderMarkdownBody(document)
            XCTAssertNil(MarkdownInertness.problem(in: body), "\(text.debugDescription) rendered as \(body.debugDescription)")
            let cleaned = TranscriptMarkdown.clean(text)
            if !cleaned.isEmpty {
                XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), "\(cleaned) · 0:00\n\(cleaned)\n", "the composer gets the text as said")
            }
            XCTAssertEqual(TranscriptMarkdown.parseBody(body, hasSpeakers: true), TranscriptMarkdown.layout(document).turns, text.debugDescription)
            XCTAssertFalse(body.unicodeScalars.contains { $0.value == 0 || $0.value == 0x202E })
        }
    }

    func testClockAndDates() {
        XCTAssertEqual(TranscriptMarkdown.clock(seconds: 4), "0:04")
        XCTAssertEqual(TranscriptMarkdown.clock(seconds: 751), "12:31")
        XCTAssertEqual(TranscriptMarkdown.clock(seconds: 3733), "1:02:13")
        XCTAssertEqual(TranscriptMarkdown.iso8601(0), "1970-01-01T00:00:00Z")
        XCTAssertEqual(TranscriptMarkdown.iso8601(951_782_400_000), "2000-02-29T00:00:00Z")
        XCTAssertEqual(TranscriptMarkdown.iso8601(-1), "1969-12-31T23:59:59Z")
    }

    // MARK: Properties

    private let tokens = ["the", "plan", "Sí,", "*", "**", "#", "-", "1.", "2)", "\\", "`code`", "_x_", ">", "|", "okay.",
                          "· 0:31", "---", "=", "~", "<b>", "naïve", "日本", "a\u{1}b", "\"q\"", "[a]:", "](x)", "![", "<!--", "&amp;",
                          "http://x", "www.x", "a@b", "\u{202E}x", "\u{0}", "~~", "[^1]:", "+", "12."]

    private func randomDocument(_ rng: inout SeededGenerator) -> TranscriptDocument {
        var words: [SpokenWord] = []
        var at: Int64 = rng.int64(0...5_000)
        let speakers = (1...rng.int(1...4)).map { "s\($0)" }
        let languages = ["en", "es", "de", "ja"]
        for _ in 0..<rng.int(0...80) {
            let length = rng.int64(100...700)
            words.append(SpokenWord(rng.pick(tokens), startMs: at, endMs: at + length,
                                    speaker: rng.chance(0.1) ? nil : rng.pick(speakers),
                                    language: rng.chance(0.2) ? nil : rng.pick(languages)))
            at += length + rng.int64(0...(rng.chance(0.05) ? 4_000_000 : 400))
        }
        let pauses = (0..<rng.int(0...5)).map { _ in rng.int64(0...max(1, at)) }
        var names: [String: String] = [:]
        for key in speakers where rng.chance(0.5) {
            names[key] = rng.pick(["Ana", "Me", "Bob, Jr.", "*Z*", "x: y", "Dr. Ñ", "", " pad ", "No", "yes", "null", "Speaker 3", "a\nb",
                                   "\"q\"", "[x]", "- a", "#1", "1:02", "it's", "\u{202E}r", "a\\b", "{x}", "&a", "Ana.", "Zo\u{200B}e", "x\u{FFFE}",
                                   "Speaker\u{200B} 4", "\u{E0001}tag"])
        }
        return TranscriptDocument(recordingId: "rec_\(rng.int(0...9999))", mode: rng.chance(0.5) ? .prompt : .meeting,
                                  startedAtMs: rng.int64(0...4_000_000_000_000), speechMs: at, words: words, pausesMs: pauses,
                                  speakerNames: names, fixedChanges: rng.chance(0.3) ? rng.int(0...99) : nil,
                                  title: rng.chance(0.5) ? nil : rng.pick(["Plan", "Plan: v2", "No", "[x]", "a, b", "\"q\"", "1.5", "~"]))
    }

    /// The body reads back into the same turns: speakers, times to the second, and paragraph
    /// text, whatever characters the words hold.
    func testBodyRoundTrips() {
        property("markdown-round-trip") { rng in
            let document = randomDocument(&rng)
            let layout = TranscriptMarkdown.layout(document)
            let body = TranscriptMarkdown.renderMarkdownBody(document)
            let hasSpeakers = layout.turns.contains { $0.speaker != nil }
            XCTAssertEqual(TranscriptMarkdown.parseBody(body, hasSpeakers: hasSpeakers), layout.turns, body)
            // Every word is in the text, in order, without its control characters.
            let joined = layout.turns.flatMap(\.paragraphs).joined(separator: " ")
            let expected = document.words.map { TranscriptMarkdown.clean($0.text) }.filter { !$0.isEmpty }.joined(separator: " ")
            XCTAssertEqual(joined, expected)
            XCTAssertNil(MarkdownInertness.problem(in: body), body)
            // The composer's text is the same turns with the paragraphs as said, unescaped.
            var blocks: [String] = []
            for turn in layout.turns {
                var paragraphs = turn.paragraphs
                if let speaker = turn.speaker, !paragraphs.isEmpty {
                    paragraphs[0] = "\(speaker) · \(TranscriptMarkdown.clock(seconds: turn.atSeconds))\n" + paragraphs[0]
                }
                blocks += paragraphs
            }
            XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), blocks.isEmpty ? "" : blocks.joined(separator: "\n\n") + "\n")
        }
    }

    /// The same document gives the same bytes, and the front matter's names and the start
    /// date read back.
    func testOutputIsStable() {
        property("markdown-stable") { rng in
            let document = randomDocument(&rng)
            let rendered = TranscriptMarkdown.render(document)
            var copy = document
            copy.speakerNames = Dictionary(uniqueKeysWithValues: document.speakerNames.reversed())
            XCTAssertEqual(TranscriptMarkdown.render(copy), rendered)
            XCTAssertTrue(rendered.hasPrefix("---\n"))
            XCTAssertTrue(rendered.hasSuffix("\n"))
            XCTAssertFalse(rendered.hasSuffix("\n\n\n"))
            let layout = TranscriptMarkdown.layout(document)
            do {
                let front = try StrictFrontMatter.read(rendered)
                XCTAssertEqual(front["speakers"], layout.speakers.isEmpty ? nil : .list(layout.speakers))
                XCTAssertEqual(front["languages"], layout.languages.isEmpty ? nil : .list(layout.languages))
                XCTAssertEqual(front["recording"], .text(document.recordingId))
                XCTAssertEqual(front["started"], .text(TranscriptMarkdown.iso8601(document.startedAtMs)))
                XCTAssertEqual(front["title"], document.title.map(TranscriptMarkdown.clean).flatMap { $0.isEmpty ? nil : .text($0) })
            } catch {
                XCTFail("\(error): \(rendered)")
            }
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = TimeZone(identifier: "UTC")
            let date = Date(timeIntervalSince1970: Double(document.startedAtMs / 1000))
            XCTAssertEqual(TranscriptMarkdown.iso8601(document.startedAtMs), formatter.string(from: date))
        }
    }

    /// Without speaker lines, a paragraph ends exactly where a pause falls between two words or
    /// 2 s of silence separates them.
    func testParagraphsBreakAtPauses() {
        property("markdown-pauses") { rng in
            var document = randomDocument(&rng)
            document.mode = .prompt
            document.words = document.words.map { var w = $0; w.speaker = nil; w.text = "w"; return w }
            let layout = TranscriptMarkdown.layout(document)
            var breaks = document.words.isEmpty ? 0 : 1
            for (before, word) in zip(document.words, document.words.dropFirst()) {
                let pauses = { (at: Int64) in document.pausesMs.filter { $0 <= at }.count }
                if pauses(before.startMs) != pauses(word.startMs) || word.startMs - before.endMs >= 2_000 { breaks += 1 }
            }
            XCTAssertEqual(layout.turns.flatMap(\.paragraphs).count, breaks)
            XCTAssertTrue(layout.turns.allSatisfy { $0.speaker == nil })
        }
    }
}

/// A reader for exactly the YAML subset the front matter uses, strict enough to refuse
/// anything a YAML parser could read differently: `key: value` lines between `---` lines,
/// where a value is a plain scalar, a double-quoted scalar, or a flow list of those.
enum StrictFrontMatter {
    enum Value: Equatable {
        case text(String)
        case list([String])
    }

    struct Refused: Error {
        var line: String
        var why: String
    }

    /// Words YAML 1.1 or 1.2 reads as a boolean or null when plain.
    static let keywords: Set<String> = ["y", "n", "yes", "no", "true", "false", "on", "off", "null", "~", ""]

    static func read(_ document: String) throws -> [String: Value] {
        let lines = document.components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { throw Refused(line: "", why: "no front matter") }
        var out: [String: Value] = [:]
        for line in lines[1..<end] {
            guard let colon = line.range(of: ": ") else { throw Refused(line: line, why: "no key") }
            let key = String(line[..<colon.lowerBound])
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter && $0.isASCII }), out[key] == nil else { throw Refused(line: line, why: "key") }
            var rest = Substring(line[colon.upperBound...])
            if rest.first == "[" {
                rest.removeFirst()
                var items: [String] = []
                while true {
                    items.append(try scalar(&rest, flow: true, line: line))
                    if rest.hasPrefix(", ") { rest.removeFirst(2); continue }
                    guard rest == "]" else { throw Refused(line: line, why: "list end") }
                    break
                }
                out[key] = .list(items)
            } else {
                out[key] = .text(try scalar(&rest, flow: false, line: line))
                guard rest.isEmpty else { throw Refused(line: line, why: "trailing") }
            }
        }
        return out
    }

    private static func scalar(_ rest: inout Substring, flow: Bool, line: String) throws -> String {
        if rest.first == "\"" {
            rest.removeFirst()
            var out = ""
            while let c = rest.first {
                rest.removeFirst()
                switch c {
                case "\"": return out
                case "\\":
                    guard let e = rest.first else { throw Refused(line: line, why: "escape") }
                    rest.removeFirst()
                    switch e {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "u", "U":
                        let width = e == "u" ? 4 : 8
                        let hex = rest.prefix(width)
                        guard hex.count == width, let value = UInt32(hex, radix: 16), let s = Unicode.Scalar(value) else { throw Refused(line: line, why: "\\u") }
                        rest.removeFirst(width)
                        out.unicodeScalars.append(s)
                    default: throw Refused(line: line, why: "escape \(e)")
                    }
                default:
                    guard c.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) }) else {
                        throw Refused(line: line, why: "control")
                    }
                    out.append(c)
                }
            }
            throw Refused(line: line, why: "unterminated")
        }
        let stop: Set<Character> = flow ? [",", "]"] : []
        let text = String(rest.prefix { !stop.contains($0) })
        rest.removeFirst(text.count)
        // A plain scalar YAML reads as this same string and nothing else.
        let indicators: Set<Character> = ["-", "?", ":", ",", "[", "]", "{", "}", "#", "&", "*", "!", "|", ">", "'", "\"", "%", "@", "`", " "]
        guard let first = text.first, !indicators.contains(first), !text.hasSuffix(" "), !text.contains(": "), !text.contains(" #"),
              !text.hasSuffix(":"), !keywords.contains(text.lowercased()), !(flow && text.contains { "[]{}".contains($0) }),
              text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) }),
              Double(text) == nil, !text.lowercased().hasPrefix(".inf"), !text.lowercased().hasPrefix(".nan")
        else { throw Refused(line: line, why: "plain scalar \(text.debugDescription)") }
        // Sexagesimal (1:02) and dates other than the start time are not left plain.
        if text.contains(":"), !text.hasSuffix("Z") { throw Refused(line: line, why: "sexagesimal \(text)") }
        return text
    }
}

/// An independent check that a rendered body has no Markdown meaning besides its paragraphs
/// and its `**Name** · 0:31` speaker lines: no construct can start in it, by the rules of
/// CommonMark, GitHub, and Obsidian, though characters that start nothing may stay bare.
enum MarkdownInertness {
    nonisolated(unsafe) private static let reference = try! Regex(#"^&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]{0,31});"#)

    /// The line's characters, each with whether a backslash escapes it.
    private static func read(_ text: Substring) -> [(character: Character, escaped: Bool)] {
        var out: [(Character, Bool)] = []
        var pending = false
        for c in text {
            if pending {
                pending = false
                if c.isASCII, c.isPunctuation || c.isSymbol { out.append((c, true)); continue }
                out.append(("\\", false))
            }
            if c == "\\" { pending = true } else { out.append((c, false)) }
        }
        if pending { out.append(("\\", false)) }
        return out
    }

    static func problem(in body: String) -> String? {
        for line in body.components(separatedBy: "\n") where !line.isEmpty {
            if line.unicodeScalars.contains(where: { $0.value < 0x20 || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value) }) {
                return "control in \(line)"
            }
            if line.hasPrefix("**"), let close = line.range(of: "** · ", options: .backwards),
               line[close.upperBound...].allSatisfy({ $0.isNumber || $0 == ":" }) {
                let name = read(line[line.index(line.startIndex, offsetBy: 2)..<close.lowerBound])
                if let bare = name.first(where: { !$0.escaped && "\\*_`[]<>!&~|@$%=#:".contains($0.character) }) {
                    return "bare \(bare.character) in the name of \(line)"
                }
                continue
            }
            let text = read(Substring(line))
            let bare = text.map { $0.escaped ? Character("\u{0}") : $0.character }
            func word(_ i: Int) -> Bool { i >= 0 && i < bare.count && (bare[i].isLetter || bare[i].isNumber) }
            if let first = bare.first, "#-+=>*|:".contains(first) { return "line starts with \(first)" }
            let digits = bare.prefix { $0.isASCII && $0.isNumber }.count
            if digits > 0, digits < bare.count, ".)".contains(bare[digits]) { return "ordered list" }
            for delimiter in "*`~$" where bare.filter({ $0 == delimiter }).count >= 2 { return "two bare \(delimiter)" }
            if bare.indices.filter({ bare[$0] == "_" && !(word($0 - 1) && word($0 + 1)) }).count >= 2 { return "two bare _" }
            if bare.contains("["), bare.contains("]") { return "bare brackets" }
            for (i, c) in bare.enumerated() {
                let next: Character? = i + 1 < bare.count ? bare[i + 1] : nil
                if c == "<", let next, (next.isASCII && next.isLetter) || "/!?".contains(next) { return "HTML or autolink" }
                if c == "&", String(bare[i...]).prefixMatch(of: reference) != nil { return "entity" }
                if c == "@", i > 0, word(i - 1) || ".+-_".contains(bare[i - 1]), word(i + 1) { return "e-mail" }
                if c == ":", next == "/", i + 2 < bare.count, bare[i + 2] == "/" { return "://" }
                if c == ".", i >= 3, String(bare[(i - 3)..<i]).lowercased() == "www", i == 3 || !word(i - 4) { return "www." }
                if (c == "%" || c == "="), next == c { return "\(c)\(c)" }
            }
        }
        return nil
    }
}
