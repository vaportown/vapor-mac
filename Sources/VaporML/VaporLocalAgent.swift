// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation
import Darwin
import VaporAgents
import VaporMacCore

/// Only this process loads the model. The SDK receives text through its owner-only socket.
/// A status read never opens a network connection or loads the weights.
public actor VaporLocalAgent: LocalAgentBackend {
    struct Model: Sendable {
        let id: String
        let name: String
        let manifest: ModelManifest
        var bytes: Int64 { manifest.files.reduce(0) { $0 + $1.bytes } }

        func status(_ state: LocalAgentStatus.State) -> LocalAgentStatus {
            LocalAgentStatus(modelID: id, displayName: name, bytes: bytes, state: state)
        }

        /// Use the model qualified with the SDK's tool grammar, regardless of
        /// what a different feature or app has installed in the shared store.
        static func select(hardware: VaporMLHardwareProfile) throws -> Model? {
            guard !hardware.isIOS, hardware.ramGigabytes >= 8 else { return nil }
            let id = "gemma-4-e2b"
            guard let manifest = try NativeModelCatalog.manifests()[id] else { throw AgentError.vaporUnavailable }
            return Model(id: id, name: "Gemma 4 E2B", manifest: manifest)
        }

        func installation(in store: ModelStore) -> LocalAgentStatus.State {
            guard let folder = store.installedEntry(for: manifest) else {
                return FileManager.default.fileExists(atPath: store.root.appendingPathComponent(manifest.name).path)
                    ? .damaged : .available
            }
            // The cold load hashes every file. Refreshing the picker only reads sizes.
            do { try store.verifyDirectory(folder, manifest: manifest, verifyContents: false) }
            catch { return .damaged }
            return .ready
        }

        /// An approved repair swaps the faulty directory atomically. A running helper
        /// must notice that replacement without requiring the caller to restart it.
        func inode(in store: ModelStore) -> ino_t {
            var info = stat()
            let path = store.root.appendingPathComponent(manifest.name).path
            return lstat(path, &info) == 0 ? info.st_ino : 0
        }
    }

    typealias Completion = @Sendable (MLCompleteRequest, String, ModelStore, NativeToolTurn?,
                                      @escaping @Sendable (String) -> Void) async throws -> String

    private let configuration: @Sendable () throws -> (ModelStore, Model?)
    private let capacity: @Sendable (URL) -> Int64?
    private let complete: Completion
    private var selection: (ModelStore, Model?)?
    private var activity: LocalAgentStatus?
    private var failedInode: ino_t?

    public init() {
        configuration = {
            // Ignore development endpoint and directory overrides for the private agent.
            let store = ModelStore(root: ModelStoreLocation.root())
            #if arch(arm64)
            return (store, try Model.select(hardware: .current))
            #else
            return (store, nil)
            #endif
        }
        capacity = Self.availableBytes
        complete = { request, id, store, turn, onText in
            return try await NativeInference.shared.complete(request, model: id, in: store, turn: turn,
                                                             chat: true, onText: onText).text
        }
    }

    init(store: ModelStore, model: Model?, capacity: @escaping @Sendable (URL) -> Int64?,
         complete: @escaping Completion) {
        self.configuration = { (store, model) }
        self.capacity = capacity
        self.complete = complete
    }

    private static func availableBytes(at root: URL) -> Int64? {
        var volume = root
        while !FileManager.default.fileExists(atPath: volume.path), volume.path != "/" {
            volume.deleteLastPathComponent()
        }
        return try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    /// Keep the offered model fixed so a change in the shared store cannot increase
    /// the download size between review and approval.
    private func selected() throws -> (ModelStore, Model?) {
        if let selection { return selection }
        let resolved = try configuration()
        selection = resolved
        return resolved
    }

    public func status() async throws -> LocalAgentStatus {
        try Task.checkCancellation()
        if let activity { return activity }
        let (store, selected) = try selected()
        guard let model = selected else {
            return LocalAgentStatus(modelID: "local", displayName: "On this Mac", bytes: 0, state: .unsupported)
        }
        let state = failedInode == model.inode(in: store) ? .damaged : model.installation(in: store)
        if state == .ready {
            if !LocalLLMRouter.canColdLoad(model.id, manifest: model.manifest, chat: true),
               !(await NativeInference.shared.hasLanguageModel(model.id, in: store)) {
                return model.status(.insufficientMemory)
            }
        } else if let free = capacity(store.root), free < model.bytes {
            return model.status(.insufficientSpace)
        }
        return activity ?? model.status(state)
    }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await prepare(repairing: nil, progress: progress)
    }

    /// A helper can detect a bad checksum even when the desktop app sees the expected
    /// file sizes. Only honor repair approval for the exact model and size on display.
    package func prepare(repairing approval: LocalAgentStatus?, progress: @escaping @Sendable (Double) -> Void) async throws {
        let (store, selected) = try selected()
        guard let model = selected else { throw AgentError.unsupported }
        if let approval {
            guard activity == nil else { throw AgentError.busy }
            guard approval == model.status(.damaged) else { throw AgentError.setupRequired }
            failedInode = model.inode(in: store)
        }
        let offer = try await status()
        guard activity == nil else { throw AgentError.busy }
        if offer.state == .ready { progress(1); return }
        guard offer.state == .available || offer.state == .damaged else {
            throw offer.issue ?? AgentError.setupRequired
        }
        activity = model.status(.installing)
        defer { activity = nil }
        let total = Double(max(1, model.bytes))
        progress(0)
        try Task.checkCancellation()
        let installer = ModelInstaller(store: store, manifest: model.manifest, progress: { bytes in
            progress(Double(bytes) / total)
        }, allowRepair: offer.state == .damaged)
        _ = try await installer.install()
        try Task.checkCancellation()
        let models = Array(try NativeModelCatalog.manifests().values) + [ParakeetArtifacts.manifest, try NativeModelCatalog.drafterManifest()]
        try store.recordUses(appIdentifier: "town.vapor.app", manifests: models)
        failedInode = nil
        progress(1)
    }

    public func generate(_ prompt: LocalAgentPrompt, onText: @escaping @Sendable (String) -> Void) async throws -> String {
        try prompt.validate()
        let readiness = try await status()
        guard activity == nil else { throw AgentError.busy }
        if let issue = readiness.issue { throw issue }
        let (store, selected) = try selected()
        guard let model = selected else { throw AgentError.unsupported }
        activity = model.status(.busy)
        defer { activity = nil }
        let request = MLCompleteRequest(systemPrompt: prompt.system, prompt: prompt.user,
                                        maxTokens: prompt.maxTokens, temperature: prompt.temperature, modelId: model.id)
        do {
            // Keep the SDK's transport choice. Reconstructing a prompt from text
            // would silently turn a structured-text request back into native tools.
            let turn = try prompt.nativeSystem.map { try NativeToolTurn(system: $0, user: prompt.user) }
            let text = try await complete(request, model.id, store, turn, onText)
            try Task.checkCancellation()
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentError.invalidResponse }
            return text
        } catch NativeToolTurn.Failure.invalidResponse {
            try Task.checkCancellation()
            throw AgentError.invalidResponse
        } catch NativeToolTurn.Failure.invalidRequest {
            throw AgentError.invalidRequest
        } catch ModelStoreError.unavailable("GPU busy") {
            throw AgentError.busy
        } catch let error as ModelStoreError {
            if error == LocalLLMRouter.insufficientMemory {
                throw AgentError.insufficientMemory
            }
            failedInode = model.inode(in: store)
            throw AgentError.setupRequired
        } catch let error as AgentError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw AgentError.generationFailed
        }
    }
}
#endif
