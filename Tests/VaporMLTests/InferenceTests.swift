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
      let request = MLEmbedRequest(inputs: [
        "A kitten sleeps on the sofa", "A diesel freight locomotive carries coal",
        "A young cat naps on the couch",
      ])
      let response = try await engine.embed(request)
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
