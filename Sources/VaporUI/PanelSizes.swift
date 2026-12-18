// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Observation
import SwiftUI
import VaporMacCore

/// Store only dimensions and opaque keys. Lengths distinguish absent fields,
/// separators inside names, and different UTF-8 spellings of the same title.
/// A resize affects the displayed record, even while the cursor moves ahead.
// spec[impl ui.panel.resizable] spec[impl field.panel.height]
@Observable @MainActor
public final class PanelSizes {
    package struct Key: Hashable, Sendable {
        fileprivate let digest: Data

        private init(_ values: [String?]) {
            var hash = SHA256()
            for value in values {
                let bytes = value.map { Data($0.utf8) }
                var length = Int64(bytes?.count ?? -1).bigEndian
                withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
                if let bytes { hash.update(data: bytes) }
            }
            digest = Data(hash.finalize())
        }

        package static func session(_ identity: String) -> Self { Self(["grid", "session", identity]) }
        package static func mission(host: String, id: String) -> Self { Self(["grid", "mission", host, id]) }

        package static func height(_ subject: FieldSubject) -> Self {
            Self(["height", subject.kind == .mission ? "mission" : "session", subject.host, subject.id, subject.project])
        }
    }

    private struct Size: Codable {
        let key: Data
        let points: Double?
    }

    private static let preference = "vapor.panel.sizes.v1"
    private static let limit = 256
    private let defaults: UserDefaults?
    private var sizes: [Data: Size] = [:]
    @ObservationIgnored private var order: [Data] = []

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        guard let data = defaults?.data(forKey: Self.preference), data.count <= 65_536,
              let saved = try? JSONDecoder().decode([Size].self, from: data) else { return }
        for item in saved.suffix(Self.limit) {
            guard item.key.count == SHA256.Digest.byteCount, Self.valid(item.points), sizes[item.key] == nil else { continue }
            sizes[item.key] = item
            order.append(item.key)
        }
    }

    private static func valid(_ points: Double?) -> Bool {
        guard let points else { return true }
        return points.isFinite && (1...65_536).contains(points)
    }

    /// A reset explicitly follows the window even if the person had a
    /// different global width before per-conversation sizing was available.
    package func points(for key: Key, fallback: Double? = nil) -> Double? {
        guard let item = sizes[key.digest] else { return fallback }
        return item.points
    }

    /// An arrow at a limit, or a drag back to the starting point, must
    /// preserve the preferred height for when the keyboard goes away.
    package func resizeHeight(from height: Double, by offset: Double, available: Double, for key: Key) {
        let target = FieldPanelLayout.height(available: available, preferred: height + offset)
        guard target != height else { return }
        remember(target, for: key)
    }

    package func remember(_ points: Double?, for key: Key) {
        guard Self.valid(points) else { return }
        let digest = key.digest
        if let current = sizes[digest], current.points == points { return }
        order.removeAll { $0 == digest }
        if order.count >= Self.limit { sizes[order.removeFirst()] = nil }
        order.append(digest)
        sizes[digest] = Size(key: digest, points: points)
        guard let defaults, let data = try? JSONEncoder().encode(order.compactMap({ sizes[$0] })) else { return }
        defaults.set(data, forKey: Self.preference)
    }
}

extension EnvironmentValues {
    @Entry public var panelSizes: PanelSizes?
}

#if os(macOS)
extension View {
    /// Use the same focus ownership as other selectors. Grid movement must
    /// stay suspended while an arrow adjusts the divider.
    package func panelResizeKeys(_ adjust: @escaping @MainActor (KeyEquivalent) -> Bool) -> some View {
        modifier(VaporSelectorFocus(menu: nil, keyDown: adjust))
    }
}
#endif
