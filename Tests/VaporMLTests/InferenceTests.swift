// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import ImageIO
import MLX
import VaporMacCore
import XCTest

@testable import VaporML

final class InferenceTests: XCTestCase, @unchecked Sendable {
  func testEmbeddingQuantizationPreservesSignsAndCosineScale() throws {
    var vector = [Float](repeating: -0.5, count: 256)
    vector[0] = 1
    vector[7] = 0.5
    let item = try NativeInference.quantize(vector)
    XCTAssertEqual(Array(item.vecInt8.prefix(3)), [127, -64, -64])
    XCTAssertEqual(item.vecBitsHex, "81" + String(repeating: "00", count: 31))
    XCTAssertThrowsError(try NativeInference.quantize([Float.nan]))
  }

  func testEmbeddingGenerationTracksVerifiedArtifactsAndDependency() throws {
    let manifest = try NativeModelCatalog.manifest("embeddinggemma-2")
    let actual = try NativeInference.embeddingGeneration(for: manifest)
    XCTAssertEqual(actual,
      "mlx-community/embeddinggemma-2-4bit@8ab839e127cb8cb305edd71fb7a02c82f2d49ab3"
      + "/tokenizer-4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4"
      + "/mlx-swift-lm-d8d2de27f4d5e8b90e28e1759af4489021f4154f/search-query+untitled-document/256-peak-int8-sign-lsb-v1")
    let lockfile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Package.resolved")
    struct Lockfile: Decodable {
      struct Pin: Decodable {
        struct State: Decodable { let revision: String }
        let identity: String
        let state: State
      }
      let pins: [Pin]
    }
    let lock = try JSONDecoder().decode(Lockfile.self, from: Data(contentsOf: lockfile))
    XCTAssertEqual(lock.pins.first { $0.identity == "mlx-swift-lm" }?.state.revision, NativeInference.embeddingLibraryRevision)
    let other = try ModelManifest(repository: manifest.repository, revision: String(repeating: "a", count: 40), files: manifest.files)
    XCTAssertNotEqual(try NativeInference.embeddingGeneration(for: other), actual)
    let incomplete = try ModelManifest(repository: manifest.repository, revision: manifest.revision,
                                       files: manifest.files.filter { $0.path != "tokenizer.json" })
    XCTAssertThrowsError(try NativeInference.embeddingGeneration(for: incomplete))
    for purpose in [MLEmbedRequest.Purpose.query, .document] {
      let response = MLEmbedResponse(modelId: "embeddinggemma-2", embeddings: [], generation: actual, purpose: purpose)
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
      XCTAssertEqual(json["generation"] as? String, actual)
      XCTAssertEqual(json["purpose"] as? String, purpose.rawValue)
    }
    let old = try JSONDecoder().decode(MLEmbedResponse.self, from: Data(#"{"model_id":"older","dimensions":256,"embeddings":[]}"#.utf8))
    XCTAssertNil(old.generation)
    XCTAssertNil(old.purpose)
  }

  // spec[test search.vector.local]
  func testWorkerHandlesCompletionAndDecisionsWhileEmbeddingsStayInApp() async throws {
    let session = workerSession()
    defer { session.invalidateAndCancel() }
    let router = routerWithWorker(session)
    let completion = try await router.complete(.init(prompt: "synthetic completion"))
    XCTAssertEqual(completion.text, "worker completion")
    let decision = try await router.decide(.init(taskKind: "Classify", context: "Sample", candidates: ["a", "b"]))
    XCTAssertEqual(decision.selected, "b")
    for purpose: MLEmbedRequest.Purpose? in [nil, .query, .document] {
      // Native validation runs before opening a model, even on a machine with weights installed.
      do {
        _ = try await router.embed(.init(inputs: ["synthetic search text"], dimensions: 1, purpose: purpose))
        XCTFail("Expected the installed encoder to reject an unsupported dimension")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .badURL)
      }
    }
  }

  func testMissingEmbeddingModelDoesNotFallBackToTheWorker() async throws {
    let manifest = try NativeModelCatalog.manifest("embeddinggemma-2")
    let store = ModelStore(root: ModelArtifactStore.shared.modelsRootURL)
    try XCTSkipIf(store.installedEntry(for: manifest) != nil, "Requires a store without the embedding model")
    let session = workerSession()
    defer { session.invalidateAndCancel() }
    let router = routerWithWorker(session)
    for purpose: MLEmbedRequest.Purpose? in [nil, .query, .document] {
      do {
        _ = try await router.embed(.init(inputs: ["synthetic private text"], purpose: purpose))
        XCTFail("Expected a missing model error")
      } catch ModelArtifactStore.ArtifactError.missingArtifact(let name) {
        XCTAssertEqual(name, manifest.name)
      }
    }
  }

  private func workerSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [InferenceWorker.self]
    return URLSession(configuration: configuration)
  }

