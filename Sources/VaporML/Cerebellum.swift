// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import MLX
import MLXLMCommon
import MLXNN
import Tokenizers
import VaporMacCore

/// One prefill of the pinned Cerebellum-2B backbone followed by its trained set-pointer and rejection heads.
/// The state can attend to the state, and the decision branch can attend to both segments.
struct Cerebellum {
  private let weights: [String: MLXArray]
  private let tokenizer: any Tokenizers.Tokenizer

  init(directory: URL) async throws {
    tokenizer = try await AutoTokenizer.from(modelFolder: directory)
    let original = try MLX.loadArrays(url: directory.appendingPathComponent("model.safetensors"))
    let prefix = "model.language_model."
    var weights = Dictionary(
      uniqueKeysWithValues: original.compactMap { key, value -> (String, MLXArray)? in
        key.hasPrefix(prefix) ? (String(key.dropFirst(prefix.count)), value) : nil
      })
    // Only read raw contiguous BF16 tensors. The table describes this manifest's verified
    // PyTorch archive. Loading never executes the checkpoint's pickle or Python model code.
    struct HeadTensor: Decodable {
      let offset: Int
      let shape: [Int]
    }
    guard let url = Bundle.module.url(forResource: "cerebellum-heads", withExtension: "json") else {
      throw CocoaError(.fileNoSuchFile)
    }
    let layout = try JSONDecoder().decode([String: HeadTensor].self, from: Data(contentsOf: url))
    let bytes = try Data(
      contentsOf: directory.appendingPathComponent("heads.pt"), options: .mappedIfSafe)
    for (name, tensor) in layout {
      let end = tensor.offset + tensor.shape.reduce(2, *)
      guard (0...bytes.count).contains(tensor.offset), end <= bytes.count else {
        throw CocoaError(.fileReadCorruptFile)
      }
      weights[name] = MLXArray(
        bytes.subdata(in: tensor.offset..<end), tensor.shape, dtype: .bfloat16
      ).asType(.float32)
    }
    self.weights = weights
  }

  private func weight(_ name: String) throws -> MLXArray {
    guard let tensor = weights[name] else {
      throw ModelArtifactStore.ArtifactError.missingArtifact(name)
    }
    return tensor
  }

  private func project(_ x: MLXArray, _ name: String) throws -> MLXArray {
    let product = try matmul(x, weight(name + ".weight").T)
    if let bias = weights[name + ".bias"] { return product + bias }
    return product
  }

  private func qwenNorm(_ x: MLXArray, _ name: String) throws -> MLXArray {
    try MLXFast.rmsNorm(x, weight: weight(name + ".weight") + 1, eps: 1e-6)
  }

  private func linearAttention(_ x: MLXArray, _ name: String) throws -> MLXArray {
    let length = x.dim(1)
    let qkv = try project(x, name + ".in_proj_qkv")
    let padding = MLXArray.zeros([1, 3, qkv.dim(2)], dtype: qkv.dtype)
    let kernel = try weight(name + ".conv1d.weight").transposed(0, 2, 1)
    let convolved = silu(conv1d(concatenated([padding, qkv], axis: 1), kernel, groups: qkv.dim(2)))
    let parts = convolved.split(parts: 3, axis: -1).map { $0.reshaped(1, length, 16, 128) }
    let q = MLXFast.rmsNorm(parts[0], weight: .mlxNone, eps: 1e-6 / 128) / 128
    let k = MLXFast.rmsNorm(parts[1], weight: .mlxNone, eps: 1e-6 / 128) / Float(128).squareRoot()
    let (context, _) = try gatedDeltaUpdate(
      q: q, k: k, v: parts[2],
      a: project(x, name + ".in_proj_a"), b: project(x, name + ".in_proj_b"),
      aLog: weight(name + ".A_log"), dtBias: weight(name + ".dt_bias"))
    let z = try project(x, name + ".in_proj_z").reshaped(1, length, 16, 128)
    let norm = try MLXFast.rmsNorm(
      context.asType(.float32), weight: weight(name + ".norm.weight").asType(.float32), eps: 1e-6)
    let hidden = (norm * silu(z.asType(.float32))).asType(x.dtype)
    return try project(hidden.reshaped(1, length, 2048), name + ".out_proj")
  }

  private func fullAttention(_ x: MLXArray, _ name: String, mask: MLXArray) throws -> MLXArray {
    let length = x.dim(1)
    let qg = try project(x, name + ".q_proj").reshaped(1, length, 8, 512).split(parts: 2, axis: -1)
    func rotary(_ value: MLXArray) -> MLXArray {
      MLXFast.RoPE(
        value.transposed(0, 2, 1, 3), dimensions: 64, traditional: false, base: 10_000_000,
        scale: 1, offset: 0)
    }
    let q = try rotary(qwenNorm(qg[0], name + ".q_norm"))
    let k = try rotary(
      qwenNorm(project(x, name + ".k_proj").reshaped(1, length, 2, 256), name + ".k_norm"))
    let v = try project(x, name + ".v_proj").reshaped(1, length, 2, 256).transposed(0, 2, 1, 3)
    let attended = MLXFast.scaledDotProductAttention(
      queries: q, keys: k, values: v, scale: 1.0 / 16, mask: .array(mask))
    let gated = attended.transposed(0, 2, 1, 3) * sigmoid(qg[1])
    return try project(gated.reshaped(1, length, 2048), name + ".o_proj")
  }

