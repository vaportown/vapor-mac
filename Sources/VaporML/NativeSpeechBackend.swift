// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import FluidAudio
import Foundation
import WhistleEngine
import VaporMacCore

public enum NativeSpeechBackend {
    public static func isAvailable(in store: ModelArtifactStore = .shared) -> Bool {
        store.isParakeetInstalled() || BundledWhistle.isAvailable
    }

    public static func current(in store: ModelArtifactStore = .shared,
                               vocabulary: SpeechKeywordVocabulary = .init(projectNames: [], speakerNames: [])) -> any TranscriberBackend {
        if !store.isParakeetInstalled(), BundledWhistle.isAvailable { return WhistleBackend(activity: store.speechActivity) }
        let base = store === ModelArtifactStore.shared ? CoreMLParakeetBackend.shared : CoreMLParakeetBackend(store: store)
        guard !vocabulary.terms.isEmpty, let manifest = try? SpeechKeywordScorer.manifest.get(),
              ModelStore(root: store.modelsRootURL).installedEntry(for: manifest) != nil else { return base }
        // Configure before the base recognizer also sees this recording.
        AppLogger.minimumLevel = max(.warning, AppLogger.minimumLevel)
        return ContextualParakeet(base: base, scorer: store.speechKeywords, vocabulary: vocabulary)
    }
}

/// Previews keep their low-latency path. A final result with acoustic name evidence requires its own decode.
private struct ContextualParakeet: TranscriberBackend {
    let base: CoreMLParakeetBackend
    let scorer: SpeechKeywordScorer
    let vocabulary: SpeechKeywordVocabulary
    var modelId: String { base.modelId }
    var attribution: String? { base.attribution }

    func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool) {
        (try await base.preview(samples16kHz: samples16kHz).text, false)
    }

    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
        if isPartial { return try await preview(samples16kHz: samples16kHz).text }
        return try await transcribe(segment: samples16kHz).text
    }

    func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript {
        let decoded = try await base.transcribe(segment: segment)
        return try await scorer.refine(decoded, audio: segment, vocabulary: vocabulary)
    }
}

private struct WhistleBackend: TranscriberBackend {
    let activity: SpeechActivityDetector
    let modelId = "Cactus-Compute/whistle"
    let attribution: String? = "Whistle by Cactus Compute (Apache-2.0)"

    func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool) {
        (try await transcribe(samples16kHz: samples16kHz, isPartial: false), await !activity.usesDetector)
    }

    func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript {
        let evidence = try await activity.evidence(for: segment)
        guard evidence.hasSpeechEvidence else {
            return SpeechSegmentTranscript(text: "", words: [])
        }
        let result = try await BundledWhistle.shared.transcribe(segment: segment)
        let text = SpeechEvidenceGuard.filter(transcript: result.text, evidence: evidence)
        return SpeechSegmentTranscript(text: text, words: text.isEmpty ? [] : result.words)
    }

    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
        guard SpeechEvidenceGuard.analyze(samples16kHz: samples16kHz).hasSpeechEvidence else { return "" }
        return try await BundledWhistle.shared.transcribe(samples16kHz)
    }
}
