// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import ClefFlash
import Foundation
import MLX
import MLXLMCommon
import MLXVLM
import Tokenizers
import VaporMacCore

public enum NativeModelCatalog {
  public static func manifests() throws -> [String: ModelManifest] {
    var models = try readCatalog("model-catalog")
    models[SpeechActivityDetector.modelID] = try SpeechActivityDetector.manifest.get()
    models[SpeechKeywordScorer.modelID] = try SpeechKeywordScorer.manifest.get()
    return models
  }

  private static func readCatalog(_ resource: String) throws -> [String: ModelManifest] {
    guard let url = Bundle.module.url(forResource: resource, withExtension: "json") else {
      throw CocoaError(.fileNoSuchFile)
    }
    return try JSONDecoder().decode([String: ModelManifest].self, from: Data(contentsOf: url))
  }

  static func manifest(_ id: String) throws -> ModelManifest {
    guard let manifest = try manifests()[id] else { throw ModelStoreError.unavailable(id) }
    return manifest
  }

  static func drafterManifest() throws -> ModelManifest {
    guard let entry = try readCatalog("inkling-dspark")["dspark"] else { throw CocoaError(.fileReadCorruptFile) }
    return entry
  }

  public static func install(_ id: String) async throws {
    let store = ModelStore(root: ModelArtifactStore.shared.modelsRootURL)
    _ = try await ModelInstaller(store: store, manifest: manifest(id)).install()
    if id == "inkling-2-mini" {
      _ = try await ModelInstaller(store: store, manifest: drafterManifest()).install()
    }
    try ModelArtifactStore.shared.recordInstalledModels()
  }
}

extension LocalLLMRouter {
  /// An occupied model can yield later. A missing installation has no work to retry.
  package enum BackgroundEmbeddingError: Error { case busy }

  /// Check the installation receipt before reading documents for a background request.
  package func backgroundEmbeddingGeneration() async throws -> String? {
    let manifest = try NativeModelCatalog.manifest("embeddinggemma-2")
    let store = ModelStore(root: ModelArtifactStore.shared.modelsRootURL)
    guard store.installedEntry(for: manifest) != nil else { return nil }
    guard await NativeInference.shared.canEmbedInBackground else { throw BackgroundEmbeddingError.busy }
    return try NativeInference.embeddingGeneration(for: manifest)
  }

  package func embedInBackground(_ request: MLEmbedRequest) async throws -> MLEmbedResponse {
    do {
      return try await NativeInference.shared.embed(request, background: true)
    } catch ModelStoreError.unavailable("GPU busy") {
      throw BackgroundEmbeddingError.busy
    }
  }
}

