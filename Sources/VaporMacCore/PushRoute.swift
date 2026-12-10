// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Navigation metadata shared with the relay's APNs sender. No task text is needed to route a push.
public struct PushRoute: Decodable, Equatable, Sendable {
    public enum Destination: String, Sendable { case tasks, pool }
    public let destination: Destination
    public let hostId: String?
    public let taskId: String?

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
        taskId = metadata?.taskId
    }
}
