// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Navigation metadata shared with the relay's APNs sender. No task text is needed to route a push.
public struct PushRoute: Decodable, Equatable, Sendable {
    public enum Destination: String, Sendable { case tasks, pool }
    public let destination: Destination
    public let hostId: String?
    public let taskId: String?

    public init(hostId: String, taskId: String) {
        destination = .tasks
        self.hostId = hostId
        self.taskId = taskId
    }

    private enum CodingKeys: String, CodingKey { case aps, vapor }
    private struct APS: Decodable { let category: String? }
    private struct Metadata: Decodable {
        let eventType: String?
        let hostId: String?
        let taskId: String?
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let metadata = try container.decodeIfPresent(Metadata.self, forKey: .vapor)
        let category = try container.decodeIfPresent(APS.self, forKey: .aps)?.category
        let poolEvents = ["limit_hit", "reset_eligible", "handoff_committed"]
        let poolCategories = ["VAPOR_LIMIT", "VAPOR_RESET", "VAPOR_HANDOFF"]
        destination = poolEvents.contains(metadata?.eventType ?? "") || poolCategories.contains(category ?? "")
            ? .pool : .tasks
        hostId = metadata?.hostId
        let sessionEvent = metadata?.eventType == "task_updated" || (metadata?.eventType == nil && category == "VAPOR_TASK")
        taskId = destination == .tasks && sessionEvent ? metadata?.taskId : nil
    }
}

/// Keep the Mac and session identifiers separate even while the host list is refreshing.
/// Swift String equality normalizes Unicode, but relay identifiers are opaque bytes.
public struct CompanionSessionSelection: Sendable {
    public struct Target: Equatable, Sendable {
        fileprivate let host: String?
        fileprivate let session: String

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.session.utf8.elementsEqual(rhs.session.utf8) && SessionIdentity.same(lhs.host, rhs.host)
        }

        public func matches(_ row: TaskRecord) -> Bool {
            self == Target(host: row.hostId, session: row.id)
        }

        fileprivate func resolve(in rows: [TaskRecord]) -> TaskRecord? {
            var found: TaskRecord?
            for row in rows where matches(row) {
                guard found == nil else { return nil }
                found = row
            }
            return found
        }
    }

    public private(set) var pending: Target?
    public private(set) var detail: Target?

    public init() {}

    public mutating func receive(_ route: PushRoute) {
        reset()
        guard route.destination == .tasks, let host = route.hostId, !host.isEmpty,
              let id = route.taskId, !id.isEmpty else { return }
        pending = Target(host: host, session: id)
    }

    public func requested(in rows: [TaskRecord]) -> TaskRecord? { pending?.resolve(in: rows) }
    public func inspected(in rows: [TaskRecord]) -> TaskRecord? { detail?.resolve(in: rows) }

    public mutating func open(_ row: TaskRecord) {
        pending = nil
        detail = Target(host: row.hostId, session: row.id)
    }

    public mutating func cancelPending() { pending = nil }
    public mutating func dismiss() { detail = nil }
    public mutating func reset() { self = Self() }
}
