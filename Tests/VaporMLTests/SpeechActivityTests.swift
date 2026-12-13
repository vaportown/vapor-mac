// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Foundation
import VaporMacCore
import XCTest
@testable import VaporML

private struct CompletedSpeechProbe: TranscriberBackend {
    let modelId = "completed-speech-test"
    let attribution: String? = nil
    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String { "unfiltered preview" }
    func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript {
        SpeechSegmentTranscript(text: segment.contains { $0 != 0 } ? "Quiet speech" : "")
    }
}

final class SpeechActivityTests: XCTestCase, @unchecked Sendable {
    @MainActor
    func testLiveComposerUsesCompletedSegmentEvidenceForBothPausesAndStop() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = RealtimeDictationEngine(backend: CompletedSpeechProbe(), recoveryDirectoryURL: folder)
        try engine.beginSyntheticSession()
        let quiet = [Float](repeating: 0.0006, count: 60_000)
        XCTAssertFalse(SpeechEvidenceGuard.analyze(samples16kHz: quiet).hasSpeechEvidence)
        await engine.ingestSamples(quiet + [Float](repeating: 0, count: 800))
        await engine.ingestSamples(Array(quiet.prefix(16_000)))
        let text = await engine.finishRecording()
        XCTAssertEqual(text, "Quiet speech Quiet speech")

        try engine.beginSyntheticSession()
        await engine.ingestSamples([Float](repeating: 0, count: 16_000))
        let silence = await engine.finishRecording()
        XCTAssertEqual(silence, "")
    }

    func testMissingOptionalDetectorUsesExistingEvidenceWithoutCreatingAStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ModelArtifactStore(modelsRootURL: root)
        let detector = store.speechActivity
        let installed = await detector.usesDetector
        XCTAssertFalse(installed)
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

    @MainActor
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
        let installed = await detector.usesDetector
        XCTAssertTrue(installed)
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
        let backend = NativeSpeechBackend.current(in: store)
        let preview = try await backend.preview(samples16kHz: samples)
        XCTAssertFalse(preview.isFinalQuality)
        let result = try await backend.transcribe(segment: samples)
        print("Quiet English recognition: \(result.text)")
        XCTAssertTrue(result.text.lowercased().contains("cabbage juice"), result.text)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = RealtimeDictationEngine(backend: backend, recoveryDirectoryURL: folder)
        try engine.beginSyntheticSession()
        // A 1,024-frame tap at 48 kHz delivers about 341 frames at 16 kHz.
        // Feeding the whole clip at once would put the split near the end.
        for start in stride(from: 0, to: samples.count, by: 341) {
            await engine.ingestSamples(Array(samples[start..<min(start + 341, samples.count)]))
        }
        let spoken = await engine.finishRecording()
        XCTAssertTrue(spoken.lowercased().contains("cabbage juice"), spoken)
        try engine.beginSyntheticSession()
        await engine.ingestSamples([Float](repeating: 0.00001, count: 16_000))
        let noSpeech = await engine.finishRecording()
        XCTAssertEqual(noSpeech, "")
    }
}
