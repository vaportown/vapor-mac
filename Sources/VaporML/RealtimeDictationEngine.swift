// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Darwin
import FluidAudio
import os
import Foundation
import Observation
import VaporMacCore

// MARK: - Pluggable 16 kHz Mono Transcriber Backend

public protocol TranscriberBackend: Sendable {
    var modelId: String { get }
    var attribution: String? { get }
    /// The quality flag describes this exact result, including when a service selects the model.
    func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool)
    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String
    /// Return final words after checking speech evidence. A backend with a voice
    /// detector can recognize quiet speech that the default energy check rejects.
    func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript
}

public extension TranscriberBackend {
    func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript {
        let raw = try await transcribe(samples16kHz: segment, isPartial: false)
        return SpeechSegmentTranscript(text: SpeechEvidenceGuard.filter(transcript: raw, samples16kHz: segment))
    }

    func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool) {
        (try await transcribe(samples16kHz: samples16kHz, isPartial: true), false)
    }
}

/// Silence & low-energy phantom token hallucination guard (ported from `yaptake`).
public enum SpeechEvidenceGuard {
    public static let minimumRMS: Float = 0.0008
    public static let minimumActiveFrameRatio: Double = 0.035
    public static let activeFramePeakThreshold: Float = 0.002

    private static let knownSilenceHallucinations: Set<String> = [
        "thank you",
        "thank you.",
        "thanks for watching",
        "thanks for watching.",
        "you",
        "bye",
        "...",
        "[blank_audio]",
        "(silence)",
    ]

    public struct Evidence: Equatable, Sendable {
        public let rms: Float
        public let peak: Float
        public let activeFrameRatio: Double
        public let hasSpeechEvidence: Bool
    }

    public static func analyze(samples16kHz: [Float]) -> Evidence {
        guard !samples16kHz.isEmpty else {
            return Evidence(rms: 0, peak: 0, activeFrameRatio: 0, hasSpeechEvidence: false)
        }
        var sumSq: Double = 0
        var peak: Float = 0
        let frameSize = 320 // 20 ms @ 16 kHz
        var totalFrames = 0
        var activeFrames = 0

        var idx = 0
        while idx < samples16kHz.count {
            let end = min(idx + frameSize, samples16kHz.count)
            var framePeak: Float = 0
            for s in samples16kHz[idx..<end] {
                let a = abs(s)
                if a > framePeak { framePeak = a }
                sumSq += Double(s * s)
            }
            if framePeak > peak { peak = framePeak }
            totalFrames += 1
            if framePeak >= activeFramePeakThreshold {
                activeFrames += 1
            }
            idx = end
        }

        let rms = Float(sqrt(sumSq / Double(samples16kHz.count)))
        let ratio = totalFrames > 0 ? Double(activeFrames) / Double(totalFrames) : 0
        let valid = rms >= minimumRMS && ratio >= minimumActiveFrameRatio
        return Evidence(rms: rms, peak: peak, activeFrameRatio: ratio, hasSpeechEvidence: valid)
    }

    /// Returns sanitized text, or `""` when silence / phantom hallucinations are detected.
    public static func filter(transcript: String, samples16kHz: [Float]) -> String {
        filter(transcript: transcript, evidence: analyze(samples16kHz: samples16kHz))
    }

    static func filter(transcript: String, evidence: Evidence) -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard evidence.hasSpeechEvidence else { return "" }

        let lowered = trimmed.lowercased()
        if knownSilenceHallucinations.contains(lowered) && evidence.activeFrameRatio < 0.15 {
            return ""
        }
        return trimmed
    }
}