  private func routerWithWorker(_ session: URLSession) -> LocalLLMRouter {
    LocalLLMRouter(endpointURL: URL(string: "http://127.0.0.1:18765"), session: session)
  }

  func testDecisionRejectsDuplicateCandidatesBeforeLoading() async {
    let router = LocalLLMRouter()
    do {
      _ = try await router.decide(
        .init(taskKind: "Classify", context: "Sample", candidates: ["a", "a"]))
      XCTFail("Expected invalid candidate list")
    } catch let error as URLError {
      XCTAssertEqual(error.code, .badURL)
    } catch { XCTFail("Unexpected error: \(error)") }
  }

  func testMediaAttachmentsKeepTextPositionsAndRejectInvalidInput() throws {
    let legacy = try JSONDecoder().decode(MLEmbedRequest.self, from: Data(#"{"inputs":["old"],"dimensions":256}"#.utf8))
    XCTAssertNil(legacy.attachments)
    XCTAssertEqual(try EmbeddingMedia(legacy).inputs().count, 1)
    let image = MLEmbedRequest.Attachment(inputIndex: 1, format: .image, data: Data("invalid image".utf8))
    XCTAssertThrowsError(try EmbeddingMedia(.init(inputs: [""], attachments: [image])))
    XCTAssertThrowsError(try EmbeddingMedia(.init(inputs: ["", ""], attachments: [image, image])))
    XCTAssertThrowsError(try EmbeddingMedia(.init(inputs: ["", ""], attachments: [image])).inputs())
    let truncated = MLEmbedRequest.Attachment(inputIndex: 0, format: .pcm16Mono16kHz, data: Data(count: 3201))
    XCTAssertThrowsError(try EmbeddingMedia(.init(inputs: [""], attachments: [truncated])))
  }

  func testLargerMacUsesInstalledSmallerModelWithoutSubstitutingAnExplicitChoice() throws {
    let large = LocalLLMRouter.selectModels(for: .init(physicalMemoryBytes: 36 << 30, isIOS: false))
    XCTAssertEqual(try LocalLLMRouter.completionModel(nil, selection: large) { $0 == "gemma-4-e4b" }, "gemma-4-e4b")
    XCTAssertEqual(try LocalLLMRouter.completionModel("inkling-2-mini", selection: large) { _ in false }, "inkling-2-mini")
    XCTAssertEqual(try LocalLLMRouter.completionModel(nil, selection: large, canLoad: { $0 == "gemma-4-e4b" }) { _ in true }, "gemma-4-e4b")
    XCTAssertThrowsError(try LocalLLMRouter.completionModel("inkling-2-mini", selection: large, canLoad: { _ in false }) { _ in true })
    XCTAssertThrowsError(try LocalLLMRouter.completionModel(nil, selection: large, canLoad: { _ in false }) { _ in true })
    let phone = LocalLLMRouter.selectModels(for: .init(physicalMemoryBytes: 8 << 30, isIOS: true))
    XCTAssertThrowsError(try LocalLLMRouter.completionModel("gemma-4-26b-a4b", selection: phone) { _ in true })
  }

  func testManifestInventoryIncludesInferenceFiles() throws {
    let catalog = try NativeModelCatalog.manifests()
    XCTAssertEqual(
      Set(catalog.keys),
      [
        "embeddinggemma-2", "inkling-2-mini", "gemma-4-e4b",
        "gemma-4-e2b", "gemma-4-26b-a4b", "cerebellum-2b", "clef-flash-9b", "silero-vad", "parakeet-keywords",
      ])
    let decision = try XCTUnwrap(catalog["cerebellum-2b"])
    XCTAssertTrue(decision.files.contains { $0.path == "heads.pt" })
  }

  func testLegacyIconEndpointUsesOnlyTheSeedAndKeepsTheBlobReadable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ModelArtifactStore(modelsRootURL: root.appendingPathComponent("models"), blobsRootURL: root.appendingPathComponent("blobs"))
    let server = VaporMLServer(store: store)
    func request(_ title: String, slot: Int) async throws -> MLIconResponse {
      let body = try JSONEncoder().encode(MLIconRequest(seedKey: "example-42", prompt: title, providerSlot: slot, sizePx: 70))
      let reply = await server.dispatchHTTP(method: "POST", path: "/v1/ml/icon", body: body)
      XCTAssertEqual(reply.status, 200)
      return try JSONDecoder().decode(MLIconResponse.self, from: reply.data)
    }
    let before = try await request("Before", slot: 1)
    let after = try await request("After", slot: 3)
    XCTAssertEqual(before, after)
    XCTAssertEqual(after.generator, "vapor.avatar.v1")
    XCTAssertEqual(after.width, 70)
    XCTAssertEqual(after.height, 70)
    let blob = await server.dispatchHTTP(method: "GET", path: "/v1/blobs/" + after.sha256, body: Data())
    XCTAssertEqual(blob.status, 200)
    XCTAssertEqual(blob.data, Data(base64Encoded: after.pngBase64))
    let source = try XCTUnwrap(CGImageSourceCreateWithData(blob.data as CFData, nil))
    let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
    func pixel(_ x: Int, _ y: Int) throws -> [UInt8] {
      let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
      let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
      context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      let rgb = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
      return [rgb[0], rgb[1], rgb[2]]
    }
    XCTAssertEqual(try pixel(15, 15), [0xDA, 0x9D, 0xE3])
    XCTAssertEqual(try pixel(35, 15), [0x18, 0x20, 0x2B])
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.modelsRootURL.path))
  }

  /// Set the model ID and a dedicated VAPOR_MODELS_DIR to qualify the local inference entry point.
  func testInstalledModelQualification() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let id = env["VAPOR_QUALIFY_MODEL"], env["VAPOR_MODELS_DIR"] != nil else {
      throw XCTSkip("Requires a designated model and qualification store")
    }
    if let library = env["VAPOR_QUALIFY_METALLIB"] { GPU.metallib = URL(fileURLWithPath: library) }
    let engine = NativeInference.shared
    switch id {
    case "embeddinggemma-2":
      let session = workerSession()
      defer { session.invalidateAndCancel() }
      let router = routerWithWorker(session)
      let manifest = try NativeModelCatalog.manifest(id)
      let generation = try NativeInference.embeddingGeneration(for: manifest)
      let request = MLEmbedRequest(inputs: [
        "A kitten sleeps on the sofa", "A diesel freight locomotive carries coal",
        "A young cat naps on the couch",
      ], purpose: .document)
      let response = try await router.embed(request)
      XCTAssertEqual(response.generation, generation)
      XCTAssertEqual(response.purpose, .document)
      let query = try await router.embed(.init(inputs: ["Which animal is asleep?"], purpose: .query))
      XCTAssertEqual(query.generation, generation)
      XCTAssertEqual(query.purpose, .query)
      XCTAssertEqual(query.embeddings.first?.vecInt8.count, 256)
      let vectors = response.embeddings.map { $0.vecInt8.map(Double.init) }
      func cosine(_ x: [Double], _ y: [Double]) -> Double {
        func dot(_ x: [Double], _ y: [Double]) -> Double {
          zip(x, y).reduce(0) { $0 + $1.0 * $1.1 }
        }
        return dot(x, y) / (dot(x, x) * dot(y, y)).squareRoot()
      }
      XCTAssertEqual(vectors.count, 3)
      XCTAssertGreaterThan(cosine(vectors[0], vectors[2]), cosine(vectors[0], vectors[1]))
    case "embeddinggemma-2-media":
      // A synthetic two-color PNG and a one-second 440 Hz tone exercise both model encoders.
      let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAIAAADYYG7QAAAAc0lEQVR42s3OsQ0AMAjAMJ/O54V+ESnZjXml+PdAgiBBkCBIECQIEgQJggRBgiBBkCBIECQIEgQJggRBgiBBkCBIECQIEgQJggRBgiBBkCBIECQIEgQJggRBgiBBkCBIECQIEgQJggRBgiBBkCBIECQIuhbqceQRImBXIQAAAABJRU5ErkJggg=="))
      let samples = (0..<16000).map { Int16(16_384 * sin(Double($0) * 440 * 2 * .pi / 16000)).littleEndian }
      let result = try await engine.embed(.init(inputs: ["", ""], attachments: [
        .init(inputIndex: 0, format: .image, data: png),
        .init(inputIndex: 1, format: .pcm16Mono16kHz, data: samples.withUnsafeBytes { Data($0) }),
      ]))
      XCTAssertEqual(result.embeddings.count, 2)
      XCTAssertEqual(result.embeddedAttachmentIndices, [0, 1])
      XCTAssertEqual(result.embeddings.map { $0.vecInt8.count }, [256, 256])
      XCTAssertNotEqual(result.embeddings[0].vecBitsHex, result.embeddings[1].vecBitsHex)
    case "cerebellum-2b", "clef-flash-9b":
      let request = MLDecideRequest(
        taskKind: "Which team should handle this support ticket?",
        context: "The customer's card was charged twice for the same purchase.",
        candidates: ["billing", "technical support", "warehouse"])
      let response: MLDecideResponse
      if id == "cerebellum-2b" {
        response = try await engine.decideWithCerebellum(request)
      } else if #available(macOS 15, iOS 18, *) {
        response = try await engine.decideWithClef(request)
      } else {
        throw XCTSkip("Clef requires Core ML multifunction support")
      }
      XCTAssertEqual(response.modelId, id)
      XCTAssertEqual(response.selected, "billing")
      XCTAssertEqual(response.probabilities.values.reduce(0, +), 1, accuracy: 0.001)
      if id == "cerebellum-2b" { XCTAssertNotNil(response.escalateProbability) }
    case "gemma-4-e2b", "gemma-4-e4b", "gemma-4-26b-a4b", "inkling-2-mini":
      let response = try await engine.complete(
        .init(
          prompt: "Name the planet we live on. Answer in one word.", maxTokens: 12, temperature: 0),
        model: id)
      XCTAssertEqual(response.modelId, id)
      XCTAssertTrue(response.text.lowercased().contains("earth"), response.text)
    default: XCTFail("Unknown qualification model: \(id)")
    }
  }
}

private final class InferenceWorker: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url,
          let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
    let payload: String
    switch url.path {
    case "/v1/ml/complete":
      payload = #"{"text":"worker completion","model_id":"fixture","latency_ms":0}"#
    case "/v1/ml/decide":
      payload = #"{"selected":"b","probabilities":{"a":0,"b":1},"model_id":"fixture","latency_ms":0}"#
    default:
      XCTFail("Only completion and decision requests may reach the configured worker")
      client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(payload.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
