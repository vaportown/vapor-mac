// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreML
import FluidAudio
import Foundation

/// Voice activity on a bounded, completed segment. Opening the microphone and downloading
/// models are separate operations. Only the install action is allowed to fetch these files.
actor SpeechActivityDetector {
    static let modelID = "silero-vad"
    static let manifest: Result<ModelManifest, Error> = Result {
        guard let url = Bundle.module.url(forResource: modelID, withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url))
    }
    private let root: URL
    private let idleEvictionSeconds: TimeInterval
    private var activeRequests = 0
    private var manager: VadManager?
    private var eviction: Task<Void, Never>?

    init(root: URL, idleEvictionSeconds: TimeInterval) {
        self.root = root
        self.idleEvictionSeconds = idleEvictionSeconds
    }

    /// Previews use only the energy check. A completed segment must consult
    /// the detector when present, even if the preview covered every sample.
    var usesDetector: Bool {
        if manager != nil { return true }
        guard let manifest = try? Self.manifest.get() else { return false }
        return ModelStore(root: root).installedEntry(for: manifest) != nil
    }

    private func load() throws -> VadManager? {
        if let manager { return manager }
        let manifest = try Self.manifest.get()
        guard let directory = try ModelStore(root: root).verifiedEntry(for: manifest) else { return nil }
        let modelURL = directory.appendingPathComponent("silero-vad-unified-256ms-v6.2.1.mlmodelc", isDirectory: true)
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        // Passing the verified MLModel avoids FluidAudio's automatic model hub download.
        let loaded = try VadManager(vadModel: MLModel(contentsOf: modelURL, configuration: config))
        manager = loaded
        return loaded
    }

    func evidence(for samples: [Float]) async throws -> SpeechEvidenceGuard.Evidence {
        let energy = SpeechEvidenceGuard.analyze(samples16kHz: samples)
        guard energy.peak > 0 else { return energy }
        do {
            guard let fraction = try await voicedFraction(in: samples) else { return energy }
            return .init(rms: energy.rms, peak: energy.peak, activeFrameRatio: fraction, hasSpeechEvidence: fraction > 0)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A damaged optional download or unavailable compute device must not
            // stop the built-in recognizer or trigger a new download.
            try Task.checkCancellation()
            return energy
        }
    }

    private func voicedFraction(in samples: [Float]) async throws -> Double? {
        guard let manager = try load() else { return nil }
        eviction?.cancel()
        activeRequests += 1
        defer {
            activeRequests -= 1
            if activeRequests == 0 {
                eviction = Task { [weak self, idleEvictionSeconds] in
                    do { try await Task.sleep(for: .seconds(idleEvictionSeconds)) } catch { return }
                    await self?.unloadIfIdle()
                }
            }
        }
        let windows = try await manager.process(samples)
        guard !windows.isEmpty else { return nil }
        return Double(windows.filter(\.isVoiceActive).count) / Double(windows.count)
    }

    private func unloadIfIdle() {
        if activeRequests == 0 { manager = nil }
    }
}
