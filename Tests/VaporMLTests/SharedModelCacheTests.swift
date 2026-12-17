// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import os
import XCTest
import VaporMacCore
@testable import VaporML

final class SharedModelCacheTests: XCTestCase, @unchecked Sendable {
    private let data = Data("abc".utf8)
    private let revision = String(repeating: "a", count: 40)
    private let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    private func receipt(path: String = "weights/index") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": 1, "repository": "vendor/model", "revision": revision,
            "files": [["path": path, "bytes": 3, "sha256": digest,
                       "url": "https://example.com/model/weights"]]
        ])
    }

    private func withStore(_ body: (ModelStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(ModelStore(root: root))
    }

    func testIdenticalIconDigestsAreIsolatedAcrossAccountsAndHosts() throws {
        let origin = URL(string: "https://relay.example.test")!
        let paired = RelayConnectionMode.cloudRelay(baseURL: origin, token: "first-device")
        let other = RelayConnectionMode.cloudRelay(baseURL: origin, token: "second-device")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func cache(_ mode: RelayConnectionMode, host: String) -> ModelArtifactStore {
            ModelArtifactStore(blobsRootURL: root.appendingPathComponent(VaporPrivateBlobScope.directoryName(mode: mode, hostId: host)))
        }
        let sha = try cache(paired, host: "first").storeBlob(data)
        XCTAssertEqual(cache(paired, host: "first").loadBlob(sha256: sha), data)
        XCTAssertNil(cache(other, host: "first").loadBlob(sha256: sha))
        XCTAssertNil(cache(paired, host: "second").loadBlob(sha256: sha))
    }

    func testExistingReceiptRecoveryAndTamperDetection() async throws {
        try await withStore { store in
            let receipt = try receipt()
            let manifest = try JSONDecoder().decode(ModelManifest.self, from: receipt)
            let folder = try store.directory([manifest.name, "weights"], create: true)
            let file = folder.appendingPathComponent("index")
            try data.write(to: file)
            // The model directory was published before the installing process wrote its receipt.
            XCTAssertNil(store.installedEntry(for: manifest))
            let installed = try await ModelInstaller(store: store, manifest: manifest).install()
            let entries = try store.directory([".entries"], create: false)
            try receipt.write(to: entries.appendingPathComponent(manifest.name + ".json"))
            XCTAssertEqual(try store.verifiedEntry(for: manifest)?.path, installed.path)
            try store.recordUses(appIdentifier: "town.vapor.app", manifests: [manifest])
            let useURL = store.root.appendingPathComponent(".uses/town.vapor.app.json")
            let uses = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: useURL)) as? [String: Any])
            XCTAssertEqual(uses["models"] as? [String], [manifest.name])
            try Data("bad".utf8).write(to: file)
            XCTAssertThrowsError(try store.verifiedEntry(for: manifest))
            do {
                _ = try await ModelInstaller(store: store, manifest: manifest).install()
                XCTFail("Corrupt existing model should require repair")
            } catch is ModelStoreError {}
            XCTAssertEqual(try Data(contentsOf: file), Data("bad".utf8))
        }
    }

    func testDamagedFileRequiresAnExplicitRepairAndTheOriginalSurvives() async throws {
        try await withStore { store in
            let manifest = try JSONDecoder().decode(ModelManifest.self, from: receipt())
            let stage = try store.directory([".partial", "vapor-install", manifest.name, "weights"], create: true)
            try data.write(to: stage.appendingPathComponent("index"))
            let install = ModelInstaller(store: store, manifest: manifest)
            let noNetwork: @Sendable (ModelFile) -> URL = { file in
                XCTFail("Expected only verified local files")
                return file.url
            }
            let model = try await install.install(downloadURL: noNetwork)
            let file = model.appendingPathComponent("weights/index")
            let fm = FileManager.default
            XCTAssertNotNil(store.installedEntry(for: manifest, checkChanges: true))
            try fm.removeItem(at: file)
            XCTAssertNil(store.installedEntry(for: manifest))
            try Data("ab".utf8).write(to: file)
            XCTAssertNil(store.installedEntry(for: manifest))
            try fm.removeItem(at: file)
            let target = store.root.appendingPathComponent("external")
            try data.write(to: target)
            try fm.createSymbolicLink(at: file, withDestinationURL: target)
            XCTAssertNil(store.installedEntry(for: manifest))
            try fm.removeItem(at: file)
            let damaged = Data("bad".utf8)
            try damaged.write(to: file)
            XCTAssertNil(store.installedEntry(for: manifest, checkChanges: true))
            XCTAssertNil(store.installedEntry(for: manifest), "A known checksum failure must not select this recognizer.")
            let auto = ModelInstaller(store: store, manifest: manifest, transfer: .init(automatic: true, repair: true))
            do {
                _ = try await auto.install(downloadURL: noNetwork)
                XCTFail("Automatic repair changed a shared model")
            } catch is ModelStoreError {}
            XCTAssertEqual(try Data(contentsOf: file), damaged)
            _ = try store.directory([".partial", "vapor-install", manifest.name, "weights"], create: true)
            try data.write(to: stage.appendingPathComponent("index"))
            let repair = ModelInstaller(store: store, manifest: manifest, transfer: .init(repair: true))
            _ = try await repair.install(downloadURL: noNetwork)
            XCTAssertEqual(try store.verifiedEntry(for: manifest)?.path, model.path)
            XCTAssertNotNil(store.installedEntry(for: manifest, checkChanges: true))
            let backup = try store.directory([".partial", "vapor-quarantine"], create: false)
            let folders = try fm.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)
            XCTAssertEqual(folders.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(folders.first).appendingPathComponent("weights/index")), damaged)
            XCTAssertEqual(try Data(contentsOf: target), data)
        }
    }

    func testRepairDoesNotMoveAnUnrecordedDirectoryOrAChangedDestination() async throws {
        try await withStore { store in
            let manifest = try JSONDecoder().decode(ModelManifest.self, from: receipt())
            let destination = try store.directory([manifest.name], create: true)
            let current = destination.appendingPathComponent("other")
            try data.write(to: current)
            let installer = ModelInstaller(store: store, manifest: manifest, transfer: .init(repair: true))
            do {
                _ = try await installer.install()
                XCTFail("Unexpected replacement without a receipt")
            } catch is ModelStoreError {}
            XCTAssertEqual(try Data(contentsOf: current), data)
            let entries = try store.directory([".entries"], create: true)
            try receipt().write(to: entries.appendingPathComponent(manifest.name + ".json"))
            let stage = try store.directory([".partial", "vapor-install", manifest.name, "weights"], create: true)
            try data.write(to: stage.appendingPathComponent("index"))
            let saved = store.root.appendingPathComponent("preserved")
            let swap = ModelTransfer(repair: true) { amount in
                if amount == 0 {
                    do {
                        try FileManager.default.moveItem(at: destination, to: saved)
                        _ = try store.directory([manifest.name], create: true)
                    } catch { XCTFail("Fixture could not exchange directories") }
                }
            }
            do {
                _ = try await ModelInstaller(store: store, manifest: manifest, transfer: swap).install()
                XCTFail("Replaced a switched directory")
            } catch is ModelStoreError {}
            XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("other")), data)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }

    func testIncompleteParakeetDoesNotDisplaceBundledDictation() async throws {
        try await withStore { store in
            let manifest = ParakeetArtifacts.manifest
            _ = try store.directory([manifest.name], create: true)
            let entries = try store.directory([".entries"], create: true)
            try JSONEncoder().encode(manifest).write(to: entries.appendingPathComponent(manifest.name + ".json"))
            let downloads = try LocalModelDownload.inventory(in: store, checking: ["parakeet-ultra"])
            let speech = try XCTUnwrap(downloads.first { $0.id == "parakeet-ultra" })
            XCTAssertFalse(speech.installed)
            XCTAssertTrue(speech.needsRepair)
            let artifacts = ModelArtifactStore(modelsRootURL: store.root)
            XCTAssertFalse(artifacts.isParakeetInstalled())
            XCTAssertEqual(NativeSpeechBackend.current(in: artifacts).modelId, "Cactus-Compute/whistle")
        }
    }

    func testSpeechFilesDownloadFromThePinnedReleaseWithTheOriginalReceipt() async throws {
        let speech = ParakeetArtifacts.manifest
        let expected = "https://github.com/vaportown/vapor-mac/releases/download/speech-parakeet-ultra-" + speech.revision + "/"
        XCTAssertEqual(speech.files.count, 19)
        for file in speech.files {
            XCTAssertEqual(ParakeetArtifacts.downloadURL(file).absoluteString, expected + file.path.replacingOccurrences(of: "/", with: "--"))
            XCTAssertEqual(file.url.absoluteString, "https://huggingface.co/" + speech.repository + "/resolve/" + speech.revision + "/" + file.path)
        }
        try await withStore { store in
            let saved = try receipt()
            let manifest = try JSONDecoder().decode(ModelManifest.self, from: saved)
            let entries = try store.directory([".entries"], create: true)
            let receiptURL = entries.appendingPathComponent(manifest.name + ".json")
            try saved.write(to: receiptURL)
            let folder = try store.directory([manifest.name, "weights"], create: true)
            try data.write(to: folder.appendingPathComponent("index"))
            _ = try await ModelInstaller(store: store, manifest: manifest).install { file in
                XCTFail("An existing verified model must not trigger a network request")
                return file.url
            }
            XCTAssertEqual(try Data(contentsOf: receiptURL), saved)
        }
    }

    func testAutomaticDownloadsRefuseMeteredAndConstrainedNetworks() {
        let config = ModelTransfer(automatic: true).configuration
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertFalse(config.allowsExpensiveNetworkAccess)
        XCTAssertFalse(config.allowsConstrainedNetworkAccess)
        XCTAssertFalse(config.allowsCellularAccess)
        XCTAssertFalse(config.waitsForConnectivity)
        XCTAssertLessThanOrEqual(config.timeoutIntervalForResource, 120)
        XCTAssertTrue(ModelTransfer().configuration.allowsExpensiveNetworkAccess)
    }

    func testAnotherWriterCannotBlockDownloadCancellation() async throws {
        try await withStore { store in
            let folder = try store.directory([".locks"], create: true)
            let path = folder.appendingPathComponent("vapor-uses.lock").path
            let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return XCTFail("Could not open the fixture lock") }
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            XCTAssertFalse(try store.recordUses(appIdentifier: "example", manifests: [], wait: false))
            XCTAssertEqual(flock(fd, LOCK_UN), 0)
            XCTAssertTrue(try store.recordUses(appIdentifier: "example", manifests: [], wait: false))
        }
    }

    func testCancelledTransferKeepsVerifiedFilesAndRetryNeedsNoNetwork() async throws {
        try await withStore { store in
            let manifest = try JSONDecoder().decode(ModelManifest.self, from: receipt())
            let stage = try store.directory([".partial", "vapor-install", manifest.name, "weights"], create: true)
            let staged = stage.appendingPathComponent("index")
            try data.write(to: staged)
            let amounts = OSAllocatedUnfairLock(initialState: [Int64]())
            let transfer = ModelTransfer(automatic: true) { count in
                let stop = amounts.withLock { $0.append(count); return $0 == [0, 3] }
                if stop { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let installer = ModelInstaller(store: store, manifest: manifest, transfer: transfer)
            let download: @Sendable (ModelFile) -> URL = { _ in
                XCTFail("Valid partial files should be reused")
                return staged
            }
            do {
                _ = try await Task { try await installer.install(downloadURL: download) }.value
                XCTFail("Cancelled files reached the model directory")
            } catch is CancellationError {}
            XCTAssertNil(store.installedEntry(for: manifest))
            XCTAssertEqual(try Data(contentsOf: staged), data)
            _ = try await installer.install(downloadURL: download)
            XCTAssertNotNil(try store.verifiedEntry(for: manifest))
            XCTAssertEqual(amounts.withLock { $0 }, [0, 3, 0, 3])
        }
    }

    func testRejectsPathsOutsideManifestAndUnexpectedLinks() async throws {
        XCTAssertThrowsError(try JSONDecoder().decode(ModelManifest.self, from: receipt(path: "../weights")))
        try await withStore { store in
            let manifest = try JSONDecoder().decode(ModelManifest.self, from: receipt())
            let folder = try store.directory([manifest.name, "weights"], create: true)
            let index = folder.appendingPathComponent("index")
            try data.write(to: index)
            let root = folder.deletingLastPathComponent()
            let extra = root.appendingPathComponent("extra")
            try data.write(to: extra)
            XCTAssertThrowsError(try store.verifyDirectory(root, manifest: manifest))
            try FileManager.default.removeItem(at: extra)
            try FileManager.default.createSymbolicLink(at: extra, withDestinationURL: index)
            XCTAssertThrowsError(try store.verifyDirectory(root, manifest: manifest))
        }
    }
}