/// CoreML Apple Neural Engine (`cpuAndNeuralEngine`) loader for `FluidInference/parakeet-ultra-coreml`
/// (`CC-BY-4.0`, NVIDIA Parakeet TDT 0.6B v3) stored in `HranessModels`.
public actor CoreMLParakeetBackend: TranscriberBackend {
    public static let shared = CoreMLParakeetBackend()
    public nonisolated let modelId = ParakeetArtifacts.model
    public nonisolated let attribution: String? = ModelArtifactStore.parakeetAttribution
    private let store: ModelArtifactStore
    private var manager: AsrManager?
    private var idleEviction: Task<Void, Never>?
    private var activeRequests = 0
    public init(store: ModelArtifactStore = .shared) { self.store = store }

    private func loadManager() throws -> AsrManager {
        if let manager { return manager }
        let sharedStore = ModelStore(root: store.modelsRootURL)
        let manifest = ParakeetArtifacts.manifest
        guard let root = try sharedStore.verifiedEntry(for: manifest) else {
            throw ModelArtifactStore.ArtifactError.missingArtifact(ParakeetArtifacts.model)
        }
        try store.recordInstalledModels()
        let models = try AsrModels.loadLocal(from: root, version: .ultra)
        let loaded = AsrManager(config: .default, models: models)
        manager = loaded
        return loaded
    }

    public func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool) {
        (try await transcribe(samples16kHz: samples16kHz, isPartial: false), await !store.speechActivity.usesDetector)
    }

    public func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
        try await recognize(samples16kHz, wordTimings: false).text
    }

    public func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript {
        try await recognize(segment, wordTimings: true)
    }

    private func recognize(_ samples16kHz: [Float], wordTimings: Bool) async throws -> SpeechSegmentTranscript {
        let evidence = wordTimings ? try await store.speechActivity.evidence(for: samples16kHz) : SpeechEvidenceGuard.analyze(samples16kHz: samples16kHz)
        guard evidence.hasSpeechEvidence else {
            return SpeechSegmentTranscript(text: "", words: wordTimings ? [] : nil)
        }
        idleEviction?.cancel()
        activeRequests += 1
        defer {
            activeRequests -= 1
            if activeRequests == 0 {
                let delay = Duration.seconds(store.idleEvictionSeconds)
                idleEviction = Task { [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    await self?.releaseIfIdle()
                }
            }
        }
        let recognizer = try loadManager()
        var state = TdtDecoderState.make(decoderLayers: await recognizer.decoderLayerCount)
        let padded = samples16kHz + Array(repeating: Float.zero, count: max(0, 16_000 - samples16kHz.count))
        let result = try await recognizer.transcribe(padded, decoderState: &state)
        let text = SpeechEvidenceGuard.filter(transcript: result.text, evidence: evidence)
        guard wordTimings, !text.isEmpty else {
            return SpeechSegmentTranscript(text: text, words: wordTimings ? [] : nil)
        }
        return SpeechSegmentTranscript(text: text, words: Self.words(for: result, frames: samples16kHz.count))
    }

    static func words(for result: ASRResult, frames: Int) -> [SpokenWord]? {
        guard let tokens = result.tokenTimings, !tokens.isEmpty else { return nil }
        var words: [SpokenWord] = []
        var piece = ""
        var start = 0.0
        var end = 0.0
        var confidence: Float?

        func flush() -> Bool {
            let text = piece.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return true }
            guard let word = SpokenWord(recognized: text, startSeconds: start, endSeconds: end,
                                        frames: frames, confidence: confidence) else { return false }
            words.append(word)
            return true
        }

        for token in tokens where !token.token.isEmpty && token.token != "<blank>" && token.token != "<pad>" {
            guard token.startTime.isFinite, token.endTime.isFinite,
                  token.startTime >= 0, token.endTime >= token.startTime else { return nil }
            let score = (0...1).contains(token.confidence) ? token.confidence : nil
            if piece.isEmpty || isWordBoundary(token.token) {
                guard flush() else { return nil }
                piece = stripWordBoundaryPrefix(token.token)
                start = token.startTime
                confidence = score
            } else {
                piece += token.token
                // A word uses the least confident of its emitted subwords.
                confidence = confidence.flatMap { previous in score.map { min(previous, $0) } }
            }
            end = token.endTime
        }
        return flush() && !words.isEmpty ? words : nil
    }
    private func releaseIfIdle() {
        guard activeRequests == 0, !Task.isCancelled else { return }
        manager = nil
        idleEviction = nil
    }
}

