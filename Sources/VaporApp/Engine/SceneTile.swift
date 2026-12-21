// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A Metal instance contains exactly two packed float4 values. The CPU and
/// shader share a top-left origin. Working in integer pixels keeps neighboring
/// glyphs out of the sample even at a fractional scroll offset.
struct SceneTile: Equatable {
    let position: SIMD4<Float>
    let source: SIMD4<Float>

    init?(frame: CGRect, clip: CGRect, scale: CGFloat, x: Int, y: Int, width: Int, height: Int,
          viewport: CGSize, sheet: CGSize) {
        guard scale.isFinite, scale > 0, !frame.isEmpty, !clip.isEmpty,
              !frame.isInfinite, !clip.isInfinite, x >= 0, y >= 0, width > 0, height > 0,
              frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
              clip.minX.isFinite, clip.minY.isFinite, clip.width.isFinite, clip.height.isFinite,
              viewport.width.isFinite, viewport.height.isFinite, sheet.width.isFinite, sheet.height.isFinite,
              CGFloat(x) + CGFloat(width) <= sheet.width, CGFloat(y) + CGFloat(height) <= sheet.height,
              viewport.width > 0, viewport.height > 0 else { return nil }
        let origin = CGPoint(x: (frame.minX * scale).rounded(), y: (frame.minY * scale).rounded())
        guard origin.x.isFinite, origin.y.isFinite else { return nil }
        let bounds = CGRect(origin: origin, size: CGSize(width: width, height: height))
        let mask = frame.intersection(clip)
        guard !mask.isEmpty else { return nil }
        let left = max(0, bounds.minX, (mask.minX * scale).rounded())
        let top = max(0, bounds.minY, (mask.minY * scale).rounded())
        let right = min(viewport.width, bounds.maxX, (mask.maxX * scale).rounded())
        let bottom = min(viewport.height, bounds.maxY, (mask.maxY * scale).rounded())
        guard right > left, bottom > top else { return nil }
        position = SIMD4(Float(left), Float(top), Float(right), Float(bottom))
        source = SIMD4(Float(CGFloat(x) + left - origin.x), Float(CGFloat(y) + top - origin.y),
                       Float(CGFloat(x) + right - origin.x), Float(CGFloat(y) + bottom - origin.y))
    }
}

/// Traverse front to back. Coarse horizontal bands rule out distant rows
/// before an exact check. Touching edges never cover a pixel.
struct SceneCoverage {
    private var rows: [Int: [CGRect]] = [:]

    private func bands(_ rect: CGRect) -> ClosedRange<Int>? {
        guard !rect.isEmpty, rect.minY.isFinite, rect.maxY.isFinite,
              rect.minY >= -16384, rect.maxY <= 16384 else { return nil }
        let first = Int(floor(rect.minY / 48))
        let last = Int(ceil(rect.maxY / 48)) - 1
        return first...max(first, last)
    }

    mutating func cover(_ rect: CGRect) {
        guard let bands = bands(rect) else { return }
        for row in bands { rows[row, default: []].append(rect) }
    }

    func intersects(_ rect: CGRect) -> Bool {
        guard let bands = bands(rect) else { return true }
        for row in bands {
            guard let candidates = rows[row] else { continue }
            for other in candidates where other.minX < rect.maxX && rect.minX < other.maxX
                && other.minY < rect.maxY && rect.minY < other.maxY { return true }
        }
        return false
    }
}
