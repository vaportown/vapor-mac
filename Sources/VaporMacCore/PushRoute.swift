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
        fileprivate var confirmed: CompanionMissionChat.Receipt?

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.session.utf8.elementsEqual(rhs.session.utf8) && SessionIdentity.same(lhs.host, rhs.host)
                && lhs.confirmed == rhs.confirmed
        }

        private func sameID(_ row: TaskRecord) -> Bool {
            SessionIdentity.same(session, row.id) && SessionIdentity.same(host, row.hostId)
        }

        public func matches(_ row: TaskRecord) -> Bool {
            sameID(row) && (confirmed?.accepts(row) ?? true)
        }

        fileprivate func resolve(in rows: [TaskRecord]) -> TaskRecord? {
            var found: TaskRecord?
            for row in rows where sameID(row) {
                guard found == nil, matches(row) else { return nil }
                found = row
            }
            return found
        }
    }

    public enum Reader: Sendable { case history, archive }
    public var reader: Reader? {
        didSet { if reader != nil { pending = nil } }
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
        reader = nil
        pending = nil
        detail = Target(host: row.hostId, session: row.id)
    }

    public mutating func openMissionChat(_ row: TaskRecord) {
        open(row)
        detail?.confirmed = CompanionMissionChat.Receipt(row)
    }

    public mutating func cancelPending() { pending = nil }
    public mutating func dismiss() { detail = nil }
    public mutating func reset() { self = Self() }
}

public enum CompanionTab: String, CaseIterable, Sendable {
    case tasks, pool, hosts, forum, apps, settings

    /// An empty session list offers to connect a computer. Local apps work without one.
    public func showsSessionList(wide: Bool, hasHosts: Bool) -> Bool {
        self == .tasks || (wide && (self != .apps || hasHosts))
    }
}

/// A tab, a notification, and a workspace link must all leave through the
/// current Mission editor. Only the editor knows whether it has unsaved input.
public struct CompanionNavigation: Sendable {
    public enum Destination: Equatable, Sendable {
        case tab(CompanionTab)
        case push(PushRoute)
        case page(WorkspacePageHandoff)
    }

    public private(set) var mission: UUID?
    public private(set) var requested: Destination?

    public init() {}

    public mutating func beginMission() {
        mission = UUID()
        requested = nil
    }

    /// A reconnect invalidates an open confirmation. A notification arriving
    /// at the same time has yet to reach the editor.
    public mutating func invalidateDecision() {
        if mission != nil { mission = UUID() }
    }

    public mutating func endMission() { self = Self() }

    /// Changing the implicit Forum host when a second Mac joins does not
    /// change the Mac chosen inside the Mission workspace.
    public func shouldEndMission(from previous: PoolState, to current: PoolState) -> Bool {
        mission != nil && (current.subscriptionRequired || !SessionIdentity.same(previous.selectedHostId, current.selectedHostId))
    }

    public mutating func deferWhileEditing(_ destination: Destination) -> Bool {
        guard mission != nil else { return false }
        requested = destination
        return true
    }

    public mutating func takeRequest() -> Destination? {
        defer { requested = nil }
        return requested
    }
}