// MARK: - Realtime Hold-to-Speak Dictation Engine (`300ms` rolling preview + `3.5s` quiet-trough commit)

/// One pending delivery per recording. The audio tap never waits on the main actor or disk.
final class MicrophoneDelivery: Sendable {
    private struct Pending: Sendable {
        var chunks: [[Float]] = []
        var count = 0
        var overran = false
        var closed = false
    }
    private let pending = OSAllocatedUnfairLock(initialState: Pending())
    private let capacity: Int
    init(capacity: Int) { self.capacity = capacity }

    /// Only the first queued buffer needs to schedule a main-actor delivery.
    func offer(_ samples: [Float]) -> Bool {
        pending.withLock { state in
            guard !state.closed, !state.overran, !samples.isEmpty else { return false }
            let schedule = state.chunks.isEmpty
            if samples.count > capacity - state.count {
                state.overran = true
            } else {
                state.chunks.append(samples)
                state.count += samples.count
            }
            return schedule
        }
    }

    func take(closing: Bool) -> (chunks: [[Float]], overran: Bool) {
        pending.withLock { state in
            if closing { state.closed = true }
            let result = (state.chunks, state.overran)
            state.chunks = []
            state.count = 0
            return result
        }
    }
}

/// Hold-to-speak live dictation engine shared across `VaporApp` (macOS) and `VaporIOS` (iOS/iPadOS).
///
/// Key invariants:
/// - **16 kHz mono Float32** ring buffer + crash-safe `.caf` recovery file.
/// - **300 ms** rolling uncommitted tail (`<= 6.0s`) preview callback for instant partial composer text.
/// - **3.5 s** quiet-trough (`peak <= 0.0005` over `25 ms` = 400 samples) word commitment ported from `SpongeNotes`.
/// - **`SpeechEvidenceGuard`** silence hallucination filter ported from `yaptake`.
@MainActor
@Observable
public final class RealtimeDictationEngine {
    public static let sampleRate: Int = 16_000
    public static let previewIntervalMs: UInt64 = 300
    public static let maxRollingTailSeconds: Double = 6.0
    public static let commitHorizonSeconds: Double = 3.5
    public static let quietTroughWindowSamples: Int = 400 // 25 ms @ 16 kHz
    public static let quietTroughPeakThreshold: Float = 0.0005

    public private(set) var isRecording = false
    /// True while the audio input is held. It drops the moment capture stops, before the
    /// rest of the recording is recognised.
    public private(set) var isCapturingAudio = false
    public private(set) var committedText = ""
    public private(set) var uncommittedPreview = ""
    public var activeRecoveryFileURL: URL? { recoveryFile?.url }
    /// Never pick a recording by scanning the cache, which can hold other drafts.
    private var closedRecordingURL: URL? {
        guard !isRecording, recoveryAudioFile == nil,
              let recoveryFile, recoveryFile.matchesOriginal else { return nil }
        return recoveryFile.url
    }
    /// An interrupted take is ready to export as soon as its writer closes.
    public var interruptedRecordingURL: URL? { lastError == nil ? nil : closedRecordingURL }
    /// Recognition succeeded, but the draft has not confirmed a durable save yet.
    public var undeliveredRecordingURL: URL? { pendingDeliveryID == nil ? nil : closedRecordingURL }
    public private(set) var lowInputLevel = false
    /// Available only when recognition succeeded and the caller kept the audio for delivery.
    public private(set) var pendingDeliveryID: UUID?
    public private(set) var waveformLevels: [Float] = []
    private var meterPeak: Float = 0
    private var meterSamples = 0

