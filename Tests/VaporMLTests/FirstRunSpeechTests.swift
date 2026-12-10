// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Foundation
import VaporMacCore
import XCTest
@testable import VaporML

final class FirstRunSpeechTests: XCTestCase, @unchecked Sendable {
    func testFirstRunWorksWithoutInstallingParakeet() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ModelArtifactStore(modelsRootURL: empty)
        XCTAssertTrue(NativeSpeechBackend.isAvailable(in: store))
        let backend = NativeSpeechBackend.current(in: store)
        XCTAssertEqual(backend.modelId, "Cactus-Compute/whistle")
        let result = try await backend.transcribe(samples16kHz: [Float](repeating: 0, count: 16_000), isPartial: false)
        XCTAssertEqual(result, "")
    }

    func testBundledModelRecognizesSpeechThroughTheLocalService() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["VAPOR_WHISTLE_QUALIFICATION_FILE"] else {
            throw XCTSkip("Requires an owned spoken 16 kHz fixture containing silver river")
        }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: fixture), commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let bytes = Data(bytes: channel, count: Int(buffer.frameLength) * MemoryLayout<Float>.size)
        let input = MLTranscribeRequest(pcmBase64: bytes.base64EncodedString(), sampleRateHz: 16_000)
        let store = ModelArtifactStore(modelsRootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let server = VaporMLServer(store: store)
        let response = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe", body: try JSONEncoder().encode(input))
        XCTAssertEqual(response.status, 200, String(decoding: response.data, as: UTF8.self))
        let spoken = try JSONDecoder().decode(MLTranscribeResponse.self, from: response.data)
        XCTAssertEqual(spoken.modelId, "Cactus-Compute/whistle")
        XCTAssertTrue(spoken.text.lowercased().contains("silver river"), spoken.text)
        XCTAssertNil(spoken.words)
        let timed = MLTranscribeRequest(pcmBase64: input.pcmBase64, wordTimings: true)
        let timedResponse = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe", body: try JSONEncoder().encode(timed))
        XCTAssertEqual(timedResponse.status, 200)
        let segment = try JSONDecoder().decode(MLTranscribeResponse.self, from: timedResponse.data)
        let words = try XCTUnwrap(segment.words)
        XCTAssertEqual(segment.text, spoken.text)
        XCTAssertTrue(words.map(\.text).joined(separator: " ").lowercased().contains("silver river"))
        XCTAssertTrue(words.allSatisfy {
            $0.startMs >= 0 && $0.endMs >= $0.startMs && $0.endMs <= Int64((file.length + 8) / 16)
                && $0.language == "en" && $0.confidence.map { (0...1).contains($0) } == true
        })
        let preview = MLTranscribeRequest(pcmBase64: input.pcmBase64, partialPreview: true)
        let previewResponse = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe", body: try JSONEncoder().encode(preview))
        XCTAssertEqual(previewResponse.status, 200)
        let partial = try JSONDecoder().decode(MLTranscribeResponse.self, from: previewResponse.data)
        XCTAssertEqual(partial.text, spoken.text)
        XCTAssertEqual(partial.previewIsFinalQuality, true)
        XCTAssertFalse(partial.isFinal)
    }
}
