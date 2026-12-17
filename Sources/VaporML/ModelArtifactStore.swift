// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import VaporMacCore

/// Shared on-device model & content-addressed artifact store (`HranessModels` App Group).
///
/// Reuses `~/Library/Group Containers/8AAP53VTW3.com.hraness.models/Models` so models already
/// fetched by sibling native tools (such as `FluidInference--parakeet-ultra-coreml`) require
/// zero re-download, tracks active leases via `.uses/town.vapor.app.json`, stages writes via
/// atomic `.partial` files verified by SHA-256, and evicts idle in-memory weights after `150s`.
public final class ModelArtifactStore: @unchecked Sendable {
    public static let shared = ModelArtifactStore()

    public static let appGroupIdentifier = "8AAP53VTW3.com.hraness.models"
    public static let parakeetDirectoryName = "FluidInference--parakeet-ultra-coreml@95eaa59a39d4394f047a4dc5cce480388a60d1b6"
    public static let parakeetAttribution = "Parakeet Ultra by Moondream, based on NVIDIA Parakeet TDT 0.6B v3, with a Core ML conversion by FluidInference (CC BY 4.0)"
    public static let embeddingGemmaDirectoryName = "google--embeddinggemma-2-256d"
    public static let defaultIdleEvictionInterval: TimeInterval = 150.0

    public enum ArtifactError: Error, LocalizedError, Equatable {
        case sha256Mismatch(expected: String, actual: String)
        case missingArtifact(String)

        public var errorDescription: String? {
            switch self {
            case .sha256Mismatch(let expected, let actual):
                return "Artifact SHA-256 mismatch: expected \(expected), got \(actual)."
            case .missingArtifact(let name):
                return "Missing local model artifact: \(name)."
            }
        }
    }

    private struct CachedEntry {
        var value: any Sendable
        var lastAccessedAt: Date
    }

    private let lock = NSLock()
    let speechKeywords: SpeechKeywordScorer
    let speechActivity: SpeechActivityDetector
    public let modelsRootURL: URL
    public let blobsRootURL: URL
    public let idleEvictionSeconds: TimeInterval
    private var memoryCache: [String: CachedEntry] = [:]

    public init(
        modelsRootURL: URL? = nil,
        blobsRootURL: URL? = nil,
        idleEvictionSeconds: TimeInterval = ModelArtifactStore.defaultIdleEvictionInterval
    ) {
        let resolvedModels = modelsRootURL ?? Self.resolveDefaultModelsRootURL()
        self.modelsRootURL = resolvedModels
        speechKeywords = SpeechKeywordScorer(root: resolvedModels, idleSeconds: idleEvictionSeconds)
        speechActivity = SpeechActivityDetector(root: resolvedModels, idleEvictionSeconds: idleEvictionSeconds)
        self.blobsRootURL = blobsRootURL ?? Self.resolveDefaultBlobsRootURL()
        self.idleEvictionSeconds = idleEvictionSeconds
    }

    // MARK: - Directory Resolution (Zero hardcoded personal paths)

    public static func resolveDefaultModelsRootURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["VAPOR_MODELS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return ModelStoreLocation.root()
    }

    public static func resolveDefaultBlobsRootURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["VAPOR_BLOBS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return caches
            .appendingPathComponent("town.vapor.app", isDirectory: true)
            .appendingPathComponent("blobs", isDirectory: true)
    }

    // MARK: - Model Bundle Inspection & `.uses/town.vapor.app.json` Reference Marker

    public var parakeetModelDirectoryURL: URL {
        modelsRootURL.appendingPathComponent(Self.parakeetDirectoryName, isDirectory: true)
    }

    public func isParakeetInstalled() -> Bool {
        ModelStore(root: modelsRootURL).installedEntry(for: ParakeetArtifacts.manifest) != nil
    }

    public func installDictationModel() async throws {
        try await installDictationModel(transfer: .init())
    }

    func installDictationModel(transfer: ModelTransfer) async throws {
        let store = ModelStore(root: modelsRootURL)
        let manifest = ParakeetArtifacts.manifest
        _ = try await ModelInstaller(store: store, manifest: manifest, transfer: transfer)
            .install(downloadURL: ParakeetArtifacts.downloadURL)
        try await recordDownload()
    }

    private var availableModels: [ModelManifest] {
        get throws { Array(try NativeModelCatalog.manifests().values) + [ParakeetArtifacts.manifest] }
    }