    /// Combined prompt transcript (`committedText` + `uncommittedPreview`).
    public var liveTranscript: String {
        switch (committedText.isEmpty, uncommittedPreview.isEmpty) {
        case (true, true): return ""
        case (false, true): return committedText
        case (true, false): return uncommittedPreview
        case (false, false): return "\(committedText) \(uncommittedPreview)"
        }
    }

    public var onTranscriptUpdate: (@MainActor (_ committed: String, _ preview: String) -> Void)?

    public var onFinalizationProgress: (@MainActor (_ processedFrames: Int, _ totalFrames: Int) -> Void)?
    /// A lost device, stopped engine, or input overrun ended capture. The owner
    /// finishes recognition and saves the words that arrived before the interruption.
    public var onCaptureLost: (@MainActor () -> Void)?
    @ObservationIgnored private var captureObservers: [any NSObjectProtocol] = []
    private var processedFrames = 0
    private var interrupted = false
    public var framesAwaitingRecognition: Int { max(0, totalIngestedSamples - processedFrames) }

    private let backend: any TranscriberBackend
    private let recoveryDirectoryURL: URL
    private var uncommittedSamples: [Float] = []
    private var lastPreviewElapsedMs: UInt64 = 0
    private var totalIngestedSamples: Int = 0

    private var audioEngine: AVAudioEngine?
    private var microphoneDelivery: MicrophoneDelivery?
    private var recoveryAudioFile: AVAudioFile?
    private var recoveryFile: RecoveryFile?
    private var previewTimerTask: Task<Void, Never>?
    private var finalTask: Task<Void, Never>?
    @ObservationIgnored private var finalizationWaiter: CheckedContinuation<Void, Never>?
    private var queuedSegments: SpeechSegmentQueue?
    private var revision: UInt64 = 0
    private var previewSampleCount = 0
    private var previewIsFinalQuality = false
    public private(set) var lastError: String?
    private var finalizing = false
    /// An expired take can be delivered before its recognizer accepts cancellation.
    /// Keep this engine unavailable until both operations have left the take.
    public var isFinishing: Bool { finalizing || (interrupted && finalTask != nil) }

    public init(
        backend: (any TranscriberBackend)? = nil,
        recoveryDirectoryURL: URL? = nil
    ) {
        self.backend = backend ?? NativeSpeechBackend.current()
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        self.recoveryDirectoryURL = recoveryDirectoryURL
            ?? caches.appendingPathComponent("town.vapor.app/dictation-recovery", isDirectory: true)
    }

    // MARK: - Quiet-Trough Finder (Pure & Deterministic)

    /// Finds the latest `25 ms` (`400`-sample) quiet trough (`peak <= 0.0005`) at or after `minSampleIndex`
    /// so continuous speech commits cleanly between words without slicing syllables.
    public static func findQuietTroughSplitIndex(
        in samples: [Float],
        minSampleIndex: Int = Int(commitHorizonSeconds * Double(sampleRate)),
        windowSamples: Int = quietTroughWindowSamples,
        peakThreshold: Float = quietTroughPeakThreshold
    ) -> Int? {
        guard samples.count >= minSampleIndex, windowSamples > 0, samples.count >= windowSamples else {
            return nil
        }
        let searchStart = max(0, minSampleIndex - windowSamples)
        let searchEnd = samples.count - windowSamples
        guard searchEnd >= searchStart else { return nil }

        var cursor = searchEnd
        while cursor >= searchStart {
            var windowPeak: Float = 0
            for i in cursor..<(cursor + windowSamples) {
                let mag = abs(samples[i])
                if mag > windowPeak {
                    windowPeak = mag
                    if windowPeak > peakThreshold { break }
                }
            }
            if windowPeak <= peakThreshold {
                return cursor + (windowSamples / 2)
            }
            cursor -= max(1, windowSamples / 2)
        }
        return nil
    }

