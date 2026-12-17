// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

/// Each section starts a new row. A short row may borrow a nearer column
/// for a step, but reversing direction should land on the original item.
// spec[impl ui.focus.navigation]
public enum SpatialNavigation {
    public enum Direction: Sendable { case left, right, up, down }

    public static func move<ID: Equatable>(
        rows: [[ID]], current: ID?, direction: Direction, preferredColumn: Int?
    ) -> (id: ID, preferredColumn: Int?)? {
        let rows = rows.filter { !$0.isEmpty }
        guard let current, let y = rows.firstIndex(where: { $0.contains(current) }),
              let x = rows[y].firstIndex(of: current) else {
            let forwards = direction == .right || direction == .down
            return (forwards ? rows.first?.first : rows.last?.last).map { ($0, nil) }
        }
        switch direction {
        case .left, .right:
            let next = x + (direction == .left ? -1 : 1)
            return (rows[y].indices.contains(next) ? rows[y][next] : current, nil)
        case .up, .down:
            let next = y + (direction == .up ? -1 : 1)
            guard rows.indices.contains(next) else { return (current, preferredColumn) }
            let column = max(0, preferredColumn ?? x)
            return (rows[next][min(column, rows[next].count - 1)], column)
        }
    }

    public static func rows<ID>(_ items: [ID], columns: Int) -> [[ID]] {
        let width = min(max(1, columns), max(1, items.count))
        return stride(from: 0, to: items.count, by: width).map { start in
            Array(items[start..<min(start + width, items.count)])
        }
    }
}
