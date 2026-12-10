// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public struct LocalModelDownload: Identifiable, Sendable {
    public let id: String
    public let bytes: Int64
    public let installed: Bool

    public static func inventory() throws -> [Self] {
        let store = ModelStore(root: ModelArtifactStore.shared.modelsRootURL)
        var manifests = try NativeModelCatalog.manifests()
        manifests["parakeet-ultra"] = ParakeetArtifacts.manifest
        let drafter = try NativeModelCatalog.drafterManifest()
        return manifests.map { id, manifest in
            let parts = id == "inkling-2-mini" ? [manifest, drafter] : [manifest]
            return Self(id: id, bytes: parts.flatMap(\.files).reduce(0) { $0 + $1.bytes },
                        installed: parts.allSatisfy { store.installedEntry(for: $0) != nil })
        }.sorted { $0.id < $1.id }
    }

    public func install() async throws {
        if id == "parakeet-ultra" { try await ModelArtifactStore.shared.installDictationModel() }
        else { try await NativeModelCatalog.install(id) }
    }
}