    // MARK: - Deterministic Synthetic / Live Audio Ingestion

    public func beginSyntheticSession() throws {
        guard !isRecording, !isFinishing else { throw CocoaError(.userCancelled) }
        revision &+= 1
        lastError = nil
        lowInputLevel = false
        committedText = ""
        uncommittedPreview = ""
        previewSampleCount = 0
        waveformLevels.removeAll(keepingCapacity: true)
        meterSamples = 0
        meterPeak = 0
        uncommittedSamples.removeAll(keepingCapacity: true)
        lastPreviewElapsedMs = 0
        totalIngestedSamples = 0
        processedFrames = 0
        interrupted = false
        pendingDeliveryID = nil
        recoveryFile = nil
        try openRecoveryFile()
        isRecording = true
    }

    /// Feeds 16 kHz mono Float32 samples into the ring buffer, persists to the crash-safe `.caf`
    /// recovery file, commits at `>= 3.5s` quiet troughs, and triggers `300 ms` rolling tail previews.
    public func ingestSamples(_ chunk: [Float]) async {
        ingestCapturedSamples(chunk)
    }

    private func ingestCapturedSamples(_ chunk: [Float]) {
        guard isRecording, !chunk.isEmpty else { return }
        // A 50 ms peak per bar keeps the meter tied to captured PCM and bounded in memory.
        for sample in chunk {
            meterPeak = max(meterPeak, abs(sample))
            meterSamples += 1
            if meterSamples == Self.sampleRate / 20 {
                if waveformLevels.count == 24 { waveformLevels.removeFirst() }
                waveformLevels.append(min(1, meterPeak.squareRoot()))
                meterSamples = 0
                meterPeak = 0
            }
        }
        totalIngestedSamples += chunk.count
        writeRecoverySamples(chunk)
        let limit = Int(Self.maxRollingTailSeconds * Double(Self.sampleRate))
        var remaining = chunk[...]
        while !remaining.isEmpty {
            let batch = remaining.prefix(limit - uncommittedSamples.count)
            uncommittedSamples.append(contentsOf: batch)
            remaining = remaining.dropFirst(batch.count)
            if let cut = Self.findQuietTroughSplitIndex(in: uncommittedSamples) ?? (uncommittedSamples.count == limit ? limit : nil) {
                enqueueCommit(Array(uncommittedSamples.prefix(cut)))
                uncommittedSamples.removeFirst(cut)
                revision &+= 1
                uncommittedPreview = ""
                previewSampleCount = 0
            }
        }
        let elapsed = UInt64(totalIngestedSamples) * 1000 / UInt64(Self.sampleRate)
        if elapsed >= lastPreviewElapsedMs + Self.previewIntervalMs, previewTimerTask == nil {
            lastPreviewElapsedMs = elapsed
            let epoch = revision
            previewTimerTask = Task {
                await refreshPreviewNow()
                if !Task.isCancelled, revision == epoch || isRecording { previewTimerTask = nil }
            }
        }
    }

    private func enqueueCommit(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        if finalTask != nil {
            do {
                if queuedSegments == nil { queuedSegments = try SpeechSegmentQueue(in: recoveryDirectoryURL) }
                try queuedSegments?.append(samples)
            } catch { lastError = error.localizedDescription }
            return
        }
        finalTask = Task {
            defer {
                queuedSegments = nil
                finalTask = nil
                resumeFinalization()
            }
            var next: [Float]? = samples
            while let segment = next, !Task.isCancelled {
                do {
                    let result = try await backend.transcribe(segment: segment)
                    guard !Task.isCancelled else { return }
                    appendCommitted(result.text)
                    processedFrames += segment.count
                    if isFinishing { onFinalizationProgress?(processedFrames, totalIngestedSamples) }
                } catch {
                    guard !Task.isCancelled else { return }
                    lastError = error.localizedDescription
                }
                do {
                    next = try queuedSegments?.pop(maxFrames: Int(Self.maxRollingTailSeconds * Double(Self.sampleRate)))
                } catch {
                    lastError = error.localizedDescription
                    return
                }
            }
        }
    }

