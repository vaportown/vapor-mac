// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A visible line has an immutable key for its shaped text, color, size and
/// scale. Moving it or changing its clip is free. Keep only active slots and
/// recycle vacant runs before considering a larger sheet.
struct SceneAtlas<Key: Hashable> {
    struct Extent: Equatable {
        let width: Int
        let height: Int
    }

    struct Cell: Equatable {
        let x: Int
        let y: Int
        let extent: Extent
    }

    struct Item {
        let key: Key
        let extent: Extent
    }

    struct Plan {
        let sheet: Extent
        let cells: [Key: Cell]
        let uploads: [Key]
    }

    /// Color emoji and ordinary text share a premultiplied BGRA sheet.
    /// A page grows in powers of two up to 16 MiB, with no overflow pages.
    private(set) var sheet = Extent(width: 1024, height: 256)
    private(set) var cells = [Key: Cell]()
    private var rows: [Row] = []
    private var bottom = 0

    private struct Row {
        let y: Int
        let height: Int
        var spans: [Range<Int>]

        mutating func reserve(_ width: Int) -> Int? {
            guard let index = spans.firstIndex(where: { $0.count >= width }) else { return nil }
            let space = spans[index]
            if space.count == width {
                spans.remove(at: index)
            } else {
                spans[index] = (space.lowerBound + width)..<space.upperBound
            }
            return space.lowerBound
        }

        mutating func release(_ cell: Cell) {
            var lo = cell.x
            var hi = lo + cell.extent.width
            let index = spans.firstIndex { $0.upperBound >= lo } ?? spans.count
            while index < spans.count, spans[index].lowerBound <= hi {
                let space = spans.remove(at: index)
                lo = min(lo, space.lowerBound)
                hi = max(hi, space.upperBound)
            }
            spans.insert(lo..<hi, at: index)
        }
    }

    private mutating func insert(_ item: Item) -> Bool {
        let size = item.extent
        guard size.width <= sheet.width else { return false }
        let height = ((size.height + 7) / 8) * 8
        for index in rows.indices where rows[index].height == height {
            if let x = rows[index].reserve(size.width) {
                cells[item.key] = Cell(x: x, y: rows[index].y, extent: size)
                return true
            }
        }
        guard bottom + height <= sheet.height else { return false }
        let gap = size.width..<sheet.width
        rows.append(Row(y: bottom, height: height, spans: gap.isEmpty ? [] : [gap]))
        cells[item.key] = Cell(x: 0, y: bottom, extent: size)
        bottom += height
        return true
    }

    /// Place the complete draw list transactionally. Failed plans leave
    /// existing pixels addressable only through the preceding frame.
    mutating func plan(_ items: [Item], repaint: Set<Key> = []) -> Plan? {
        guard items.count <= 4096 else { return nil }
        var wanted = Set<Key>()
        wanted.reserveCapacity(items.count)
        for item in items {
            guard (1...4096).contains(item.extent.width), (1...2048).contains(item.extent.height),
                  wanted.insert(item.key).inserted else { return nil }
            if let old = cells[item.key], old.extent != item.extent { return nil }
        }
        var next = self
        for (key, cell) in cells where !wanted.contains(key) {
            if let i = next.rows.firstIndex(where: { $0.y == cell.y }) {
                next.rows[i].release(cell)
            }
            next.cells.removeValue(forKey: key)
        }
        var uploads: [Key] = []
        for item in items {
            if next.cells[item.key] != nil {
                if repaint.contains(item.key) { uploads.append(item.key) }
                continue
            }
            if next.insert(item) {
                uploads.append(item.key)
            } else {
                return repack(items)
            }
        }
        self = next
        return Plan(sheet: sheet, cells: cells, uploads: uploads)
    }

    private mutating func repack(_ items: [Item]) -> Plan? {
        // Wider runs first fill the back of each row with narrow labels.
        let sorted = items.sorted { $0.extent.width > $1.extent.width }
        let wide = sorted.first.map { $0.extent.width > 2048 } ?? false
        var width = wide ? 4096 : min(sheet.width, 2048)
        var height = min(sheet.height, 4_194_304 / width)
        while width * height <= 4_194_304 {
            var next = Self()
            next.sheet = Extent(width: width, height: height)
            if sorted.allSatisfy({ next.insert($0) }) {
                self = next
                return Plan(sheet: sheet, cells: cells, uploads: sorted.map(\.key))
            }
            if width == 1024, height >= 512 { width *= 2 } else { height *= 2 }
        }
        return nil
    }
}
