// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public struct LocalModelDownload: Identifiable, Sendable {
    public let id: String
    public let bytes: Int64
    public let installed: Bool
    package let needsRepair: Bool

    public static func inventory() throws -> [Self] {
        try inventory(checking: [])
    }

    /// The setup controller calls this off the main actor. Check changed files
    /// only for features it displays, never load a model to populate Settings.
    package static func inventory(checking ids: Set<String>) throws -> [Self] {
        try inventory(in: ModelStore(root: ModelArtifactStore.shared.modelsRootURL), checking: ids)
    }

    static func inventory(in store: ModelStore, checking ids: Set<String>) throws -> [Self] {
        var manifests = try NativeModelCatalog.manifests()
        manifests["parakeet-ultra"] = ParakeetArtifacts.manifest
        let drafter = try NativeModelCatalog.drafterManifest()
        return try manifests.map { id, manifest in
            let parts = id == "inkling-2-mini" ? [manifest, drafter] : [manifest]
            let bytes = try parts.flatMap(\.files).reduce(Int64(0)) { total, file in
                guard file.bytes <= Int64.max - total else { throw CocoaError(.fileReadTooLarge) }
                return total + file.bytes
            }
            let installed = parts.allSatisfy { store.installedEntry(for: $0, checkChanges: ids.contains(id)) != nil }
            let repair = !installed && parts.count == 1 && store.recordedEntry(for: manifest) != nil
            return Self(id: id, bytes: bytes, installed: installed, needsRepair: repair)
        }.sorted { $0.id < $1.id }
    }

    public func install() async throws {
        try await install(transfer: .init())
    }

    package static let automaticByteLimit: Int64 = 150_000_000

    /// Only speech additions are candidates for automatic setup. A new catalog entry
    /// or a larger revision must never turn into an automatic download by accident.
    package func install(automatically: Bool, progress: @escaping @Sendable (Int64) -> Void) async throws {
        if automatically {
            guard !needsRepair, (1...Self.automaticByteLimit).contains(bytes),
                  id == SpeechActivityDetector.modelID ||
                    (id == SpeechKeywordScorer.modelID && ModelArtifactStore.shared.isParakeetInstalled())
            else { throw ModelStoreError.unavailable("Choose Download to install these files.") }
        }
        // One deadline covers the installation lock and the full set of files.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await install(transfer: .init(automatic: automatically, repair: needsRepair, progress: progress))
            }
            group.addTask {
                try await Task.sleep(for: .seconds(automatically ? 180 : 3_600))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func install(transfer: ModelTransfer) async throws {
        if id == "parakeet-ultra" { try await ModelArtifactStore.shared.installDictationModel(transfer: transfer) }
        else { try await NativeModelCatalog.install(id, transfer: transfer) }
    }
}
