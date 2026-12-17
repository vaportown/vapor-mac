// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Only public working labels seen while this row was visible. A repeated
/// label can be another snapshot of one call. It is never a call count.
// spec[impl session.activity.tools-summarized] spec[impl session.activity.no-arguments]
public struct PublicSessionActivity: Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        fileprivate struct Scope: Equatable, Sendable {
            let ids: [Data?]
            let created: UInt64
            let pid: UInt32?
        }
        fileprivate let scope: Scope
        fileprivate let updated: UInt64
        fileprivate let label: String

        public init?(_ task: TaskRecord, current: Bool) {
            guard current, task.state == .working, !task.needsYou,
                  let label = TaskPresentation.activity(task.headline), label != "Working",
                  !task.id.isEmpty else { return nil }
            let native = task.facets["vapor.native_session"]
            let ids: [String?] = [task.hostId, task.id, task.sessionId, task.accountId, task.provider.rawValue,
                                  task.rexSession, task.rexWindow, task.rexBlock,
                                  native?["id"]?.stringValue, native?["account_id"]?.stringValue]
            guard ids.allSatisfy({ ($0?.utf8.count ?? 0) <= 512 }) else { return nil }
            scope = Scope(ids: ids.map { $0.map { Data($0.utf8) } }, created: task.createdAtSecs, pid: task.pid)
            updated = task.updatedAtSecs
            self.label = label
        }
    }

    private var last: Sample?
    private var groups: [String] = []

    public init() {}

    public mutating func observe(_ sample: Sample?) {
        if !continues(sample) { groups.removeAll(keepingCapacity: true) }
        last = sample
        guard let sample, sample.label != "Thinking", groups.last != sample.label else { return }
        groups.append(sample.label)
        if groups.count > 4 { groups.removeFirst() }
    }

    /// The current label already appears in SessionDisplay. Keep its recent
    /// predecessors stable both before and after SwiftUI delivers onChange.
    public func recentTools(for sample: Sample?) -> [String] {
        guard continues(sample), let sample else { return [] }
        let prior = groups.last == sample.label ? groups.dropLast() : groups[...]
        return Array(prior.suffix(3))
    }

    private func continues(_ sample: Sample?) -> Bool {
        guard let sample, let last else { return false }
        return sample.scope == last.scope && sample.updated >= last.updated
    }
}