  func decide(_ request: MLDecideRequest) throws -> MLDecideResponse {
    let start = Date()
    func marker(_ name: String) throws -> Int {
      guard let id = tokenizer.convertTokenToId("<|" + name + "|>") else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return id
    }
    func encode(_ text: String, limit: Int) -> [Int] {
      let literal = text.replacingOccurrences(of: "<|", with: "<¦").replacingOccurrences(
        of: "|>", with: "¦>")
      let ids = tokenizer.encode(text: literal, addSpecialTokens: false)
      return ids.count <= limit ? ids : Array(ids.prefix(limit / 2) + ids.suffix(limit / 2))
    }
    var ids = try [marker("fim_prefix")] + encode(request.context, limit: 1023)
    let stateLength = ids.count
    ids += try [marker("fim_middle")] + encode(request.instruction(), limit: 256)
    var optionEnds: [Int32] = []
    for choice in request.candidates {
      ids += try [marker("box_start")] + encode(choice, limit: 64) + [marker("box_end")]
      optionEnds.append(Int32(ids.count - 1))
    }
    ids.append(try marker("fim_suffix"))
    let tokens = MLXArray(ids.map(Int32.init))
    var x = try take(weight("embed_tokens.weight"), tokens, axis: 0).expandedDimensions(axis: 0)
    let positions = MLXArray(0..<ids.count)
    let blocked =
      (positions.expandedDimensions(axis: 1) .< stateLength)
      .&& (positions.expandedDimensions(axis: 0) .>= stateLength)
    let mask = MLX.where(blocked, MLXArray(-Float.infinity), MLXArray(Float(0))).asType(x.dtype)
    for index in 0..<24 {
      let name = "layers." + String(index)
      let norm = try qwenNorm(x, name + ".input_layernorm")
      x =
        try x
        + (index % 4 == 3
          ? fullAttention(norm, name + ".self_attn", mask: mask)
          : linearAttention(norm, name + ".linear_attn"))
      let residual = try qwenNorm(x, name + ".post_attention_layernorm")
      let gated =
        try silu(project(residual, name + ".mlp.gate_proj"))
        * project(residual, name + ".mlp.up_proj")
      x = try x + project(gated, name + ".mlp.down_proj")
    }
    let hidden = try qwenNorm(x, "norm")[0].asType(.float32)
    let decision = hidden[ids.count - 1]
    let options = take(hidden, MLXArray(optionEnds), axis: 0)
    let head = "pointer_head."
    // PyTorch RMSNorm defaults to the runtime dtype's machine epsilon in the trained heads.
    let eps = Float(0.0078125)
    let q = try project(
      MLXFast.rmsNorm(
        gelu(project(decision, head + "q_proj.0")),
        weight: weight(head + "q_proj.2.weight"), eps: eps), head + "q_proj.3")
    var set = try project(options, head + "opt_in_proj")
    let fused =
      try matmul(set, weight(head + "set_attn.in_proj_weight").T)
      + weight(head + "set_attn.in_proj_bias")
    let count = request.candidates.count
    let qkv = fused.split(parts: 3, axis: -1).map {
      $0.reshaped(1, count, 4, 128).transposed(0, 2, 1, 3)
    }
    let attended = MLXFast.scaledDotProductAttention(
      queries: qkv[0], keys: qkv[1], values: qkv[2],
      scale: 1 / Float(128).squareRoot(), mask: .none)
    set = try MLXFast.rmsNorm(
      set
        + project(attended.transposed(0, 2, 1, 3).reshaped(count, 512), head + "set_attn.out_proj"),
      weight: weight(head + "norm1.weight"), eps: eps)
    set = try MLXFast.rmsNorm(
      set + project(gelu(project(set, head + "ffn.0")), head + "ffn.2"),
      weight: weight(head + "norm2.weight"), eps: eps)
    let probabilities = softmax(matmul(set, q) / Float(512).squareRoot()).asArray(Float.self).map(
      Double.init)
    guard let best = probabilities.indices.max(by: { probabilities[$0] < probabilities[$1] }) else {
      throw URLError(.cannotParseResponse)
    }
    let ranked = probabilities.sorted(by: >)
    let margin = count == 1 ? 1 : ranked[0] - ranked[1]
    let entropy =
      probabilities.reduce(0.0) { $0 - $1 * log(max(1e-9, $1)) } / log(Double(max(count, 2)))
    let stats = MLXArray([ranked[0], margin, entropy, min(1, Double(count) / 32)].map(Float.init))
    let features = try concatenated(
      [project(decision, "escalate_head.state_proj"), stats], axis: 0)
    let rejection = try softmax(
      project(gelu(project(features, "escalate_head.mlp.0")), "escalate_head.mlp.2")
    ).asArray(Float.self)[1]
    return MLDecideResponse(
      selected: request.candidates[best],
      probabilities: Dictionary(uniqueKeysWithValues: zip(request.candidates, probabilities)),
      modelId: "cerebellum-2b", latencyMs: Date().timeIntervalSince(start) * 1000,
      needsEscalation: rejection >= 0.5 || ranked[0] < 0.65, escalateProbability: Double(rejection))
  }
}
