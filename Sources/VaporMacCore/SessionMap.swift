// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension TaskRecord {
    /// Rebuild the base groups only if their sorting inputs changed.
    package func canRefreshSubject(with other: TaskRecord, order: SessionMap.Order) -> Bool {
        createdAtSecs == other.createdAtSecs
            && SessionIdentity.same(project, other.project)
            && (order == .latest || SessionIdentity.same(title, other.title))
    }
}

/// A view of the unplaced slots in SessionGrid.personOrder. Keep only identities
/// in a projection. Reading order stays the same when the number of columns changes.
public struct SessionMap: Equatable, Sendable {
    public static let embeddingLimit = 160
    public enum Order: String, Sendable, CaseIterable {
        case map
        case latest
    }

    private let positions: [String: Int]

    public init(order: [String]) {
        var ranks = [String: Int](minimumCapacity: order.count)
        for id in order where ranks[id] == nil { ranks[id] = ranks.count }
        positions = ranks
    }

    /// spec[impl session.grid.fallback]
    /// The first row in each group is its most recently started session. Inside
    /// one project, prefer distinctive words shared by two or more titles.
    /// Don't read a prompt, a path, or the text of a notification for a label.
    public static func localOrder(_ rows: [TaskRecord]) -> [String] {
        guard rows.count > 2 else { return rows.map(\.hostIdentity) }
        let groups = Dictionary(grouping: rows.indices, by: { rows[$0].project })
        var ordered: [String] = []
        ordered.reserveCapacity(rows.count)
        for i in rows.indices {
            guard let group = groups[rows[i].project], group.first == i else { continue }
            if group.count < 3 {
                ordered += group.map { rows[$0].hostIdentity }
                continue
            }
            let words = group.map { index -> Set<String> in
                let title = String(rows[index].title.prefix(96)).lowercased()
                return Set(title.split { !$0.isLetter && !$0.isNumber }
                    .filter { $0.count >= 4 }.map { String($0) })
            }
            var counts: [String: Int] = [:]
            for title in words {
                for word in title { counts[word, default: 0] += 1 }
            }
            let keys = words.map { title in
                title.filter { counts[$0, default: 0] > 1 }.min {
                    let a = counts[$0, default: 0], b = counts[$1, default: 0]
                    if a != b { return a < b }
                    return $0.count != $1.count ? $0.count > $1.count : $0 < $1
                }
            }
            let bySubject = Dictionary(grouping: group.indices, by: { keys[$0] })
            for j in group.indices {
                guard let key = keys[j], let related = bySubject[key] else {
                    ordered.append(rows[group[j]].hostIdentity)
                    continue
                }
                if related.first == j { ordered += related.map { rows[group[$0]].hostIdentity } }
            }
        }
        return ordered
    }

    /// spec[impl session.grid.semantic]
    /// Follow the closest unused neighbor, starting with the newest session.
    /// Ties keep the input order. Only the bounded embedding worker builds
    /// this path, never a view update or a keyboard event.
    public static func semanticOrder(_ ids: [String], vectors: [String: [Float]]) throws -> SessionMap? {
        guard ids.count <= embeddingLimit else { return nil }
        let available = ids.filter { id in
            guard let vector = vectors[id], vector.count == 256, vector.allSatisfy(\.isFinite) else { return false }
            return vector.contains { $0 != 0 }
        }
        guard available.count > 2 else { return nil }
        var rest = available[1...]
        var path = [available[0]]
        while let previous = path.last, !rest.isEmpty, let source = vectors[previous] {
            try Task.checkCancellation()
            var closest = rest.startIndex
            var best = -Float.infinity
            for i in rest.indices {
                guard let candidate = vectors[rest[i]] else { continue }
                var similarity: Float = 0
                for j in source.indices { similarity += source[j] * candidate[j] }
                if similarity > best {
                    closest = i
                    best = similarity
                }
            }
            path.append(rest.remove(at: closest))
        }
        return Self(order: path)
    }

    /// Rows without a usable vector stay in their fallback positions. A
    /// filtered grid is a subsequence, never an independently trained map.
    public func applying(to rows: [TaskRecord]) -> [TaskRecord] {
        guard !positions.isEmpty else { return rows }
        // The ranks are dense. Collect the present indices once, including
        // for filtered grids that skip some ranks. Never sort on a key press.
        var ranked = [Int](repeating: -1, count: positions.count)
        var targets: [Int] = []
        targets.reserveCapacity(min(positions.count, rows.count))
        for i in rows.indices {
            guard let rank = positions[rows[i].hostIdentity], ranked[rank] == -1 else { continue }
            ranked[rank] = i
            targets.append(i)
        }
        guard targets.count > 1 else { return rows }
        var result = rows
        for (destination, source) in zip(targets, ranked.lazy.filter { $0 >= 0 }) where destination != source {
            result[destination] = rows[source]
        }
        return result
    }

    /// spec[impl session.grid.recent]
    public static func latest(_ rows: [TaskRecord]) -> SessionMap {
        Self(order: rows.sorted(by: precedesInLatest).map(\.hostIdentity))
    }

    package static func precedesInLatest(_ lhs: TaskRecord, _ rhs: TaskRecord) -> Bool {
        if lhs.updatedAtSecs != rhs.updatedAtSecs { return lhs.updatedAtSecs > rhs.updatedAtSecs }
        if lhs.createdAtSecs != rhs.createdAtSecs { return lhs.createdAtSecs > rhs.createdAtSecs }
        return lhs.hostIdentity < rhs.hostIdentity
    }
}
