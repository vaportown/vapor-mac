// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import AVFoundation
import VaporMacCore
@testable import VaporML

private struct SilentTranscriber: TranscriberBackend {
    let modelId = "meter-test"
    let attribution: String? = nil
    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String { "" }
}

private struct FailedTranscriber: TranscriberBackend {
    let modelId = "failure-test"
    let attribution: String? = nil
    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
        throw CocoaError(.fileReadCorruptFile)
    }
}

private struct PreviewTranscriber: TranscriberBackend {
    let modelId = "preview-test"
    let attribution: String? = nil
    let previewIsFinalQuality: Bool
    func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool) {
        ("already recognized", previewIsFinalQuality)
    }
    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
        isPartial ? "already recognized" : "fresh final"
    }
}

private actor DelayedSpeechConsumer: TranscriberBackend {
    nonisolated let modelId = "queue-test"
    nonisolated let attribution: String? = nil
    private var paused = true
    private var waiting: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { waiting != nil }
    private(set) var frames: [Int] = []

    func resume() {
        paused = false
        waiting?.resume()
        waiting = nil
    }

    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
        guard !isPartial else { return "" }
        if paused { await withCheckedContinuation { waiting = $0 } }
        frames.append(samples16kHz.count)
        return "segment" + String(Int(((samples16kHz.first ?? 0) * 16).rounded()))
    }
}

final class LocalSpeechTests: XCTestCase, @unchecked Sendable {
    func testMicrophoneDrainRetainsCapturedTailAcrossReleaseAndBoundsDelayedDelivery() {
        let delivery = MicrophoneDelivery(capacity: 4)
        XCTAssertTrue(delivery.offer([1, 2]))
        XCTAssertFalse(delivery.offer([3]))
        XCTAssertEqual(delivery.take(closing: false).chunks, [[1, 2], [3]])
        XCTAssertTrue(delivery.offer([4, 5]))
        let tail = delivery.take(closing: true)
        XCTAssertEqual(tail.chunks, [[4, 5]])
        XCTAssertFalse(tail.overran)
        XCTAssertFalse(delivery.offer([6]))
        XCTAssertTrue(delivery.take(closing: true).chunks.isEmpty)

        let delayed = MicrophoneDelivery(capacity: 2)
        XCTAssertTrue(delayed.offer([1, 2]))
        XCTAssertFalse(delayed.offer([3]))
        let bounded = delayed.take(closing: true)
        XCTAssertTrue(bounded.overran)
        XCTAssertEqual(bounded.chunks, [[1, 2]])
    }

    @MainActor
    func testLowInputHintDistinguishesQuietActivityFromPausesAndClearsOnRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = RealtimeDictationEngine(backend: SilentTranscriber(), recoveryDirectoryURL: dir)
        try engine.beginSyntheticSession()
        await engine.ingestSamples([Float](repeating: 0, count: 32_000))
        await engine.refreshPreviewNow()
        XCTAssertFalse(engine.lowInputLevel)
        await engine.finishRecording()

