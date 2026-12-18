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
        let parts: [ModelManifest]
        var bytes: Int64 { parts.flatMap(\.files).reduce(0) { $0 + $1.bytes } }

        func status(_ state: LocalAgentStatus.State) -> LocalAgentStatus {
            LocalAgentStatus(modelID: id, displayName: name, bytes: bytes, state: state)
        }

        static func select(hardware: VaporMLHardwareProfile, store: ModelStore) throws -> Model? {
            guard !hardware.isIOS, hardware.ramGigabytes >= 8 else { return nil }
            let catalog = try NativeModelCatalog.manifests()
            func candidate(_ id: String, _ name: String) throws -> Model {
                guard let target = catalog[id] else { throw AgentError.vaporUnavailable }
                let parts = id == "inkling-2-mini" ? [target, try NativeModelCatalog.drafterManifest()] : [target]
                return Model(id: id, name: name, parts: parts)
            }
            // Start with the same small model on every Mac. A larger memory
            // budget allows reuse of an existing model, never a larger first download.
            let firstDownload = try candidate("gemma-4-e2b", "Gemma 4 E2B")
            var models = [firstDownload]
            if hardware.ramGigabytes >= 16 {
                models.append(try candidate("gemma-4-e4b", "Gemma 4 E4B (experimental)"))
            }
            if hardware.ramGigabytes >= 32 {
                models.append(try candidate("inkling-2-mini", "Inkling 2 Mini (experimental)"))
                models.append(try candidate("gemma-4-26b-a4b", "Gemma 4 26B A4B (experimental)"))
            }
            // Prefer a compatible download shared by another app over a second download.
            let known = models.filter { model in
                model.parts.allSatisfy { store.installedEntry(for: $0) != nil }
            }
            return known.first { $0.installation(in: store) == .ready } ?? known.first ?? firstDownload
        }

        func installation(in store: ModelStore) -> LocalAgentStatus.State {
            for part in parts {
                guard let folder = store.installedEntry(for: part) else {
                    return FileManager.default.fileExists(atPath: store.root.appendingPathComponent(part.name).path)
                        ? .damaged : .available
                }
                // The cold load hashes every file. Refreshing the picker only reads sizes.
                do { try store.verifyDirectory(folder, manifest: part, verifyContents: false) }
                catch { return .damaged }
            }
            return .ready
        }

        /// An approved repair swaps the faulty directory atomically. A running helper
        /// must notice that replacement without requiring the caller to restart it.
        func copies(in store: ModelStore) -> [ino_t] {
            parts.map { part in
                var info = stat()
                let path = store.root.appendingPathComponent(part.name).path
                return lstat(path, &info) == 0 ? info.st_ino : 0
            }
        }
    }

    typealias Completion = @Sendable (MLCompleteRequest, String, ModelStore, NativeToolTurn?,
                                      @escaping @Sendable (String) -> Void) async throws -> String

    private let configuration: @Sendable () throws -> (ModelStore, Model?)
    private let capacity: @Sendable (URL) -> Int64?
    private let complete: Completion
    private var selection: (ModelStore, Model?)?
    private var activity: LocalAgentStatus?
    private var failedCopies: [ino_t]?

    public init() {
        configuration = {
            // Ignore development endpoint and directory overrides for the private agent.
            let store = ModelStore(root: ModelStoreLocation.root())
            #if arch(arm64)
            return (store, try Model.select(hardware: .current, store: store))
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
        guard let model = selected, let main = model.parts.first else {
            return LocalAgentStatus(modelID: "local", displayName: "On this Mac", bytes: 0, state: .unsupported)
        }
        let state = failedCopies == model.copies(in: store) ? .damaged : model.installation(in: store)
        if state == .ready {
            if !LocalLLMRouter.canColdLoad(model.id, manifest: main, chat: true),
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
            failedCopies = model.copies(in: store)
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
        var completed: Int64 = 0
        for part in model.parts {
            try Task.checkCancellation()
            let before = completed
            let installer = ModelInstaller(store: store, manifest: part, progress: { bytes in
                progress(Double(before + bytes) / total)
            }, allowRepair: offer.state == .damaged)
            _ = try await installer.install()
            completed += part.files.reduce(0) { $0 + $1.bytes }
        }
        try Task.checkCancellation()
        let models = Array(try NativeModelCatalog.manifests().values) + [ParakeetArtifacts.manifest, try NativeModelCatalog.drafterManifest()]
        try store.recordUses(appIdentifier: "town.vapor.app", manifests: models)
        failedCopies = nil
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
            failedCopies = model.copies(in: store)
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