    /// Keep the final usage update cancellable if another process holds the shared lock.
    func recordDownload() async throws {
        let store = ModelStore(root: modelsRootURL)
        let manifests = try availableModels
        while try !store.recordUses(appIdentifier: "town.vapor.app", manifests: manifests, wait: false) {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    public func recordInstalledModels() throws {
        let store = ModelStore(root: modelsRootURL)
        try store.recordUses(appIdentifier: "town.vapor.app", manifests: availableModels)
    }

    // MARK: - SHA-256 & Atomic `.partial` Staging

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Writes `data` to an isolated `.partial` file in the destination's directory, verifies
    /// `expectedSha256` when supplied, and atomically renames into `destination`.
    public func atomicStageAndPromote(
        data: Data,
        expectedSha256: String?,
        destination: URL
    ) throws {
        if let expected = expectedSha256?.lowercased() {
            let cleanExpected = expected.hasPrefix("sha256:")
                ? String(expected.dropFirst("sha256:".count))
                : expected
            let actual = Self.sha256Hex(data)
            guard actual == cleanExpected else {
                throw ArtifactError.sha256Mismatch(expected: cleanExpected, actual: actual)
            }
        }

        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let partialURL = parent.appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).partial"
        )
        do {
            try data.write(to: partialURL, options: .withoutOverwriting)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: partialURL)
            } else {
                try fm.moveItem(at: partialURL, to: destination)
            }
        } catch {
            try? fm.removeItem(at: partialURL)
            throw error
        }
    }

    // MARK: - Content-Addressed Blob Cache (`_vapor_blobs` Disk Mirror)

    @discardableResult
    public func storeBlob(_ data: Data, expectedSha256: String? = nil) throws -> String {
        let sha = Self.sha256Hex(data)
        if let expectedSha256 {
            let clean = expectedSha256.hasPrefix("sha256:")
                ? String(expectedSha256.dropFirst("sha256:".count)).lowercased()
                : expectedSha256.lowercased()
            guard clean == sha else {
                throw ArtifactError.sha256Mismatch(expected: clean, actual: sha)
            }
        }
        let dest = blobFileURL(for: sha)
        if !FileManager.default.fileExists(atPath: dest.path) {
            try atomicStageAndPromote(data: data, expectedSha256: sha, destination: dest)
        }
        cacheInMemory(key: "blob:\(sha)", value: data)
        return sha
    }

    public func loadBlob(sha256: String) -> Data? {
        let clean = sha256.hasPrefix("sha256:")
            ? String(sha256.dropFirst("sha256:".count)).lowercased()
            : sha256.lowercased()
        guard clean.utf8.count == 64, clean.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        if let mem: Data = cachedInMemory(key: "blob:\(clean)") {
            return mem
        }
        let url = blobFileURL(for: clean)
        guard let data = try? Data(contentsOf: url),
              Self.sha256Hex(data) == clean else {
            return nil
        }
        cacheInMemory(key: "blob:\(clean)", value: data)
        return data
    }

    private func blobFileURL(for sha256: String) -> URL {
        let clean = sha256.hasPrefix("sha256:")
            ? String(sha256.dropFirst("sha256:".count)).lowercased()
            : sha256.lowercased()
        let prefix = String(clean.prefix(2))
        return blobsRootURL
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent(clean)
    }

    // MARK: - 150s Idle Memory Cache & Eviction

    public func cacheInMemory<T: Sendable>(key: String, value: T, now: Date = Date()) {
        lock.lock()
        memoryCache[key] = CachedEntry(value: value, lastAccessedAt: now)
        lock.unlock()
    }

    public func cachedInMemory<T: Sendable>(key: String, as type: T.Type = T.self, now: Date = Date()) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = memoryCache[key], let typed = entry.value as? T else {
            return nil
        }
        entry.lastAccessedAt = now
        memoryCache[key] = entry
        return typed
    }

    /// Evicts in-memory loaded models or blobs idle for `>= idleEvictionSeconds` (`150s` default).
    @discardableResult
    public func evictIdleResources(now: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let before = memoryCache.count
        memoryCache = memoryCache.filter { _, entry in
            now.timeIntervalSince(entry.lastAccessedAt) < idleEvictionSeconds
        }
        return before - memoryCache.count
    }

    public var cachedResourceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return memoryCache.count
    }
}


/// Private icon bytes are scoped to the paired device credential, endpoint, and selected host.
public enum VaporPrivateBlobScope {
    public static func directoryName(mode: RelayConnectionMode, hostId: String?) -> String {
        let fields: [String]
        switch mode {
        case .local(let endpoint): fields = ["local", endpoint.rawString, hostId ?? ""]
        case .cloudRelay(let origin, let token): fields = ["relay", origin.absoluteString, token, hostId ?? ""]
        }
        var bytes = Data()
        for field in fields {
            var length = UInt64(field.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: field.utf8)
        }
        return ModelArtifactStore.sha256Hex(bytes)
    }
}
