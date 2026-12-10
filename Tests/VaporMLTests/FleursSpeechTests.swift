// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Foundation
import XCTest
@testable import VaporML

final class FleursSpeechTests: XCTestCase, @unchecked Sendable {
    private struct Clip: Decodable {
        let language: String
        let duration_frames: Int
        let rate_hz: Int
    }

    private struct Result: Encodable {
        let language: String
        let text: String
        let timedWordCount: Int?
        let speechEvidence: Bool
    }

    func testBundledRecognizerOnFiveLicensedClipsAndSilence() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["VAPOR_SPEECH_EVAL_FIXTURES"], let output = environment["VAPOR_SPEECH_EVAL_RESULT"] else {
            throw XCTSkip("Runs in the separate speech evaluation job")
        }
        let directory = URL(fileURLWithPath: root, isDirectory: true)
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: directory.appendingPathComponent("clips.json")))
        XCTAssertEqual(clips.map(\.language), ["en_us", "de_de", "es_419", "fr_fr", "it_it"])
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let backend = NativeSpeechBackend.current(in: ModelArtifactStore(modelsRootURL: empty))
        XCTAssertEqual(backend.modelId, "Cactus-Compute/whistle")

        let silence = try await backend.transcribe(segment: [Float](repeating: 0, count: 16_000))
        XCTAssertEqual(silence.text, "")
        XCTAssertEqual(silence.words, [])
        var results: [Result] = []
        for clip in clips {
            let file = try AVAudioFile(forReading: directory.appendingPathComponent(clip.language + ".wav"),
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            XCTAssertEqual(file.processingFormat.sampleRate, Double(clip.rate_hz))
            XCTAssertEqual(file.processingFormat.channelCount, 1)
            XCTAssertEqual(file.length, Int64(clip.duration_frames))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let segment = try await backend.transcribe(segment: samples)
            let evidence = SpeechEvidenceGuard.analyze(samples16kHz: samples).hasSpeechEvidence
            if evidence {
                XCTAssertFalse(segment.text.isEmpty, clip.language)
            } else {
                XCTAssertEqual(segment.text, "", clip.language)
                XCTAssertEqual(segment.words, [], clip.language)
            }
            if let words = segment.words {
                XCTAssertEqual(words.isEmpty, segment.text.isEmpty, clip.language)
                XCTAssertTrue(words.allSatisfy { $0.startMs >= 0 && $0.endMs >= $0.startMs && $0.endMs <= file.length / 16 })
            }
            results.append(Result(language: clip.language, text: segment.text, timedWordCount: segment.words?.count, speechEvidence: evidence))
        }
        try JSONEncoder().encode(results).write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}
