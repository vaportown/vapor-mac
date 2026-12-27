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
            self.init(task, current: current, includeWorking: false)
        }

        fileprivate init?(_ task: TaskRecord, current: Bool, includeWorking: Bool) {
            guard current, task.state == .working, !task.needsYou,
                  let label = TaskPresentation.activity(task.headline), includeWorking || label != "Working",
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

/// The renderer supplies visibility, selection, and connection state. A mounted
/// row establishes a baseline, including a generic Working label. Only a newer
/// public activity on this same wrapper can light the row.
// spec[impl session.live.freshness] spec[impl session.live.activity] spec[impl ui.motion.reduced]
public struct ActivitySweepState: Equatable, Sendable {
    private let sample: PublicSessionActivity.Sample?

    public init(task: TaskRecord, active: Bool) {
        let eligible = active && task.updatedAtSecs > 0 && task.updatedAtSecs >= task.createdAtSecs
            && task.landing == nil
        sample = .init(task, current: eligible, includeWorking: true)
    }

    public var active: Bool { sample.map { $0.label != "Working" } ?? false }

    /// Coalesce updates during a pass. Neither a clock tick nor a repeated
    /// snapshot is evidence of new work, even when the task timestamp advances.
    public func shouldPlay(previous: Self?, now: UInt64, playing: Bool = false) -> Bool {
        guard !playing, let before = previous?.sample, let sample,
              sample.updated > before.updated, sample.label != before.label else { return false }
        return continues(before, now: now, maxAge: 3)
    }

    public func canContinue(previous: Self?, now: UInt64) -> Bool {
        guard let previous, previous.active, let before = previous.sample else { return false }
        return continues(before, now: now, maxAge: 10)
    }

    private func continues(_ before: PublicSessionActivity.Sample, now: UInt64, maxAge: UInt64) -> Bool {
        guard active, let sample, sample.scope == before.scope, sample.updated >= before.updated,
              sample.updated <= now else { return false }
        return now - sample.updated <= maxAge
    }
}
