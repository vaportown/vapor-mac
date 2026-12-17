// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import ImageIO
import UniformTypeIdentifiers
import VaporMacCore

/// Render only bytes verified by the mounted reader. A replacement or a
/// disconnect can happen while ImageIO is preparing a thumbnail.
// spec[impl session.live.revocation] spec[impl files.preview.from-paired-host]
public enum NearbyFileDisplay: Sendable {
    case text(String)
    case image(CGImage)
    case unavailable

    @MainActor public static func load(_ reader: NearbyFilePreview.Reader, for selection: PhonePanelOffer) async -> Self? {
        guard selection.matches(reader), let data = reader.content, let offer = reader.viewing else { return nil }
        let next = await decode(data, format: offer.format)
        guard !Task.isCancelled, selection.matches(reader), reader.viewing == offer else { return nil }
        return next
    }

    /// Never execute markup or follow a reference. A PNG must be a complete
    /// single image within the phone's pixel budget.
    @concurrent package static func decode(_ data: Data, format: NearbyFilePreview.Format) async -> Self {
        guard format == .png else {
            guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .unavailable }
            return .text(text)
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 16_777_216 / h,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1600
              ] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return .unavailable }
        return .image(image)
    }
}