/// Only the active model holds GPU memory. Separate requests cannot overlap an in-flight load.
actor NativeInference {
  static let shared = NativeInference()
  private enum Loaded {
    case embed(EmbeddingGemma2Embedding, generation: String)
    case clef(any Sendable)
    case cerebellum(Cerebellum)
    case language(String, URL, ModelContainer, SpeculativeDecodingConfig?)
  }
  private var loaded: Loaded?
  var loadedLanguageModel: String? {
    if case .language(let id, _, _, _) = loaded { return id }
    return nil
  }

  func hasLanguageModel(_ id: String, in store: ModelStore) -> Bool {
    if case .language(id, store.root, _, _) = loaded { return true }
    return false
  }
  private var eviction: Task<Void, Never>?
  private var pressure: (any DispatchSourceMemoryPressure)?
  private var releaseAfterTurn = false

  private func watchMemoryPressure() {
    guard pressure == nil else { return }
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
    source.setEventHandler { [weak self] in Task { await self?.releaseLanguageModel() } }
    source.activate()
    pressure = source
  }

  /// Never clear MLX while it owns a running kernel. A warning during a load
  /// or reply releases the container once the current session synchronizes.
  private func releaseLanguageModel() {
    if active != nil {
      releaseAfterTurn = true
    } else if case .language = loaded {
      eviction?.cancel()
      unload()
    }
  }
  private enum Work { case foreground, background }
  private var active: Work?
  private var handoff: AsyncStream<Void>.Continuation?
  var foregroundWaiting: Bool { handoff != nil }

  func beginBackgroundEmbedding() throws {
    try Task.checkCancellation()
    guard canEmbedInBackground else { throw ModelStoreError.unavailable("GPU busy") }
    active = .background
    eviction?.cancel()
  }

  /// Only a background batch can make a foreground request wait. Reserve the next slot
  /// until that caller resumes, including the gap between finish() and its next actor turn.
  func beginForeground(timeout: Duration = .seconds(10)) async throws {
    try Task.checkCancellation()
    guard active != .foreground, !foregroundWaiting else { throw ModelStoreError.unavailable("GPU busy") }
    if active == .background {
      let (stream, release) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
      handoff = release
      let deadline = ContinuousClock.now.advanced(by: timeout)
      let timer = Task {
        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
        release.finish()
      }
      defer {
        timer.cancel()
        release.finish()
        handoff = nil
      }
      var events = stream.makeAsyncIterator()
      let released = await events.next() != nil
      try Task.checkCancellation()
      guard released, active == nil, ContinuousClock.now < deadline else { throw ModelStoreError.unavailable("GPU busy") }
    }
    active = .foreground
    eviction?.cancel()
  }

  func finish() {
    active = nil
    handoff?.yield(())
    if releaseAfterTurn {
      releaseAfterTurn = false
      if case .language = loaded { unload(); return }
      if loaded == nil { Memory.clearCache() }
    }
    guard loaded != nil else { return }
    eviction = Task {
      do { try await Task.sleep(for: .seconds(150)) } catch { return }
      guard !Task.isCancelled, active == nil else { return }
      unload()
    }
  }

  private func unload() {
    guard loaded != nil else { return }
    loaded = nil
    Memory.clearCache()
  }

  private func prepareKernels() throws {
    guard GPU.metallib == nil else { return }
    let bundles = [Bundle.main, Bundle.module] + Bundle.allBundles
    for bundle in bundles {
      let directories = [bundle.resourceURL, bundle.bundleURL, bundle.bundleURL.deletingLastPathComponent()].compactMap { $0 }
      for directory in directories {
        let container = directory.appendingPathComponent("mlx-swift_Cmlx.bundle", isDirectory: true)
        if let library = Bundle(url: container)?.url(forResource: "default", withExtension: "metallib") {
          GPU.metallib = library
          return
        }
      }
    }
    throw ModelArtifactStore.ArtifactError.missingArtifact("MLX Metal kernels")
  }

  private func directory(_ id: String) throws -> URL {
    try directory(for: NativeModelCatalog.manifest(id))
  }

  private func directory(for manifest: ModelManifest,
                         in store: ModelStore = ModelStore(root: ModelArtifactStore.shared.modelsRootURL)) throws -> URL {
    guard let url = try store.verifiedEntry(for: manifest) else {
      throw ModelArtifactStore.ArtifactError.missingArtifact(manifest.name)
    }
    try prepareKernels()
    return url
  }

  var canEmbedInBackground: Bool {
    guard active == nil, !foregroundWaiting else { return false }
    switch loaded {
    case nil, .embed: return true
    default: return false
    }
  }

  func embed(_ request: MLEmbedRequest, background: Bool = false) async throws -> MLEmbedResponse {
    let media = try EmbeddingMedia(request)
    if background { try beginBackgroundEmbedding() } else { try await beginForeground() }
    defer { finish() }
    let model: EmbeddingGemma2Embedding
    let generation: String
    if case .embed(let cached, let identity) = loaded {
      model = cached
      generation = identity
    } else {
      unload()
      let manifest = try NativeModelCatalog.manifest("embeddinggemma-2")
      let url = try directory(for: manifest)
      generation = try Self.embeddingGeneration(for: manifest)
      model = try await EmbeddingGemma2Embedding(
        modelDirectory: url,
        tokenizerLoader: LocalTokenizerLoader())
      loaded = .embed(model, generation: generation)
    }
    if background {
      try Task.checkCancellation()
      // A foreground request that arrived during a cold load can use the GPU immediately.
      guard !foregroundWaiting else { throw ModelStoreError.unavailable("GPU busy") }
    }
    let purpose = request.purpose ?? .document
    let vectors = try await model.embed(
      try media.inputs(),
      task: purpose == .query ? .searchQuery : .document, dimensions: 256)
    return MLEmbedResponse(
      modelId: "embeddinggemma-2", embeddings: try vectors.map(Self.quantize),
      embeddedAttachmentIndices: request.attachments?.map(\.inputIndex).sorted(),
      generation: generation, purpose: purpose)
  }

  // This dependency supplies both retrieval templates. The lockfile test requires an
  // explicit generation change if the inference implementation changes.
  static let embeddingLibraryRevision = "d8d2de27f4d5e8b90e28e1759af4489021f4154f"

  static func embeddingGeneration(for manifest: ModelManifest) throws -> String {
    guard let tokenizer = manifest.files.first(where: { $0.path == "tokenizer.json" }) else {
      throw ModelArtifactStore.ArtifactError.missingArtifact("embedding tokenizer")
    }
    return "\(manifest.repository)@\(manifest.revision)/tokenizer-\(tokenizer.sha256)"
      + "/mlx-swift-lm-\(embeddingLibraryRevision)/search-query+untitled-document/256-peak-int8-sign-lsb-v1"
  }

  static func quantize(_ vector: [Float]) throws -> MLEmbeddingItem {
    guard vector.count == 256, vector.allSatisfy({ $0.isFinite }),
      let peak = vector.map(abs).max(), peak > 0
    else { throw URLError(.cannotDecodeContentData) }
    var bits = [UInt8](repeating: 0, count: 32)
    let quantized = vector.enumerated().map { index, value -> Int8 in
      if value >= 0 { bits[index / 8] |= 1 << (index % 8) }
      return Int8((value / peak * 127).rounded())
    }
    return MLEmbeddingItem(
      vecInt8: quantized, vecBitsHex: bits.map { String(format: "%02x", $0) }.joined())
  }

  func decideWithCerebellum(_ request: MLDecideRequest) async throws -> MLDecideResponse {
    try await beginForeground()
    defer { finish() }
    let model: Cerebellum
    if case .cerebellum(let cached) = loaded {
      model = cached
    } else {
      unload()
      model = try await Cerebellum(directory: directory("cerebellum-2b"))
      loaded = .cerebellum(model)
    }
    return try model.decide(request)
  }

  @available(macOS 15, iOS 18, *)
  func decideWithClef(_ request: MLDecideRequest) async throws -> MLDecideResponse {
    try await beginForeground()
    defer { finish() }
    let manager: ClefFlashManager
    if case .clef(let cached) = loaded, let reused = cached as? ClefFlashManager {
      manager = reused
    } else {
      unload()
      manager = try await ClefFlashManager.load(from: directory("clef-flash-9b"))
      loaded = .clef(manager)
    }
    let criteria = Dictionary(uniqueKeysWithValues: request.candidates.map { ($0, $0) })
    let result = try await manager.answer(
      state: request.context,
      questions: [("action", .choice(instructions: try request.instruction(), criteria: criteria))])
    guard let answer = result.answers.first, answer.optionIDs.count == answer.probabilities.count
    else {
      throw URLError(.cannotParseResponse)
    }
    let probabilities = Dictionary(
      uniqueKeysWithValues: zip(answer.optionIDs, answer.probabilities.map(Double.init)))
    return MLDecideResponse(
      selected: answer.choice, probabilities: probabilities, modelId: "clef-flash-9b",
      latencyMs: result.totalMilliseconds)
  }

  func complete(_ request: MLCompleteRequest, model id: String,
                in store: ModelStore = ModelStore(root: ModelArtifactStore.shared.modelsRootURL),
                turn: NativeToolTurn? = nil,
                chat: Bool = false,
                onText: @Sendable (String) -> Void = { _ in }) async throws -> MLCompleteResponse {
    guard (1...2048).contains(request.maxTokens), (0...2).contains(request.temperature),
      !request.prompt.isEmpty,
      request.prompt.utf8.count + (request.systemPrompt?.utf8.count ?? 0) <= 65536
    else { throw URLError(.badURL) }
    try await beginForeground()
    defer { finish() }
    let start = ContinuousClock.now
    let model: ModelContainer
    let speculation: SpeculativeDecodingConfig?
    if chat { watchMemoryPressure() }
    if case .language(id, store.root, let cached, let configuration) = loaded {
      speculation = configuration
      model = cached
    } else {
      unload()
      let manifest = try NativeModelCatalog.manifest(id)
      guard LocalLLMRouter.canColdLoad(id, manifest: manifest, chat: chat) else {
        throw LocalLLMRouter.insufficientMemory
      }
      let target = try directory(for: manifest, in: store)
      try Task.checkCancellation()
      // File verification takes seconds on a cold disk. Recheck immediately
      // before allocating so closing or opening other apps can change the result.
      guard !chat || LocalLLMRouter.canColdLoad(id, manifest: manifest, chat: true) else {
        throw LocalLLMRouter.insufficientMemory
      }
      model = try await VLMModelFactory.shared.loadContainer(from: target, using: LocalTokenizerLoader())
      try Task.checkCancellation()
      if chat, releaseAfterTurn { throw LocalLLMRouter.insufficientMemory }
      speculation = id == "inkling-2-mini" ? try await loadInklingDrafter(target: target, in: store) : nil
      try Task.checkCancellation()
      if chat, releaseAfterTurn { throw LocalLLMRouter.insufficientMemory }
      loaded = .language(id, store.root, model, speculation)
    }
    let session = ChatSession(
      model, instructions: turn?.system ?? request.systemPrompt, speculativeDecoding: speculation,
      generateParameters: GenerateParameters(
        maxTokens: request.maxTokens, temperature: Float(request.temperature)),
      additionalContext: id == "inkling-2-mini" ? ["reasoning_effort": "none"] : ["enable_thinking": false],
      tools: turn?.tools)
    var text = ""
    do {
      if let turn {
        var reply = NativeToolTurn.Reply()
        for try await event in session.streamDetails(to: turn.messages) {
          try Task.checkCancellation()
          if chat, releaseAfterTurn { throw LocalLLMRouter.insufficientMemory }
          try reply.append(event)
        }
        text = try reply.encoded()
        onText(text)
      } else {
        for try await part in session.streamResponse(to: request.prompt) {
          try Task.checkCancellation()
          if chat, releaseAfterTurn { throw LocalLLMRouter.insufficientMemory }
          text += part
          onText(part)
        }
      }
      try Task.checkCancellation()
    } catch {
      // Cancellation ends the consumer before MLX finishes its GPU work. Keep the
      // foreground slot until the next turn can safely reuse the model.
      await session.synchronize()
      throw error
    }
    let latency = (ContinuousClock.now - start).components
    return MLCompleteResponse(
      text: text, modelId: id,
      latencyMs: Double(latency.seconds) * 1e3 + Double(latency.attoseconds) * 1e-15)
  }

  /// The quantized verifier and the official DSpark sidecar have separate immutable receipts.
  private func loadInklingDrafter(target: URL, in store: ModelStore) async throws -> SpeculativeDecodingConfig? {
    guard let sidecar = try store.verifiedEntry(for: NativeModelCatalog.drafterManifest()) else { return nil }
    let fm = FileManager.default
    let overlay = fm.temporaryDirectory.appendingPathComponent("vapor-dspark-" + UUID().uuidString)
    try fm.createDirectory(at: overlay, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: overlay) }
    let files = try NativeModelCatalog.manifest("inkling-2-mini").files
    for file in files {
      try fm.createSymbolicLink(at: overlay.appendingPathComponent(file.path),
                                withDestinationURL: target.appendingPathComponent(file.path))
    }
    try fm.createSymbolicLink(at: overlay.appendingPathComponent("mtp.safetensors"),
                              withDestinationURL: sidecar.appendingPathComponent("mtp.safetensors"))
    let drafter = try await MTPDrafterModelFactory.visionLanguage.loadContainer(from: overlay, using: LocalTokenizerLoader())
    return try SpeculativeDecodingConfig(mtpDrafter: drafter, blockSize: 8)
  }

}
