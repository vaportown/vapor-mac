// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import Foundation
import ImageIO

/// A replacement rectangle in top-left coordinates, relative to exactly one
/// frame. The full canvas size and origin stay fixed for the entire view.
public struct TabRegion: Equatable, Sendable {
    public let x, y, width, height: Int
    public let base: UInt64

    public init(x: Int, y: Int, width: Int, height: Int, base: UInt64) throws {
        guard (0..<4096).contains(x), (0..<4096).contains(y), base > 0,
              (1...(4096 - x)).contains(width), (1...(4096 - y)).contains(height)
        else { throw TabLinkError.invalid }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.base = base
    }
}

/// A display image always covers the whole tab. Compose a patch into a new
/// bitmap before replacing the current image or accepting input against it.
// spec[impl view.remote.stills-sealed]
public struct TabImage: Sendable {
    public let pixels: CGImage
    public let origin: String
    public let revision: UInt64

    init(decodedVideo pixels: CGImage, origin: String, revision: UInt64) {
        self.pixels = pixels
        self.origin = origin
        self.revision = revision
    }

    public init(_ frame: TabFrame, over previous: Self? = nil) throws {
        guard let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                                                          [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == (frame.region?.width ?? frame.width),
              image.height == (frame.region?.height ?? frame.height)
        else { throw TabLinkError.invalid }
        if let rect = frame.region {
            guard let previous, previous.revision == rect.base, previous.origin == frame.origin,
                  previous.pixels.width == frame.width, previous.pixels.height == frame.height,
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: frame.width, height: frame.height,
                                         bitsPerComponent: 8, bytesPerRow: 4 * frame.width, space: space,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw TabLinkError.invalid }
            bitmap.interpolationQuality = .none
            bitmap.setBlendMode(.copy)
            bitmap.draw(previous.pixels, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
            bitmap.draw(image, in: CGRect(x: rect.x, y: frame.height - rect.y - rect.height,
                                          width: rect.width, height: rect.height))
            guard let updated = bitmap.makeImage() else { throw TabLinkError.unavailable }
            pixels = updated
        } else {
            pixels = image
        }
        origin = frame.origin
        revision = frame.revision
    }
}
#endif
