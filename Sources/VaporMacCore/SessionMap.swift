// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension TaskRecord {
    /// Rebuild the base groups only if their sorting inputs changed.
    package func canRefreshSubject(with other: TaskRecord, groupsBySubject: Bool) -> Bool {
        createdAtSecs == other.createdAtSecs
            && SessionIdentity.same(project, other.project)
            && (!groupsBySubject || SessionIdentity.same(title, other.title))
    }
}

/// A view of the unplaced slots in SessionGrid.personOrder. Keep ranks and local
/// colour indices here. Reading order stays the same when the column count changes.
public struct SessionMap: Equatable, Sendable {
    public static let embeddingLimit = 160
    package static let topicLimit = 8
    public enum Order: String, Sendable, CaseIterable {
        case map
        case latest
    }

    private let positions: [String: Int]
    private var topics: [String: Int] = [:]
    private var names: [Int: String] = [:]

    package struct Topic: Equatable, Sendable, Identifiable {
        package let id: Int
        package let name: String
    }

    /// spec[impl session.grid.topics]
    /// Use the same name on a cell and in the key. Filtering changes the
    /// number of visible members, never the name or colour of the group.
    package func subject(for id: String) -> Topic? {
        guard let slot = topics[id] else { return nil }
        return Topic(id: slot, name: names[slot] ?? "Topic \(slot + 1)")
    }

    package func named(with documents: [String: SessionTopicNames.Document]) -> Self {
        var result = self
        result.names = SessionTopicNames.names(for: topics, documents: documents)
        return result
    }

    package var embeddingCount: Int { topics.count }
    package var topicCount: Int { Set(topics.values).count }
    package func topic(for id: String) -> Int? { topics[id] }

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

    /// spec[impl session.grid.semantic] spec[impl session.grid.embeddings]
    /// Start with the newest session. Finish one topic before moving to
    /// another, then improve the order within each topic.
    /// Only the bounded embedding worker builds it, never a view or key event.
    public static func semanticOrder(_ ids: [String], vectors: [String: [Float]]) throws -> SessionMap? {
        guard ids.count <= embeddingLimit else { return nil }
        var seen = Set<String>()
        var available = [String]()
        var units = [[Float]]()
        for id in ids where seen.insert(id).inserted {
            guard let vector = vectors[id], vector.count == 256 else { continue }
            let norm = vector.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot()
            guard norm.isFinite, norm > 0 else { continue }
            available.append(id)
            units.append(vector.map { $0 / norm })
        }
        let count = available.count
        guard count > 2 else { return nil }
        var similarity = [Float](repeating: 0, count: count * count)
        for i in units.indices {
            try Task.checkCancellation()
            for j in 0..<i {
                let a = units[i], b = units[j]
                var dot: Float = 0
                for k in a.indices { dot += a[k] * b[k] }
                similarity[i * count + j] = dot
                similarity[j * count + i] = dot
            }
        }
        var linkage = similarity
        let topics = try subjectGroups(available, similarity: &linkage)
        let slots = available.map { topics[$0] }
        var remaining = Array(1..<count)
        var path = [0]
        while let last = path.last, !remaining.isEmpty {
            let row = last * count
            var next = 0
            for i in remaining.indices.dropFirst() {
                let same = slots[remaining[i]] == slots[last]
                let bestSame = slots[remaining[next]] == slots[last]
                let closer = similarity[row + remaining[i]] > similarity[row + remaining[next]]
                if (same && !bestSame) || (same == bestSame && closer) {
                    next = i
                }
            }
            path.append(remaining.remove(at: next))
        }
        try improveNeighbors(&path, slots: slots, similarity: similarity)
        var map = Self(order: path.map { available[$0] })
        map.topics = topics
        return map
    }

    /// A greedy walk can strand a session far from its closest match. One
    /// bounded 2-opt pass reverses stretches inside a topic. Only the two
    /// boundary edges change. Keep the first session in each group fixed.
    private static func improveNeighbors(_ path: inout [Int], slots: [Int?], similarity: [Float]) throws {
        let count = path.count
        var nearest = [Int?](repeating: nil, count: count)
        for i in path.indices {
            var best = -Float.infinity
            for j in path.indices where i != j {
                let score = similarity[i * count + j]
                if score > best {
                    nearest[i] = j
                    best = score
                } else if score == best {
                    // Equal vectors carry no preference. Keep their start order.
                    nearest[i] = nil
                }
            }
        }
        func edge(_ i: Int, _ j: Int) -> Float {
            guard j < count else { return 0 }
            let a = path[i], b = path[j]
            guard slots[a] == slots[b] else { return 0 }
            // Count both directions when a pair are each other's closest match.
            return similarity[a * count + b] + (nearest[a] == b ? 1 : 0) + (nearest[b] == a ? 1 : 0)
        }
        for i in 0..<(count - 2) {
            try Task.checkCancellation()
            var gain: Float = 0.0001
            var end = i + 1
            for j in (i + 2)..<count {
                guard slots[path[i]] == slots[path[j]] else { break }
                let delta = edge(i, j) - edge(i, i + 1) + edge(i + 1, j + 1) - edge(j, j + 1)
                if delta > gain {
                    gain = delta
                    end = j
                }
            }
            if end > i + 1 { path[(i + 1)...end].reverse() }
        }
    }

    /// spec[impl session.grid.avatar]
    /// Average linkage keeps a single bridge between two subjects from joining
    /// them. Break ties by identity so a change in activity cannot repaint a set.
    private static func subjectGroups(_ ids: [String], similarity: inout [Float]) throws -> [String: Int] {
        let n = ids.count
        var groups = ids.indices.sorted { ids[$0] < ids[$1] }.map { [$0] }
        while groups.count > 1 {
            try Task.checkCancellation()
            var best = -Float.infinity
            var left = 0, right = 1
            for j in 1..<groups.count {
                let row = groups[j][0] * n
                for i in 0..<j {
                    let score = similarity[row + groups[i][0]]
                    if score > best {
                        best = score
                        left = i
                        right = j
                    }
                }
            }
            // Embedded documents share a large common component. In the
            // generated windows, even unrelated pairs often score 0.75.
            if groups.count <= topicLimit && best < 0.80 { break }
            let a = groups[left], b = groups.remove(at: right)
            let x = a[0] * n, y = b[0] * n
            for other in groups where other[0] != a[0] {
                let i = other[0]
                let score = (similarity[x + i] * Float(a.count) + similarity[y + i] * Float(b.count))
                    / Float(a.count + b.count)
                similarity[x + i] = score
                similarity[i * n + a[0]] = score
            }
            groups[left].append(contentsOf: b)
        }
        var result: [String: Int] = [:]
        for (topic, indices) in groups.enumerated() {
            for index in indices { result[ids[index]] = topic }
        }
        return result
    }

    /// Freeze fallback slots before the first filter. A row with no admitted
    /// vector never inherits the colour of a neighbour occupying its old slot.
    package func projected(onto rows: [TaskRecord]) -> Self {
        var result = Self(order: applying(to: rows).map(\.hostIdentity))
        result.topics = topics.filter { result.positions[$0.key] != nil }
        let visible = Set(result.topics.values)
        result.names = names.filter { visible.contains($0.key) }
        return result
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
