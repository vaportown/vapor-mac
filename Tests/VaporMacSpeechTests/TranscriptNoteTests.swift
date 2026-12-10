// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

/// The transcript's notes where the app's going paused a recording: rendered as quotes between
/// the words at their speech time, read back apart from the words, and left out of what the
/// composer inserts.
final class TranscriptNoteTests: XCTestCase {
    /// 14:02:11 UTC on a day in 2026.
    private let wallMs: Int64 = 1_796_738_531_000

    private func words(_ text: String, from atMs: Int64) -> [SpokenWord] {
        text.split(separator: " ").enumerated().map { index, word in
            SpokenWord(String(word), startMs: atMs + Int64(index) * 300, endMs: atMs + Int64(index) * 300 + 250)
        }
    }

    private func document(notes: [TranscriptNote], offset: Int = 0, mode: RecordingMode = .prompt) -> TranscriptDocument {
        TranscriptDocument(recordingId: "rec_01JNOTE", mode: mode, startedAtMs: wallMs - 60_000, speechMs: 20_000,
                           words: words("first part here", from: 0) + words("second part here", from: 10_000),
                           pausesMs: notes.map(\.atMs), notes: notes, utcOffsetSeconds: offset)
    }

    func testTheNoteTextsAndTheirTimeOfDay() {
        let lost = TranscriptNote(atMs: 0, wallMs: wallMs, reason: .vaporQuitUnexpectedly)
        XCTAssertEqual(lost.text(utcOffsetSeconds: 0), "Vapor quit unexpectedly at 14:02:11; recording paused.")
        XCTAssertEqual(lost.text(utcOffsetSeconds: -5 * 3600), "Vapor quit unexpectedly at 09:02:11; recording paused.")
        XCTAssertEqual(lost.text(utcOffsetSeconds: 10 * 3600 + 1800), "Vapor quit unexpectedly at 00:32:11; recording paused.")
        XCTAssertEqual(TranscriptNote(atMs: 0, wallMs: wallMs, reason: .vaporQuit).text(utcOffsetSeconds: 0), "Vapor quit at 14:02:11; recording paused.")
        XCTAssertEqual(TranscriptNote(atMs: 0, wallMs: wallMs, reason: .serviceStopped).text(utcOffsetSeconds: 0),
                       "Vapor's speech service was stopped at 14:02:11; recording paused.")
        XCTAssertNil(TranscriptNote(atMs: 0, wallMs: wallMs, reason: .toggle).text(utcOffsetSeconds: 0))
    }

    func testANoteStandsBetweenTheWordsAndReadsBackApart() {
        let document = document(notes: [TranscriptNote(atMs: 5_000, wallMs: wallMs, reason: .vaporQuitUnexpectedly)])
        let body = TranscriptMarkdown.renderMarkdownBody(document)
        XCTAssertEqual(body, "first part here\n\n> Vapor quit unexpectedly at 14:02:11; recording paused.\n\nsecond part here\n")
        XCTAssertEqual(TranscriptMarkdown.render(document), TranscriptMarkdown.render(document), "the same bytes every time")
        XCTAssertEqual(TranscriptMarkdown.parseNotes(body), ["Vapor quit unexpectedly at 14:02:11; recording paused."])
        XCTAssertEqual(TranscriptMarkdown.parseBody(body, hasSpeakers: false).flatMap(\.paragraphs), ["first part here", "second part here"])
        XCTAssertEqual(TranscriptMarkdown.renderInsertion(document), "first part here\n\nsecond part here\n", "the composer gets the words only")
    }

    func testNotesAtTheStartAndEndAndWordsThatLookLikeNotes() {
        let document = TranscriptDocument(recordingId: "rec_01JNOTE", mode: .prompt, startedAtMs: wallMs, speechMs: 1_000,
                                          words: words("> not a note", from: 100),
                                          notes: [TranscriptNote(atMs: 0, wallMs: wallMs, reason: .vaporQuit),
                                                  TranscriptNote(atMs: 9_000, wallMs: wallMs + 1_000, reason: .vaporQuitUnexpectedly)])
        let body = TranscriptMarkdown.renderMarkdownBody(document)
        XCTAssertEqual(TranscriptMarkdown.parseNotes(body), ["Vapor quit at 14:02:11; recording paused.",
                                                            "Vapor quit unexpectedly at 14:02:12; recording paused."])
        XCTAssertEqual(TranscriptMarkdown.parseBody(body, hasSpeakers: false).flatMap(\.paragraphs), ["> not a note"],
                       "spoken words that start with > stay words")
        XCTAssertTrue(body.hasPrefix("> Vapor quit at"))
        XCTAssertTrue(body.hasSuffix("recording paused.\n"))
    }

    func testANoteBeforeASpeakerTurnStandsBeforeItsHeader() {
        var words = self.words("one two three four", from: 0).map { var w = $0; w.speaker = "a"; return w }
        words += self.words("five six seven eight", from: 10_000).map { var w = $0; w.speaker = "b"; return w }
        let document = TranscriptDocument(recordingId: "rec_01JNOTE", mode: .meeting, startedAtMs: wallMs, speechMs: 20_000, words: words,
                                          notes: [TranscriptNote(atMs: 10_000, wallMs: wallMs, reason: .vaporQuitUnexpectedly)])
        let body = TranscriptMarkdown.renderMarkdownBody(document)
        XCTAssertEqual(body, "**Speaker 1** · 0:00\none two three four\n\n> Vapor quit unexpectedly at 14:02:11; recording paused.\n\n"
                       + "**Speaker 2** · 0:10\nfive six seven eight\n")
        XCTAssertEqual(TranscriptMarkdown.parseBody(body, hasSpeakers: true).map(\.speaker), ["Speaker 1", "Speaker 2"])
    }

    func testTheManifestGivesTheNotesAtTheirSpeechTime() {
        let header = ManifestHeader(version: 1, id: "rec_01JNOTE", mode: .prompt, device: "dev", engine: "pending", rate: 16_000, startedAtMs: 1)
        let entries: [ManifestEntry] = [
            .begin(header),
            .event(.input(uid: "Mic"), atMs: 2),
            .piece(index: 0, range: SampleRange(0, 32_000), kind: .stop, rate: 16_000, startedAtMs: 2),
            .event(.appGone(cause: .invalidated, host: .xpc, sample: 32_000, serviceBuild: "48"), atMs: 3),
            .event(.pause(.vaporQuitUnexpectedly), atMs: wallMs),
            .event(.pause(.toggle), atMs: 5),
        ]
        XCTAssertEqual(TranscriptNote.notes(in: entries), [TranscriptNote(atMs: 2_000, wallMs: wallMs, reason: .vaporQuitUnexpectedly)])
    }
}
