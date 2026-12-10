// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation
import ImageIO
import VaporMacCore

/// PNG compatibility for clients that still request an icon and then fetch it by digest.
enum LocalIconGenerator {
    static func response(_ request: MLIconRequest, store: ModelArtifactStore) throws -> MLIconResponse {
        let size = max(32, min(request.sizePx, 256))
        let avatar = EntityAvatar(kind: .session, id: request.seedKey)
        var pixels = [UInt8]()
        pixels.reserveCapacity(size * size * 3)
        for y in 0..<size {
            for x in 0..<size {
                // Sample pixel centers so cell edges round to the same pixels as the Rust renderer.
                let column = (2 * x + 1) * 7 / (2 * size)
                let row = (2 * y + 1) * 7 / (2 * size)
                let rgb = avatar.isLit(column: column, row: row) ? avatar.accent : EntityAvatar.background
                pixels.append(UInt8(truncatingIfNeeded: rgb >> 16))
                pixels.append(UInt8(truncatingIfNeeded: rgb >> 8))
                pixels.append(UInt8(truncatingIfNeeded: rgb))
            }
        }
        let png = NSMutableData()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: size * 3,
                                  space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        let bytes = png as Data
        return try MLIconResponse(sha256: store.storeBlob(bytes), pngBase64: bytes.base64EncodedString(), width: size, height: size,
                                  generator: "vapor.avatar.v1")
    }
}
