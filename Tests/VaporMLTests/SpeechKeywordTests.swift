// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Foundation
import XCTest
import VaporMacCore
@testable import VaporML

final class SpeechKeywordTests: XCTestCase, @unchecked Sendable {
    private let words = [
        SpokenWord("The", startMs: 0, endMs: 150),
        SpokenWord("cabboge,", startMs: 150, endMs: 700, confidence: 0.4),
        SpokenWord("juice", startMs: 700, endMs: 1000),
    ]

    func testCorrectionRequiresAnUnambiguousNearbyWordAndStrongAlignedAcousticEvidence() throws {
        let original = SpeechSegmentTranscript(text: "The   cabboge, juice", words: words)
        let hit = SpeechKeywordScorer.Hit(term: "Cabbage", score: -2, start: 0.2, end: 0.55)
        let candidates = SpeechKeywordScorer.candidates(words, ["Cabbage", "Cloudberry"])
        XCTAssertEqual(candidates, ["Cabbage": [1..<2]])
        let revised = SpeechKeywordScorer.apply([hit], candidates: candidates, transcript: original)
        XCTAssertEqual(revised.text, "The   Cabbage, juice")
        XCTAssertEqual(revised.words?[1], SpokenWord("Cabbage,", startMs: 150, endMs: 700))
        for other in [
            SpeechKeywordScorer.Hit(term: "Cabbage", score: -4.1, start: 0.2, end: 0.55),
            .init(term: "Cabbage", score: -2, start: 1.1, end: 1.5),
            .init(term: "Cabbage", score: .nan, start: 0.2, end: 0.55),
        ] {
            XCTAssertEqual(SpeechKeywordScorer.apply([other], candidates: candidates, transcript: original), original)
        }
        let ambiguous = SpeechKeywordScorer.candidates(words, ["Cabbage", "Cabbige"])
        XCTAssertEqual(SpeechKeywordScorer.apply([hit, .init(term: "Cabbige", score: -2, start: 0.2, end: 0.55)],
                                                 candidates: ambiguous, transcript: original), original)
    }

    func testOneDetectionCannotCorrectTwoAdjacentRepeatedWordsOrAnUnrelatedLongSpan() {
        let words = [SpokenWord("red", startMs: 0, endMs: 220),
                     SpokenWord("cabboge", startMs: 230, endMs: 470),
                     SpokenWord("cabboge", startMs: 480, endMs: 720)]
        let original = SpeechSegmentTranscript(text: "red cabboge cabboge", words: words)
        let candidates = SpeechKeywordScorer.candidates(words, ["cabbage"])
        for detection in [SpeechKeywordScorer.Hit(term: "cabbage", score: -1, start: 0.39, end: 0.56),
                          .init(term: "cabbage", score: -1, start: 0, end: 0.90)] {
            XCTAssertEqual(SpeechKeywordScorer.apply([detection], candidates: candidates, transcript: original), original)
        }
    }

    func testNarrowedVocabularyExcludesPathsDuplicatesAndUnrelatedTerms() async throws {
        let vocabulary = SpeechKeywordVocabulary(projectNames: ["Vapor", "/secret/project", "VAPOR", "four word project names", "cabbage"],
                                                 speakerNames: ["Ava Smith", "Ava Smith", "never\ninclude"])
        XCTAssertEqual(vocabulary.terms, ["Ava Smith", "Vapor", "cabbage"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = ModelArtifactStore(modelsRootURL: root)
        let original = SpeechSegmentTranscript(text: "the cabboge juice", words: words)
        let result = try await store.speechKeywords.refine(original, audio: [0], vocabulary: vocabulary)
        XCTAssertEqual(result, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    private func fixtureAudio(_ file: String) throws -> [Float] {
        let recording = try AVAudioFile(forReading: URL(fileURLWithPath: file), commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(recording.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(recording.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: recording.processingFormat, frameCapacity: AVAudioFrameCount(recording.length)))
        try recording.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    func testContextualNativeBackendRefinesOnlyCompletedSpeech() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["VAPOR_KEYWORD_COMBINED_STORE"], let file = environment["VAPOR_KEYWORD_EVAL_FILE"] else {
            throw XCTSkip("Requires the verified Parakeet and keyword models in a disposable store")
        }
        let store = ModelArtifactStore(modelsRootURL: URL(fileURLWithPath: root, isDirectory: true))
        let audio = try fixtureAudio(file).map { $0 * 16 }
        let backend = NativeSpeechBackend.current(in: store, vocabulary: .init(projectNames: ["CABBAGE", "Cloudberry"], speakerNames: []))
        let preview = try await backend.preview(samples16kHz: audio)
        XCTAssertFalse(preview.isFinalQuality)
        XCTAssertTrue(preview.text.lowercased().contains("cabbage"))
        let final = try await backend.transcribe(segment: audio)
        XCTAssertTrue(final.text.contains("CABBAGE"), final.text)
        XCTAssertFalse(final.text.contains("Cloudberry"))
        let timed = try XCTUnwrap(final.words?.first { $0.text == "CABBAGE" })
        XCTAssertGreaterThan(timed.endMs, timed.startMs)
        XCTAssertNil(timed.confidence)
    }

    func testPinnedKeywordModelOnLicensedSpeechAndSilence() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["VAPOR_KEYWORD_EVAL_STORE"], let file = environment["VAPOR_KEYWORD_EVAL_FILE"] else {
            throw XCTSkip("Requires the licensed English FLEURS clip and a disposable verified keyword model store")
        }
        let store = ModelArtifactStore(modelsRootURL: URL(fileURLWithPath: root, isDirectory: true))
        if environment["VAPOR_KEYWORD_EVAL_DOWNLOAD"] == "1" {
            guard environment["VAPOR_MODELS_DIR"] == root,
                  ModelArtifactStore.shared.modelsRootURL.standardizedFileURL == store.modelsRootURL.standardizedFileURL else {
                throw ModelStoreError.unavailable("Choose the same disposable model store for fresh qualification")
            }
            let option = try XCTUnwrap(LocalModelDownload.inventory().first { $0.id == SpeechKeywordScorer.modelID })
            XCTAssertEqual(option.bytes, 102_850_009)
            XCTAssertFalse(option.installed)
            try await option.install()
            XCTAssertEqual(try LocalModelDownload.inventory().first { $0.id == option.id }?.installed, true)
        }
        let audio = try fixtureAudio(file)
        let spoken = "The cabboge juice changes color depending on how acidic or basic the chemical is."
        let tokens = spoken.split(separator: " ")
        let wordEnds = [100, 570, 980, 1350, 1790, 2170, 2360, 2580, 3040, 3320, 3800, 4030, 4970, 5500]
        let words = tokens.enumerated().map { position, token in
            SpokenWord(String(token), startMs: position == 0 ? 0 : Int64(wordEnds[position - 1]), endMs: Int64(wordEnds[position]))
        }
        let original = SpeechSegmentTranscript(text: spoken, words: words)
        let vocabulary = SpeechKeywordVocabulary(projectNames: ["cabbage", "Cloudberry"], speakerNames: ["Jonathan"])
        let revised = try await store.speechKeywords.refine(original, audio: audio, vocabulary: vocabulary)
        XCTAssertEqual(revised.text, spoken.replacingOccurrences(of: "cabboge", with: "cabbage"))
        XCTAssertEqual(revised.words?[1].startMs, words[1].startMs)
        let silent = try await store.speechKeywords.refine(original, audio: Array(repeating: 0.00001, count: 16_000), vocabulary: vocabulary)
        XCTAssertEqual(silent, original)
    }
}
