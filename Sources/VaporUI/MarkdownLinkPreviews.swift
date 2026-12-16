// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private struct MarkdownLinkPreviewsKey: EnvironmentKey {
    static let defaultValue: MarkdownLinkPreviews? = nil
}

package extension EnvironmentValues {
    var markdownLinkPreviews: MarkdownLinkPreviews? {
        get { self[MarkdownLinkPreviewsKey.self] }
        set { self[MarkdownLinkPreviewsKey.self] = newValue }
    }
}

/// The window supplies the loader. A document, an offscreen row, or an
/// accessibility query by itself can only read the memory cache.
// spec[impl markdown.remote.no-fetch]
@MainActor
package final class MarkdownLinkPreviews {
    enum Result: Sendable {
        case summary(MarkdownLinkSummary)
        case icon(CGImage)
        case unavailable

        var lifetime: Duration {
            switch self {
            case .summary: .seconds(60)
            case .icon: .seconds(3_600)
            case .unavailable: .seconds(30)
            }
        }
    }

    private let fetch: @Sendable (MarkdownLinkRequest) async -> Data?
    private var cache: [MarkdownLinkRequest: (result: Result, expires: ContinuousClock.Instant)] = [:]
    private var pending: [MarkdownLinkRequest: Task<Result, Never>] = [:]
    private let observers = NSHashTable<MarkdownLinkView>.weakObjects()

    package init(fetch: @escaping @Sendable (MarkdownLinkRequest) async -> Data?) {
        self.fetch = fetch
    }

    func observe(_ view: MarkdownLinkView) { observers.add(view) }

    func cached(_ request: MarkdownLinkRequest) -> Result? {
        guard let entry = cache[request], entry.expires > .now else { return nil }
        return entry.result
    }

    func preview(_ request: MarkdownLinkRequest) async -> Result {
        if let value = cached(request) { return value }
        if let current = pending[request] { return await current.value }
        guard pending.count < 4, !Task.isCancelled else { return .unavailable }
        let task = Task.detached(priority: .utility) { [fetch] () -> Result in
            guard let data = await fetch(request), !data.isEmpty, data.count <= request.limit else { return .unavailable }
            if let kind = request.kind {
                guard let summary = MarkdownLinkSummary(data, kind: kind) else { return .unavailable }
                return .summary(summary)
            }
            guard let image = Self.decodeIcon(data) else { return .unavailable }
            return .icon(image)
        }
        pending[request] = task
        let result = await task.value
        pending[request] = nil
        cache = cache.filter { $0.value.expires > .now }
        if cache.count >= 96, let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
            cache[oldest.key] = nil
        }
        cache[request] = (result, .now.advanced(by: result.lifetime))
        if case .icon = result {
            for view in observers.allObjects where view.chips.contains(where: { $0.request == request }) {
                view.needsDisplay = true
            }
        }
        return result
    }

    private nonisolated static func decodeIcon(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.ico, .png, .jpeg, .gif, .webP].contains(where: { $0.identifier == type }),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...1_024).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...1_024).contains(height) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 40,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
#endif
