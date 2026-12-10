// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import WhistleEngine
import VaporMacCore

public enum NativeSpeechBackend {
    public static func isAvailable(in store: ModelArtifactStore = .shared) -> Bool {
        store.isParakeetInstalled() || BundledWhistle.isAvailable
    }

    public static func current(in store: ModelArtifactStore = .shared) -> any TranscriberBackend {
        if !store.isParakeetInstalled(), BundledWhistle.isAvailable { return WhistleBackend() }
        return store === ModelArtifactStore.shared ? CoreMLParakeetBackend.shared : CoreMLParakeetBackend(store: store)
    }
}

private struct WhistleBackend: TranscriberBackend {
    let modelId = "Cactus-Compute/whistle"
    let attribution: String? = "Whistle by Cactus Compute (Apache-2.0)"

    func preview(samples16kHz: [Float]) async throws -> (text: String, isFinalQuality: Bool) {
        (try await transcribe(samples16kHz: samples16kHz, isPartial: false), true)
    }

    func transcribe(segment: [Float]) async throws -> SpeechSegmentTranscript {
        guard SpeechEvidenceGuard.analyze(samples16kHz: segment).hasSpeechEvidence else {
            return SpeechSegmentTranscript(text: "", words: [])
        }
        let result = try await BundledWhistle.shared.transcribe(segment: segment)
        let text = SpeechEvidenceGuard.filter(transcript: result.text, samples16kHz: segment)
        return SpeechSegmentTranscript(text: text, words: text.isEmpty ? [] : result.words)
    }

    func transcribe(samples16kHz: [Float], isPartial: Bool) async throws -> String {
        guard SpeechEvidenceGuard.analyze(samples16kHz: samples16kHz).hasSpeechEvidence else { return "" }
        return try await BundledWhistle.shared.transcribe(samples16kHz)
    }
}