        try engine.beginSyntheticSession()
        let quiet: [Float] = (0..<16_000).map { $0.isMultiple(of: 160) ? 0.003 : 0.0005 }
        await engine.ingestSamples(quiet)
        await engine.refreshPreviewNow()
        XCTAssertFalse(engine.lowInputLevel)
        await engine.ingestSamples(quiet)
        await engine.refreshPreviewNow()
        XCTAssertTrue(engine.lowInputLevel)
        await engine.ingestSamples([Float](repeating: 0.1, count: 4_800))
        await engine.refreshPreviewNow()
        XCTAssertFalse(engine.lowInputLevel)
        await engine.finishRecording()
    }

    @MainActor
    func testLiveOverrunEndsTheInputOnceAndPreservesTheCapturedPrefix() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = RealtimeDictationEngine(backend: SilentTranscriber(), recoveryDirectoryURL: dir)
        try engine.beginSyntheticSession()
        let input = MicrophoneDelivery(capacity: 2)
        engine.captureStarted(input)
        var losses = 0
        engine.onCaptureLost = { losses += 1 }
        XCTAssertTrue(input.offer([0.2, 0.1]))
        XCTAssertFalse(input.offer([0.4]))
        engine.drainMicrophone(input, closing: false)
        XCTAssertFalse(engine.isCapturingAudio)
        XCTAssertEqual(losses, 1)
        XCTAssertEqual(engine.framesAwaitingRecognition, 2)
        XCTAssertNotNil(engine.lastError)
        engine.drainMicrophone(input, closing: false)
        let file = try XCTUnwrap(engine.activeRecoveryFileURL)
        XCTAssertNil(engine.interruptedRecordingURL)
        await engine.finishRecording()
        XCTAssertEqual(engine.interruptedRecordingURL, file)
        XCTAssertEqual(losses, 1)
        XCTAssertEqual(try AVAudioFile(forReading: file).length, 2)

        // A delayed callback from the lost input must not stop a subsequent take.
        try engine.beginSyntheticSession()
        let replacement = MicrophoneDelivery(capacity: 2)
        engine.captureStarted(replacement)
        engine.drainMicrophone(input, closing: false)
        XCTAssertTrue(engine.isCapturingAudio)
        XCTAssertNil(engine.lastError)
        XCTAssertTrue(replacement.offer([0.2, 0.1]))
        XCTAssertFalse(replacement.offer([0.1]))
        await engine.finishRecording()
        XCTAssertNotNil(engine.lastError)
        XCTAssertEqual(losses, 1)
    }

    func testLocalServiceReportsQualityForTheExactPreviewAndAcceptsLegacyReplies() async throws {
        let pcm = [Float](repeating: 0.2, count: 1_600)
        let request = MLTranscribeRequest(pcmBase64: pcm.withUnsafeBytes { Data($0).base64EncodedString() }, partialPreview: true)
        for quality in [true, false] {
            let server = VaporMLServer(transcriber: PreviewTranscriber(previewIsFinalQuality: quality))
            let reply = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe", body: try JSONEncoder().encode(request))
            XCTAssertEqual(reply.status, 200)
            let preview = try JSONDecoder().decode(MLTranscribeResponse.self, from: reply.data)
            XCTAssertEqual(preview.previewIsFinalQuality, quality)
            XCTAssertEqual(preview.text, "already recognized")
        }
        let old = Data(#"{"text":"prior preview","is_final":false,"model_id":"other","latency_ms":0}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(MLTranscribeResponse.self, from: old).previewIsFinalQuality)
    }

    @MainActor
    func testOnlyFinalQualityPreviewsCoveringTheLastSpeechCanCommit() async throws {
        for (canCommit, tail, expected): (Bool, Float, String) in [
            (true, 0, "already recognized"), (true, 0.2, "fresh final"), (false, 0, "fresh final")
        ] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = RealtimeDictationEngine(backend: PreviewTranscriber(previewIsFinalQuality: canCommit),
                                                 recoveryDirectoryURL: dir)
            try engine.beginSyntheticSession()
            await engine.ingestSamples(Array(repeating: 0.2, count: 1_600))
            await engine.refreshPreviewNow()
            await engine.ingestSamples(Array(repeating: tail, count: 320))
            let result = await engine.finishRecording()
            XCTAssertEqual(result, expected)
        }
    }
    func testUnixSocketHealthAndRestartInSharedStateDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("ml.sock").path
        let server = VaporMLServer()
        defer { server.stop() }
        for _ in 0..<2 {
            try server.startUnixSocket(path: path)
            let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
            XCTAssertEqual(permissions, 0o600)
            let competing = VaporMLServer()
            XCTAssertThrowsError(try competing.startUnixSocket(path: path))
            let client = Process()
            let output = Pipe()
            client.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            client.arguments = ["--silent", "--fail", "--max-time", "4", "--unix-socket", path, "http://localhost/v1/health"]
            client.standardOutput = output
            try client.run()
            client.waitUntilExit()
            XCTAssertEqual(client.terminationStatus, 0)
            let response = try JSONDecoder().decode(HealthResponse.self, from: output.fileHandleForReading.readDataToEndOfFile())
            XCTAssertEqual(response.status, "ok")
            server.stop()
        }
    }

    func testExplicitParakeetCannotSucceedWithoutItsWeights() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ModelArtifactStore(modelsRootURL: temp)
        let server = VaporMLServer(store: store, transcriber: CoreMLParakeetBackend(store: store))
        let samples = [Float](repeating: 0.1, count: 16_000)
        let audio = samples.withUnsafeBytes { Data($0).base64EncodedString() }
        let response = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe",
            body: try JSONEncoder().encode(MLTranscribeRequest(pcmBase64: audio)))
        XCTAssertEqual(response.status, 503)
    }

    @MainActor
    func testSlowRecognitionDrainsTenMinutesInBoundedSegmentsAndCaptureOrder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let consumer = DelayedSpeechConsumer()
        let engine = RealtimeDictationEngine(backend: consumer, recoveryDirectoryURL: dir)
        try engine.beginSyntheticSession()
        let limit = 6 * 16_000
        let values = (0..<100).map { $0 % 15 + 1 }
        func segment(_ value: Int) -> [Float] { Array(repeating: Float(value) / 16, count: limit) }
        // Exercise oversized producer chunks and normal incremental input with the consumer stalled.
        await engine.ingestSamples(values.prefix(2).flatMap(segment))
        for value in values.dropFirst(2) { await engine.ingestSamples(segment(value)) }
        // The persistent crash-recovery file is the only named file even under backpressure.
        let directoryContents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(directoryContents.count, 1)
        XCTAssertTrue(directoryContents[0].hasSuffix(".caf"))
        await consumer.resume()
        let text = await engine.finishRecording()
        XCTAssertEqual(text, values.map { "segment" + String($0) }.joined(separator: " "))
        let frames = await consumer.frames
        XCTAssertEqual(frames, Array(repeating: limit, count: 100))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @MainActor
    func testRecoveryWaitsForTheDraftToConfirmDelivery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = RealtimeDictationEngine(backend: PreviewTranscriber(previewIsFinalQuality: false),
                                             recoveryDirectoryURL: directory)
        try engine.beginSyntheticSession()
        let file = try XCTUnwrap(engine.activeRecoveryFileURL)
        XCTAssertNil(engine.pendingDeliveryID)
        XCTAssertNil(engine.undeliveredRecordingURL)
        await engine.ingestSamples(Array(repeating: 0.25, count: 1_600))
        let words = await engine.finishRecording(keepRecoveryFile: true)
        XCTAssertEqual(words, "fresh final")
        let id = try XCTUnwrap(engine.pendingDeliveryID)
        XCTAssertEqual(engine.undeliveredRecordingURL, file)
        XCTAssertNil(engine.interruptedRecordingURL)
        XCTAssertEqual(try AVAudioFile(forReading: file).length, 1_600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(engine.acknowledgeDelivery(UUID()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(engine.acknowledgeDelivery(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(engine.pendingDeliveryID)
        XCTAssertNil(engine.undeliveredRecordingURL)
        XCTAssertNil(engine.activeRecoveryFileURL)
        XCTAssertFalse(engine.acknowledgeDelivery(id))
    }

    @MainActor
    func testLateDeliveryCannotRemoveAnotherRecordingOrAReplacedFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = RealtimeDictationEngine(backend: SilentTranscriber(), recoveryDirectoryURL: directory)
        try engine.beginSyntheticSession()
        await engine.ingestSamples([0.25])
        await engine.finishRecording(keepRecoveryFile: true)
        let first = try XCTUnwrap(engine.activeRecoveryFileURL)
        let oldID = try XCTUnwrap(engine.pendingDeliveryID)
        // The first draft could not be saved. A later receipt must not clear the next take.
        try engine.beginSyntheticSession()
        XCTAssertNil(engine.pendingDeliveryID)
        XCTAssertNil(engine.undeliveredRecordingURL)
        XCTAssertFalse(engine.acknowledgeDelivery(oldID))
        await engine.ingestSamples([0.5])
        await engine.finishRecording(keepRecoveryFile: true)
        let second = try XCTUnwrap(engine.activeRecoveryFileURL)
        let id = try XCTUnwrap(engine.pendingDeliveryID)
        XCTAssertNotEqual(oldID, id)
        XCTAssertFalse(engine.acknowledgeDelivery(oldID))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(engine.undeliveredRecordingURL, second)
        let replacement = Data("another file".utf8)
        try replacement.write(to: second, options: .atomic)
        XCTAssertNil(engine.undeliveredRecordingURL)
        XCTAssertFalse(engine.acknowledgeDelivery(id))
        XCTAssertEqual(try Data(contentsOf: second), replacement)
    }

    @MainActor
    func testFailedRecognitionCannotAcknowledgeADraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = RealtimeDictationEngine(backend: FailedTranscriber(), recoveryDirectoryURL: directory)
        try engine.beginSyntheticSession()
        let file = try XCTUnwrap(engine.activeRecoveryFileURL)
        await engine.ingestSamples(Array(repeating: 0.25, count: 1_600))
        await engine.finishRecording(keepRecoveryFile: true)
        XCTAssertNotNil(engine.lastError)
        XCTAssertNil(engine.pendingDeliveryID)
        XCTAssertNil(engine.undeliveredRecordingURL)
        XCTAssertFalse(engine.acknowledgeDelivery(UUID()))
        XCTAssertEqual(try AVAudioFile(forReading: file).length, 1_600)
        XCTAssertEqual(engine.interruptedRecordingURL, file)
        try Data("replacement".utf8).write(to: file, options: .atomic)
        XCTAssertNil(engine.interruptedRecordingURL)
    }

    @MainActor
    func testExpiredSpeechFinalizationKeepsAudioAndDropsLateAndQueuedTranscripts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let consumer = DelayedSpeechConsumer()
        let engine = RealtimeDictationEngine(backend: consumer, recoveryDirectoryURL: dir)
        try engine.beginSyntheticSession()
        let audio = Array(repeating: Float(0.25), count: 2 * 6 * 16_000)
        await engine.ingestSamples(audio)
        let recovery = try XCTUnwrap(engine.activeRecoveryFileURL)
        var updates: [String] = []
        engine.onTranscriptUpdate = { text, _ in updates.append(text) }
        let finishing = Task { await engine.finishRecording(keepRecoveryFile: true) }
        while !engine.isFinishing { await Task.yield() }
        while !(await consumer.isWaiting) { await Task.yield() }
        engine.interruptFinalization()
        engine.interruptFinalization()
        // The UI must be able to finish the draft and offer the closed file even
        // when the recognizer ignores cancellation and has not returned.
        XCTAssertEqual(updates, [""])
        XCTAssertNil(engine.pendingDeliveryID)
        XCTAssertNil(engine.undeliveredRecordingURL)
        XCTAssertEqual(engine.interruptedRecordingURL, recovery)
        XCTAssertEqual(try AVAudioFile(forReading: recovery).length, Int64(audio.count))
        let result = await finishing.value
        XCTAssertEqual(result, "")
        XCTAssertTrue(engine.isFinishing)
        XCTAssertThrowsError(try engine.beginSyntheticSession())
        await consumer.resume()
        while engine.isFinishing { await Task.yield() }
        XCTAssertFalse(engine.isFinishing)
        let decoded = await consumer.frames
        XCTAssertEqual(decoded, [6 * 16_000])
        XCTAssertEqual(updates, [""])
        XCTAssertNil(engine.pendingDeliveryID)
        XCTAssertNotNil(engine.lastError)
        XCTAssertEqual(engine.framesAwaitingRecognition, audio.count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.path))
        XCTAssertEqual(engine.interruptedRecordingURL, recovery)

        try engine.beginSyntheticSession()
        XCTAssertNil(engine.interruptedRecordingURL)
        await engine.ingestSamples(Array(audio.prefix(1_600)))
        var processed = 0
        engine.onFinalizationProgress = { done, total in
            XCTAssertLessThanOrEqual(done, total)
            processed = done
        }
        let retry = await engine.finishRecording()
        XCTAssertEqual(retry, "segment4")
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(processed, 1600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.path))
    }

    @MainActor
    func testWaveformMeasuresPCMAndRetainsOnlyTheLatestTwentyFourBars() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = RealtimeDictationEngine(backend: SilentTranscriber(), recoveryDirectoryURL: dir)
        try engine.beginSyntheticSession()
        await engine.ingestSamples(Array(repeating: 0, count: 24 * 800))
        await engine.ingestSamples(Array(repeating: 0.25, count: 800))
        XCTAssertEqual(engine.waveformLevels, Array(repeating: 0, count: 23) + [0.5])
        _ = await engine.finishRecording()
    }

    func testMalformedAudioIsRejectedBeforeRecognition() async throws {
        let server = VaporMLServer()
        for payload in [MLTranscribeRequest(pcmBase64: "???"), MLTranscribeRequest(pcmBase64: "AQ=="),
                        MLTranscribeRequest(pcmBase64: "AAAAAA==", sampleRateHz: 44_100)] {
            let response = await server.dispatchHTTP(method: "POST", path: "/v1/ml/transcribe", body: try JSONEncoder().encode(payload))
            XCTAssertEqual(response.status, 400)
        }
    }

    /// Opt-in qualification against pinned model bytes and an owned 16 kHz mono speech fixture.
    @MainActor
    func testPinnedParakeetRecognizesSpokenPhrase() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["VAPOR_SPEECH_QUALIFICATION_STORE"],
              let input = environment["VAPOR_SPEECH_QUALIFICATION_FILE"] else {
            throw XCTSkip("Requires explicit qualification model store and speech fixture")
        }
        let store = ModelArtifactStore(modelsRootURL: URL(fileURLWithPath: root))
        try await store.installDictationModel()
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: input), commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try XCTUnwrap(buffer.floatChannelData?[0])
        let samples = Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CoreMLParakeetBackend(store: store)
        let segment = try await backend.transcribe(segment: samples)
        let words = try XCTUnwrap(segment.words)
        let spellings = words.map(\.text).joined(separator: " ").lowercased()
        XCTAssertTrue(spellings.contains("silver") && spellings.contains("river"))
        XCTAssertTrue(words.allSatisfy {
            $0.startMs >= 0 && $0.endMs >= $0.startMs && $0.endMs <= Int64(samples.count / 16)
                && $0.confidence.map { (0...1).contains($0) } == true && $0.language == nil
        })
        let engine = RealtimeDictationEngine(backend: backend, recoveryDirectoryURL: dir)
        try engine.beginSyntheticSession()
        await engine.ingestSamples(samples)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(60)
        while engine.uncommittedPreview.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(engine.uncommittedPreview.isEmpty, "The real recognizer must produce a preview")
        let start = clock.now
        let text = await engine.finishRecording()
        let elapsed = start.duration(to: clock.now)
        print("Parakeet release after final-quality preview: \(elapsed)")
        XCTAssertLessThan(elapsed, .milliseconds(50))
        XCTAssertTrue(text.lowercased().contains("silver"), text)
        XCTAssertTrue(text.lowercased().contains("river"), text)
    }
}
