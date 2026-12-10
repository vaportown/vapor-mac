// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreImage
import Foundation
import ImageIO
import MLX
import MLXLMCommon
import MLXVLM
import VaporMacCore

struct EmbeddingMedia {
  private let request: MLEmbedRequest

  init(_ request: MLEmbedRequest) throws {
    let attachments = request.attachments ?? []
    guard request.dimensions == 256, (1...32).contains(request.inputs.count),
      request.inputs.allSatisfy({ $0.utf8.count <= 32_768 }), attachments.count <= 4
    else { throw URLError(.badURL) }
    var indexes = Set<Int>()
    var total = 0
    for attachment in attachments {
      let count = attachment.data.count
      guard request.inputs.indices.contains(attachment.inputIndex), indexes.insert(attachment.inputIndex).inserted,
        (1...4_194_304).contains(count)
      else { throw URLError(.badURL) }
      total += count
      guard total <= 4_194_304 else { throw URLError(.dataLengthExceedsMaximum) }
      if attachment.format == .pcm16Mono16kHz {
        guard count.isMultiple(of: 2), (3200...960_000).contains(count) else { throw URLError(.badURL) }
      }
    }
    self.request = request
  }

  /// Only in-memory image and PCM bytes cross this boundary. Each attachment augments one text item.
  func inputs() throws -> [EmbeddingInput] {
    var inputs = request.inputs.map { EmbeddingInput(text: $0) }
    for attachment in request.attachments ?? [] {
      let part: EmbeddingInput.Part
      switch attachment.format {
      case .image:
        let data = attachment.data as CFData
        guard let source = CGImageSourceCreateWithData(data, [kCGImageSourceShouldCache: false] as CFDictionary),
          let type = CGImageSourceGetType(source) as String?, ["public.png", "public.jpeg"].contains(type),
          CGImageSourceGetCount(source) == 1,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          (1...8192).contains(width), (1...8192).contains(height), width * height <= 20_000_000
        else { throw URLError(.cannotDecodeContentData) }
        let options: [CFString: Any] = [
          kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: 1024,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
          throw URLError(.cannotDecodeContentData)
        }
        part = .image(.ciImage(CIImage(cgImage: image)))
      case .pcm16Mono16kHz:
        let samples = attachment.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Float] in
          stride(from: 0, to: raw.count, by: 2).map { index in
            Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index, as: Int16.self))) / 32_768
          }
        }
        part = .audio(.array(MLXArray(samples).materialized()))
      }
      let index = attachment.inputIndex
      inputs[index] = EmbeddingInput([.text(request.inputs[index]), part])
    }
    return inputs
  }
}