    public func refreshPreviewNow() async {
        let snapshot = uncommittedSamples
        let epoch = revision
        guard !snapshot.isEmpty else { return }
        let evidence = SpeechEvidenceGuard.analyze(samples16kHz: snapshot)
        // Give the speaker time to adjust the microphone. A quiet signal is
        // not evidence of speech, and a pause should never trigger a warning.
        if snapshot.count >= 2 * Self.sampleRate || evidence.hasSpeechEvidence {
            lowInputLevel = evidence.rms < SpeechEvidenceGuard.minimumRMS
                && evidence.activeFrameRatio >= SpeechEvidenceGuard.minimumActiveFrameRatio
        }
        guard let result = try? await backend.preview(samples16kHz: snapshot),
              !Task.isCancelled, isRecording, revision == epoch,
              snapshot.count >= previewSampleCount else { return }
        uncommittedPreview = SpeechEvidenceGuard.filter(transcript: result.text, evidence: evidence)
        previewIsFinalQuality = result.isFinalQuality
        previewSampleCount = snapshot.count
        onTranscriptUpdate?(committedText, uncommittedPreview)
    }

    /// Stops capture and recognises what is left.
    /// - Parameter keepRecoveryFile: keep the recovery recording after a clean finish, for a
    ///   caller that could not deliver the text where it was asked for.
    @discardableResult
    public func finishRecording(keepRecoveryFile: Bool = false) async -> String {
        guard isRecording else { return committedText }
        finalizing = true
        defer { finalizing = false }
        stopHardwareAudioEngine()
        if let microphoneDelivery {
            drainMicrophone(microphoneDelivery, closing: true)
            self.microphoneDelivery = nil
        }
        isRecording = false
        revision &+= 1
        previewTimerTask?.cancel()
        previewTimerTask = nil
        // Once a final-quality preview covers the last spoken sample, releasing the
        // key only commits its text. New speech always gets a fresh final decode.
        let suffix = uncommittedSamples.dropFirst(previewSampleCount)
        let reusePreview = previewIsFinalQuality && previewSampleCount > 0
            && !uncommittedPreview.isEmpty
            && suffix.count <= Self.sampleRate * Int(Self.previewIntervalMs) / 1000
            && suffix.allSatisfy { abs($0) <= Self.quietTroughPeakThreshold }
        let finishedPreview = reusePreview ? uncommittedPreview : nil
        if !reusePreview { enqueueCommit(uncommittedSamples) }
        uncommittedSamples.removeAll()
        // A model call may ignore cancellation. Either draining the queue or
        // closing the file on expiry releases the caller, whichever comes first.
        if finalTask != nil {
            await withCheckedContinuation { finalizationWaiter = $0 }
        }
        // Expiry already closed the file and delivered the last confirmed words.
        guard !interrupted else { return committedText }
        uncommittedPreview = ""
        if let finishedPreview { appendCommitted(finishedPreview) }
        if lastError == nil { onFinalizationProgress?(totalIngestedSamples, totalIngestedSamples) }
        recoveryAudioFile = nil
        if lastError == nil, !keepRecoveryFile { closeAndRemoveRecoveryFile() }
        onTranscriptUpdate?(committedText, "")
        if lastError == nil, keepRecoveryFile, recoveryFile != nil { pendingDeliveryID = UUID() }
        return committedText
    }

    private func resumeFinalization() {
        let waiter = finalizationWaiter
        finalizationWaiter = nil
        waiter?.resume()
    }

    /// Call only after the draft containing this take has been saved. A delayed save
    /// can neither remove the next take nor substitute a different file for this one.
    @discardableResult
    public func acknowledgeDelivery(_ id: UUID) -> Bool {
        guard !isRecording, !isFinishing, pendingDeliveryID == id,
              lastError == nil, !interrupted else { return false }
        return closeAndRemoveRecoveryFile()
    }

