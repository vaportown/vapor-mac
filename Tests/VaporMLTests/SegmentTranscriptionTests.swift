// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import FluidAudio
import Foundation
import VaporMacCore
import XCTest
@testable import VaporML

final class SegmentTranscriptionTests: XCTestCase, @unchecked Sendable {
    func testParakeetUsesWordBoundariesAndTheActualSubwordScores() {
        func token(_ text: String, _ start: Double, _ end: Double, _ confidence: Float) -> TokenTiming {
            TokenTiming(token: text, tokenId: 0, startTime: start, endTime: end, confidence: confidence)
        }
        let tokens = [token("<blank>", 0, 0, 1), token("▁River", 0.04, 0.16, 0.91),
                      token("side", 0.16, 0.32, 0.71), token("<pad>", 0.32, 0.33, 1),
                      token(" park", 0.42, 0.65, 0.88)]
        func words(_ tokens: [TokenTiming]?) -> [SpokenWord]? {
            let result = ASRResult(text: "Riverside park", confidence: 0.99, duration: 0.6, processingTime: 0.1, tokenTimings: tokens)
            return CoreMLParakeetBackend.words(for: result, frames: 9600)
        }
        XCTAssertEqual(words(tokens), [
            SpokenWord("Riverside", startMs: 40, endMs: 320, confidence: 0.71),
            SpokenWord("park", startMs: 420, endMs: 600, confidence: 0.88),
        ])
        XCTAssertNil(words(nil))
        XCTAssertNil(words([]))
        XCTAssertNil(words([token("▁park", 0.6, 1.0, 0.8)]))
        XCTAssertNil(words([token("▁park", .nan, 0.1, 0.8)]))
        XCTAssertNil(words([token("▁park", 0.3, 0.2, 0.8)]))
        XCTAssertNil(words([token("▁park", 0.3, 0.4, .nan)])?.first?.confidence)
    }

    func testFinalSegmentsRetainTheCompleteDecoderTextWhenTimingsArePartial() {
        let decoderText = "Silver river, runs."
        let silver = SpokenWord("silver", startMs: 0, endMs: 200)
        let river = SpokenWord("river", startMs: 210, endMs: 400)
        let runs = SpokenWord("runs", startMs: 500, endMs: 800)
        for timings in [[silver, runs], [silver, river, river], [silver, runs, river]] {
            let segment = SpeechSegmentTranscript(text: decoderText, words: timings)
            XCTAssertEqual(segment.text, decoderText)
            XCTAssertNil(segment.words)
        }
        let aligned = SpeechSegmentTranscript(text: decoderText, words: [silver, river, runs])
        XCTAssertEqual(aligned.words?.map(\.text), ["Silver", "river,", "runs."])
        XCTAssertEqual(aligned.words?.map(\.startMs), [0, 210, 500])
    }

    func testServiceOnlyReturnsWordTimesOnAnExplicitFinalRequest() async throws {
        struct Decoder: TranscriberBackend {
            var modelId: String { "fixture" }
            var attribution: String? { nil }
            func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String { "old" }
            func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript {
                SpeechSegmentTranscript(text: "new", words: [SpokenWord("new", startMs: 0, endMs: 20)])
            }
        }
        let store = ModelArtifactStore(modelsRootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let server = VaporMLServer(store: store, transcriber: Decoder())
        let pcm = [Float](repeating: 0.05, count: 320).withUnsafeBytes { Data($0).base64EncodedString() }
        for timed in [nil, false, true] as [Bool?] {
            let request = MLTranscribeRequest(pcmBase64: pcm, wordTimings: timed)
            let data = try JSONEncoder().encode(request)
            if timed == nil { XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("word_timings")) }
            let response = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe", body: data)
            XCTAssertEqual(response.status, 200)
            let body = try JSONDecoder().decode(MLTranscribeResponse.self, from: response.data)
            XCTAssertEqual(body.text, timed == true ? "new" : "old")
            XCTAssertEqual(body.words, timed == true ? [SpokenWord("new", startMs: 0, endMs: 20)] : nil)
            if timed != true { XCTAssertFalse(String(decoding: response.data, as: UTF8.self).contains("words")) }
        }
        let preview = MLTranscribeRequest(pcmBase64: pcm, partialPreview: true, wordTimings: true)
        let invalid = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe", body: try JSONEncoder().encode(preview))
        XCTAssertEqual(invalid.status, 400)
        let silence = try await NativeSpeechBackend.current(in: store).transcribe(segment: Array(repeating: 0, count: 800))
        XCTAssertEqual(silence, SpeechSegmentTranscript(text: "", words: []))
    }
}
