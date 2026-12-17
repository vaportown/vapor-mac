// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

extension NearbyFilePreview.Offer {
    var label: String {
        switch format {
        case .png: "Shared PNG"
        case .markdown: "Shared Markdown"
        case .json: "Shared JSON"
        case .text: "Shared text"
        }
    }
}

struct IOSFilePreview: View {
    let reader: NearbyFilePreview.Reader
    let offer: NearbyFilePreview.Offer
    @Binding var full: Bool
    let compact: Bool
    @State private var display: Display?
    @State private var limit = 8_192

    private enum Display: Sendable {
        case text(String)
        case image(CGImage)
        case unavailable
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(verbatim: offer.label).font(IOSType.headline).lineLimit(2)
                Spacer()
                if !compact {
                    Button(full ? "Restore" : "Expand") { full.toggle() }
                        .buttonStyle(.ios(.secondary))
                        .accessibilityIdentifier("ios.files.expand")
                }
                Button("Done") { reader.collapse() }.buttonStyle(.ios(.secondary))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ios.files.done")
            }
            if reader.offer == offer, reader.content != nil, let display {
                switch display {
                case .text(let text):
                    let boundary = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: String(text[..<boundary]))
                                .font(VaporFont.code(14))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("ios.files.text")
                            if boundary < text.endIndex {
                                Button("More text") { limit += 8_192 }.buttonStyle(.ios(.secondary))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .image(let image):
                    Image(image, scale: 1, label: Text("Shared PNG preview")).resizable().scaledToFit()
                        .accessibilityIdentifier("ios.files.image")
                case .unavailable:
                    Text("This file can’t be previewed.").font(IOSType.reading)
                }
            } else {
                Text("Checking the preview with your Mac…").font(IOSType.reading)
                Spacer()
            }
        }
        .padding(IOSMetric.gutter)
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .task(id: reader.content != nil) {
            display = nil
            guard let data = reader.content, reader.offer == offer else { return }
            let next = await Self.decode(data, format: offer.format)
            guard !Task.isCancelled, reader.offer == offer, reader.content != nil else { return }
            display = next
        }
    }

    /// The Mac and phone verify the same bytes. Never execute markup or
    /// follow a reference in a file. Decode a single bounded PNG thumbnail.
    @concurrent private static func decode(_ data: Data, format: NearbyFilePreview.Format) async -> Display {
        guard format == .png else {
            guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .unavailable }
            return .text(text)
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 16_777_216 / h,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1600
              ] as CFDictionary) else { return .unavailable }
        return .image(image)
    }
}
