// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Foundation
import XCTest
@testable import VaporML

final class SpeechActivityTests: XCTestCase, @unchecked Sendable {
    func testMissingOptionalDetectorUsesExistingEvidenceWithoutCreatingAStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ModelArtifactStore(modelsRootURL: root)
        let detector = store.speechActivity
        for samples: [Float] in [[], [0, 0], [0.001, 0.001], [0, 0.3, -0.3]] {
            let result = try await detector.evidence(for: samples)
            XCTAssertEqual(result, SpeechEvidenceGuard.analyze(samples16kHz: samples))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testIncompleteOptionalModelFallsBackWithoutDownloading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = try SpeechActivityDetector.manifest.get()
        let cache = ModelStore(root: root)
        _ = try cache.directory([manifest.name], create: true)
        let entries = try cache.directory([".entries"], create: true)
        try JSONEncoder().encode(manifest).write(to: entries.appendingPathComponent(manifest.name + ".json"))
        XCTAssertThrowsError(try cache.verifiedEntry(for: manifest))
        let store = ModelArtifactStore(modelsRootURL: root)
        let samples: [Float] = [0, 0.3, -0.3]
        let checked = try await store.speechActivity.evidence(for: samples)
        XCTAssertEqual(checked, SpeechEvidenceGuard.analyze(samples16kHz: samples))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".partial").path))
    }

    func testPinnedDetectorOnLicensedQuietSpeechAndSilence() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["VAPOR_VAD_EVAL_STORE"], let file = environment["VAPOR_VAD_EVAL_FILE"] else {
            throw XCTSkip("Requires a disposable verified model store and the quiet English FLEURS fixture")
        }
        let store = ModelArtifactStore(modelsRootURL: URL(fileURLWithPath: root, isDirectory: true))
        if environment["VAPOR_VAD_EVAL_DOWNLOAD"] == "1" {
            guard environment["VAPOR_MODELS_DIR"] == root,
                  ModelArtifactStore.shared.modelsRootURL.standardizedFileURL == store.modelsRootURL.standardizedFileURL else {
                throw ModelStoreError.unavailable("Fresh qualification requires an explicitly selected disposable shared store")
            }
            let optional = try XCTUnwrap(LocalModelDownload.inventory().first { $0.id == SpeechActivityDetector.modelID })
            XCTAssertEqual(optional.bytes, 1_066_972)
            XCTAssertFalse(optional.installed)
            try await optional.install()
            XCTAssertEqual(try LocalModelDownload.inventory().first { $0.id == optional.id }?.installed, true)
        }
        let detector = store.speechActivity
        let recording = try AVAudioFile(forReading: URL(fileURLWithPath: file), commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(recording.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(recording.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: recording.processingFormat, frameCapacity: AVAudioFrameCount(recording.length)))
        try recording.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        XCTAssertFalse(SpeechEvidenceGuard.analyze(samples16kHz: samples).hasSpeechEvidence)
        let voice = try await detector.evidence(for: samples)
        XCTAssertTrue(voice.hasSpeechEvidence)
        XCTAssertGreaterThan(voice.activeFrameRatio, 0.5)
        let silent = try await detector.evidence(for: [Float](repeating: 0.00001, count: 16_000))
        XCTAssertFalse(silent.hasSpeechEvidence)
        let result = try await NativeSpeechBackend.current(in: store).transcribe(segment: samples)
        print("Quiet English recognition: \(result.text)")
        XCTAssertTrue(result.text.lowercased().contains("cabbage juice"), result.text)
    }
}