    /// Stops pending recognition when the OS expires the task, retaining the private recovery recording.
    public func interruptFinalization() {
        guard isFinishing, !interrupted else { return }
        interrupted = true
        lastError = "Dictation was interrupted. The recording is saved on this device."
        finalTask?.cancel()
        queuedSegments = nil
        // The OS can suspend us as soon as its expiration handler returns. A model
        // call may ignore cancellation, so close the CAF and publish the text here.
        recoveryAudioFile = nil
        uncommittedPreview = ""
        onTranscriptUpdate?(committedText, "")
        resumeFinalization()
    }

    // MARK: - Live Microphone Hold-to-Speak (`AVAudioEngine`)

    public func startMicrophoneCapture() throws {
        guard !isRecording else { return }
        guard !isFinishing else { throw CocoaError(.userCancelled) }
        try MediaAudioSession.shared.beginRecording(self)
        defer { if audioEngine == nil { MediaAudioSession.shared.endRecording(self) } }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        defer {
            if audioEngine == nil { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        }
        #endif
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let targetFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Double(Self.sampleRate),
                  channels: 1,
                  interleaved: false
              ),
              let converter = AVAudioConverter(from: hwFormat, to: targetFormat)
        else { throw CocoaError(.featureUnsupported) }

        try beginSyntheticSession()
        let delivery = MicrophoneDelivery(capacity: Int(Self.maxRollingTailSeconds) * Self.sampleRate)
        let receive: @Sendable ([Float]) -> Void = { [weak self] samples in
            if delivery.offer(samples) {
                Task { @MainActor in self?.drainMicrophone(delivery, closing: false) }
            }
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat,
            block: Self.makeTap(converter, hwFormat, targetFormat, receive: receive))
        engine.prepare()
        do { try engine.start() } catch {
            inputNode.removeTap(onBus: 0)
            _ = delivery.take(closing: true)
            closeAndRemoveRecoveryFile()
            isRecording = false
            throw error
        }
        audioEngine = engine
        captureStarted(delivery)
        // A device change stops the hardware engine. Report it, so the control stops
        // saying it listens and the caller finishes the recording.
        let captureLost: @Sendable () -> Void = { [weak self, weak delivery] in
            Task { @MainActor in
                // A queued notification belongs to just one physical input.
                guard let delivery else { return }
                self?.inputLost(delivery)
            }
        }
        let center = NotificationCenter.default
        captureObservers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { note in
            if (note.object as? AVAudioEngine)?.isRunning == false { captureLost() }
        })
        #if os(iOS)
        for event in [AVAudioSession.mediaServicesWereLostNotification, AVAudioSession.mediaServicesWereResetNotification] {
            captureObservers.append(center.addObserver(forName: event, object: nil, queue: .main) { _ in captureLost() })
        }
        captureObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { note in
            guard let value = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: value) else { return }
            if reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory { captureLost() }
        })
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            captureObservers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: .main) { _ in
                captureLost()
            })
            return
        }
        #endif
        observeInterruption(session, lost: captureLost)
        #endif
    }

    #if os(iOS)
    @available(iOS, deprecated: 27)
    private func observeInterruption(_ session: AVAudioSession, lost: @escaping @Sendable () -> Void) {
        captureObservers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.began.rawValue { lost() }
        })
    }
    #endif

    func captureStarted(_ delivery: MicrophoneDelivery) {
        microphoneDelivery = delivery
        isCapturingAudio = true
    }

    private func inputLost(_ delivery: MicrophoneDelivery) {
        guard microphoneDelivery === delivery, isCapturingAudio, !isFinishing else { return }
        stopHardwareAudioEngine()
        onCaptureLost?()
    }

    func drainMicrophone(_ delivery: MicrophoneDelivery, closing: Bool) {
        guard microphoneDelivery === delivery else { return }
        let batch = delivery.take(closing: closing)
        for chunk in batch.chunks { ingestCapturedSamples(chunk) }
        if batch.overran {
            lastError = "Recording stopped because Vapor couldn’t keep up. Review the words captured so far."
            if !closing { inputLost(delivery) }
        }
    }

    nonisolated private static func makeTap(_ converter: AVAudioConverter, _ hwFormat: AVAudioFormat,
                                 _ targetFormat: AVAudioFormat, receive: @escaping @Sendable ([Float]) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let ratio = targetFormat.sampleRate / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }
            var error: NSError?
            let input = OSAllocatedUnfairLock(uncheckedState: Optional(buffer))
            converter.convert(to: converted, error: &error) { _, outStatus in
                input.withLockUnchecked { next in
                    outStatus.pointee = next == nil ? .noDataNow : .haveData
                    defer { next = nil }
                    return next
                }
            }
            guard error == nil, converted.frameLength > 0,
                  let ch = converted.floatChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: ch, count: Int(converted.frameLength)))
            receive(samples)
        }
    }

    /// Releases the audio input at once. `finishRecording` then recognises what was heard.
    public func stopCapture() {
        stopHardwareAudioEngine()
    }

    private func stopHardwareAudioEngine() {
        isCapturingAudio = false
        for observer in captureObservers { NotificationCenter.default.removeObserver(observer) }
        captureObservers.removeAll()
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            MediaAudioSession.shared.endRecording(self)
        }
    }

    private func appendCommitted(_ segment: String) {
        guard !segment.isEmpty else { return }
        if committedText.isEmpty {
            committedText = segment
        } else {
            committedText += " " + segment
        }
        onTranscriptUpdate?(committedText, uncommittedPreview)
    }

    // MARK: - Crash-Safe `.caf` Recovery File

    private struct RecoveryFile {
        let url: URL
        let device: dev_t
        let inode: ino_t

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw CocoaError(.fileReadUnknown)
            }
            self.url = url
            device = info.st_dev
            inode = info.st_ino
        }

        var matchesOriginal: Bool {
            guard let current = try? Self(url) else { return false }
            return current.device == device && current.inode == inode
        }

        func remove() -> Bool {
            guard matchesOriginal else { return false }
            return unlink(url.path) == 0
        }
    }

    private func openRecoveryFile() throws {
        try FileManager.default.createDirectory(at: recoveryDirectoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fileURL = recoveryDirectoryURL.appendingPathComponent("dictation-\(UUID().uuidString).caf")
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: 1,
            interleaved: false
        ) else { throw CocoaError(.featureUnsupported) }
        recoveryAudioFile = try AVAudioFile(forWriting: fileURL, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        do {
            recoveryFile = try RecoveryFile(fileURL)
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            #if os(iOS)
            // The handle stays writable across screen lock. Once closed the file needs an unlock.
            attributes[.protectionKey] = FileProtectionType.completeUnlessOpen
            #endif
            try FileManager.default.setAttributes(attributes, ofItemAtPath: fileURL.path)
        } catch {
            closeAndRemoveRecoveryFile()
            throw error
        }
    }

    private func writeRecoverySamples(_ samples: [Float]) {
        guard let file = recoveryAudioFile,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Double(Self.sampleRate),
                  channels: 1,
                  interleaved: false
              ),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        pcm.frameLength = AVAudioFrameCount(samples.count)
        if let dst = pcm.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    dst.update(from: base, count: samples.count)
                }
            }
            do { try file.write(from: pcm) } catch { lastError = error.localizedDescription }
        }
    }

    @discardableResult
    private func closeAndRemoveRecoveryFile() -> Bool {
        recoveryAudioFile = nil
        guard recoveryFile?.remove() == true else { return false }
        recoveryFile = nil
        pendingDeliveryID = nil
        return true
    }
}
