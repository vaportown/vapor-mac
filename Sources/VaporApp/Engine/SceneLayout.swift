// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation

extension VaporScene {
    enum Surface: Sendable { case workspace, grid, reader, section }

    /// One grid computation serves paint, reveal, navigation and hit testing.
    /// No row views, layout probes or text measurements participate.
    struct Layout: Equatable, Sendable {
        let size: CGSize
        let grid: CGRect
        let reader: CGRect
        let columns: Int
        let cell: CGSize
        let count: Int
        let gridLimit: CGFloat
        static let gap: CGFloat = 8
        let margin: CGFloat

        init(size: CGSize, count: Int, surface: Surface, reading: Bool,
             split: CGFloat? = nil, columns: Int? = nil, height: CGFloat? = nil) {
            func dimension(_ value: CGFloat) -> CGFloat {
                value.isFinite ? max(0, min(value, 65536)) : 0
            }
            let width = dimension(size.width)
            let available = dimension(size.height)
            self.size = .init(width: width, height: available)
            self.count = max(0, count)
            margin = surface == .section ? 0 : 12
            let boundary: CGFloat
            switch surface {
            case .section, .grid: boundary = width
            case .reader: boundary = 0
            case .workspace where !reading: boundary = width
            case .workspace where width < 680: boundary = 0
            case .workspace:
                boundary = max(300, min(width - 344, dimension(split ?? (width * 0.52)))).rounded(.down)
            }
            grid = .init(x: 0, y: 0, width: boundary, height: available)
            reader = .init(x: boundary, y: 0, width: width - boundary, height: available)
            let inner = max(0, boundary - margin * 2)
            let fit = max(1, Int((inner + Self.gap) / 268))
            let maximum = surface == .section ? 1024 : max(1, Int((inner + Self.gap) / 84))
            self.columns = max(1, min(columns ?? fit, maximum))
            let gaps = CGFloat(self.columns - 1) * Self.gap
            cell = .init(width: max(0, inner - gaps) / CGFloat(self.columns),
                         height: min(512, max(44, dimension(height ?? 120))))
            let rows = self.count > 0 ? 1 + (self.count - 1) / self.columns : 0
            let extent = CGFloat(rows) * (cell.height + Self.gap) - Self.gap + margin * 2
            gridLimit = max(0, extent - available)
        }

        var stride: CGFloat { cell.height + Self.gap }

        func rect(_ index: Int, offset: CGFloat) -> CGRect {
            .init(x: grid.minX + margin + CGFloat(index % columns) * (cell.width + Self.gap),
                  y: grid.minY + margin + CGFloat(index / columns) * stride - offset,
                  width: cell.width, height: cell.height)
        }

        func visible(_ offset: CGFloat) -> Range<Int> {
            guard !grid.isEmpty, !cell.width.isZero else { return 0..<0 }
            let first = max(0, Int(floor((offset - margin + Self.gap) / stride)))
            let end = max(first, Int(ceil((offset + grid.height - margin) / stride)))
            return min(count, first * columns)..<min(count, end * columns)
        }

        func reveal(_ index: Int, from offset: CGFloat) -> CGFloat {
            let tile = rect(index, offset: offset)
            let delta: CGFloat
            if tile.minY < grid.minY || tile.height > grid.height {
                delta = tile.minY - grid.minY - margin
            } else if tile.maxY > grid.maxY {
                delta = tile.maxY - grid.maxY + margin
            } else {
                return offset
            }
            return max(0, min(gridLimit, offset + delta))
        }
    }
}
