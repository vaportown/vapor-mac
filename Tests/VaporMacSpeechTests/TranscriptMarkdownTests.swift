import Foundation
import XCTest
@testable import VaporMacCore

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
        duration: 1:12:04
        languages: en, es
        speakers: Ana, Speaker 2, Me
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
        duration: 1:35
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
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), """
        **Speaker 1** · 0:00
        Ship it

        **Speaker 2** · 0:02
        Not yet why

        """, "a word with no speaker takes the speaker before it")
    }

    func testEscapesWhatWouldChangeTheStructure() {
        let document = TranscriptDocument(
            recordingId: "rec_1", mode: .meeting, startedAtMs: 0, speechMs: 1_000,
            words: words("# not *a* heading", at: 0, speaker: "s1") + words("**Bob** · 0:31 1. - back\\slash", at: 1_000, speaker: "s2"),
            speakerNames: ["s1": "Ana, the *lead*", "s2": "Bob: \"B\""])
        let rendered = TranscriptMarkdown.render(document)
        XCTAssertTrue(rendered.contains(#"speakers: "Ana, the *lead*", "Bob: \"B\"""#), rendered)
        XCTAssertTrue(rendered.contains("**Ana, the \\*lead\\*** · 0:00\n\\# not \\*a\\* heading\n"), rendered)
        XCTAssertTrue(rendered.contains("\\*\\*Bob\\*\\* · 0:31 1. - back\\\\slash"), rendered)
        XCTAssertEqual(TranscriptMarkdown.parseBody(TranscriptMarkdown.renderInsertion(document), hasSpeakers: true),
                       TranscriptMarkdown.layout(document).turns)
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
                          "· 0:31", "---", "=", "~", "<b>", "naïve", "日本", "a\u{1}b", "\"q\""]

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
        for key in speakers where rng.chance(0.5) { names[key] = rng.pick(["Ana", "Me", "Bob, Jr.", "*Z*", "x: y", "Dr. Ñ", "", " pad "]) }
        return TranscriptDocument(recordingId: "rec_\(rng.int(0...9999))", mode: rng.chance(0.5) ? .prompt : .meeting,
                                  startedAtMs: rng.int64(0...4_000_000_000_000), speechMs: at, words: words, pausesMs: pauses,
                                  speakerNames: names, fixedChanges: rng.chance(0.3) ? rng.int(0...99) : nil)
    }

    /// The body reads back into the same turns: speakers, times to the second, and paragraph
    /// text, whatever characters the words hold.
    func testBodyRoundTrips() {
        property("markdown-round-trip") { rng in
            let document = randomDocument(&rng)
            let layout = TranscriptMarkdown.layout(document)
            let body = TranscriptMarkdown.renderInsertion(document)
            let hasSpeakers = layout.turns.contains { $0.speaker != nil }
            XCTAssertEqual(TranscriptMarkdown.parseBody(body, hasSpeakers: hasSpeakers), layout.turns, body)
            // Every word is in the text, in order.
            let joined = layout.turns.flatMap(\.paragraphs).joined(separator: " ")
            let expected = document.words.map { $0.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
                .filter { !$0.isEmpty }.joined(separator: " ")
            XCTAssertEqual(joined, expected)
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
            for name in TranscriptMarkdown.layout(document).speakers {
                let scalar = TranscriptMarkdown.scalar(name)
                if scalar != name {
                    let decoded = try? JSONSerialization.jsonObject(with: Data(scalar.utf8), options: .fragmentsAllowed) as? String
                    XCTAssertEqual(decoded, name)
                }
            }
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = TimeZone(identifier: "UTC")
            let date = Date(timeIntervalSince1970: Double(document.startedAtMs / 1000))
            XCTAssertEqual(TranscriptMarkdown.iso8601(document.startedAtMs), formatter.string(from: date))
        }
    }

    /// Without speaker lines, a paragraph ends exactly where a pause falls between two words.
    func testParagraphsBreakAtPauses() {
        property("markdown-pauses") { rng in
            var document = randomDocument(&rng)
            document.mode = .prompt
            document.words = document.words.map { var w = $0; w.speaker = nil; w.text = "w"; return w }
            let layout = TranscriptMarkdown.layout(document)
            let groups = Set(document.words.map { word in document.pausesMs.filter { $0 <= word.startMs }.count })
            XCTAssertEqual(layout.turns.flatMap(\.paragraphs).count, groups.count)
            XCTAssertTrue(layout.turns.allSatisfy { $0.speaker == nil })
        }
    }
}
